// Uplink bandwidth limits to SQM (CAKE, piece_of_cake.qos).
//
// pfSense limiters (dnshaper) attached to firewall rules and ALTQ root
// queues, and OPNsense shaper pipes used by shaper rules, describe how fast
// traffic may leave and enter the network. Only that bandwidth is converted:
// one CAKE queue per uplink with the download and upload rates. Queues,
// classes, weights, and per-host limiters are reported.
//
// Direction: a limiter on an internal interface rule shapes upload with the
// "in" pipe and download with the "out" pipe (pfSense names them from the
// interface's point of view); on an uplink it is the other way round. ALTQ
// shapes outbound only: the uplink root queue is the upload, the root queue
// of an internal interface the download.

'use strict';

import { at, all, kids, txt, flag } from './xml.uc';
import { unique_ident } from './util.uc';

const SCALE = { b: 0.001, bit: 0.001, Kb: 1, Kbit: 1, Mb: 1000, Mbit: 1000, Gb: 1000000, Gbit: 1000000 };

function kbit(bw, scale) {
	if (!match(bw ?? '', /^[0-9]{1,7}(\.[0-9]+)?$/) || SCALE[scale] == null)
		return null;

	let v = int(+bw * SCALE[scale]);

	return (v >= 8 && v <= 100000000) ? v : null;
}

export function read(root, model) {
	let sh = { pipes: {}, uses: [], altq: [], other: 0, per_host: [] };

	// pfSense limiters.
	for (let q in all(root, 'dnshaper/queue')) {
		let name = txt(q, 'name');
		let item = at(q, 'bandwidth/item');

		if (!name)
			continue;

		sh.pipes[name] = {
			name, enabled: flag(q, 'enabled'), kbit: kbit(txt(item, 'bw'), txt(item, 'bwscale')),
			per_host: (txt(q, 'mask') ?? 'none') != 'none',
		};
		sh.other += length(kids(q, 'queue'));

		for (let child in kids(q, 'queue'))
			sh.pipes[txt(child, 'name') ?? ''] = { ...sh.pipes[name], name: txt(child, 'name'), queue_of: name };
	}

	for (let r in all(root, 'filter/rule'))
		if (txt(r, 'dnpipe') || txt(r, 'pdnpipe'))
			push(sh.uses, {
				interface: txt(r, 'interface'), in: txt(r, 'dnpipe'), out: txt(r, 'pdnpipe'),
				enabled: !flag(r, 'disabled'), descr: txt(r, 'descr') ?? '',
			});

	// pfSense ALTQ root queues.
	for (let q in all(root, 'shaper/queue')) {
		let iface = txt(q, 'interface');

		if (iface && flag(q, 'enabled'))
			push(sh.altq, { interface: iface, kbit: kbit(txt(q, 'bandwidth'), txt(q, 'bandwidthtype')) });

		sh.other += length(kids(q, 'queue'));
	}

	// OPNsense pipes, queues, and rules.
	for (let p in all(root, 'OPNsense/TrafficShaper/pipes/pipe'))
		sh.pipes[p.attrs?.uuid ?? ''] = {
			name: txt(p, 'description') ?? txt(p, 'number'), enabled: flag(p, 'enabled'),
			kbit: kbit(txt(p, 'bandwidth'), txt(p, 'bandwidthMetric')),
			per_host: (txt(p, 'mask') ?? 'none') != 'none',
		};

	for (let q in all(root, 'OPNsense/TrafficShaper/queues/queue')) {
		let pipe = sh.pipes[txt(q, 'pipe') ?? ''];

		if (pipe)
			sh.pipes[q.attrs?.uuid ?? ''] = { ...pipe, queue_of: pipe.name };

		sh.other++;
	}

	for (let r in all(root, 'OPNsense/TrafficShaper/rules/rule')) {
		let dir = txt(r, 'direction') ?? 'both';
		let target = txt(r, 'target');

		push(sh.uses, {
			interface: txt(r, 'interface'), in: (dir in [ 'in', 'both' ]) ? target : null,
			out: (dir in [ 'out', 'both' ]) ? target : null, enabled: flag(r, 'enabled'),
			descr: txt(r, 'description') ?? '',
		});
	}

	model.shaper = sh;
}

export function emit(ctx) {
	let sh = ctx.model.shaper;

	if (!sh || (!length(sh.uses) && !length(sh.altq)))
		return;

	let rates = {};
	let primary = ctx.primary_uplink;

	function set(k, dir, kb, label) {
		rates[k] ??= {};

		if (rates[k][dir] != null && rates[k][dir] != kb)
			ctx.approx(`${label}: ${k} already has a ${dir} rate of ${rates[k][dir]} kbit/s; the lower rate is kept.`);

		rates[k][dir] = (rates[k][dir] == null || kb < rates[k][dir]) ? kb : rates[k][dir];
	}

	for (let u in sh.uses) {
		let label = `Limiter use on ${u.interface}${u.descr != '' ? ' ("' + u.descr + '")' : ''}`;

		if (!u.enabled)
			continue;

		let i = ctx.ifs[u.interface];

		if (!i || ctx.is_child(u.interface)) {
			ctx.skip(`${label}: interface was not converted.`);
			continue;
		}

		let uplink = i.wanlike;
		let k = uplink ? u.interface : primary;

		if (!k) {
			ctx.skip(`${label}: there is no uplink to shape.`);
			continue;
		}

		for (let d in [ [ 'in', u.in ], [ 'out', u.out ] ]) {
			let p = d[1] ? sh.pipes[d[1]] : null;

			if (!d[1])
				continue;

			if (!p || !p.enabled || p.kbit == null) {
				ctx.skip(`${label}: limiter ${d[1]} is missing, disabled, or has no usable bandwidth.`);
				continue;
			}

			if (p.per_host) {
				ctx.skip(`${label}: per-host limiter ${p.name} is not converted.`);
				continue;
			}

			// in on an uplink = download; in on an internal interface = upload.
			let dir = ((d[0] == 'in') == uplink) ? 'download' : 'upload';

			set(k, dir, p.kbit, label);
		}
	}

	for (let a in sh.altq) {
		let i = ctx.ifs[a.interface];

		if (!i || a.kbit == null)
			continue;

		if (i.wanlike)
			set(a.interface, 'upload', a.kbit, `ALTQ on ${a.interface}`);
		else if (primary)
			set(primary, 'download', a.kbit, `ALTQ on ${a.interface}`);
	}

	if (sh.other)
		ctx.approx(`${sh.other} shaper queue(s) or class(es) are not converted; CAKE shares bandwidth fairly between flows and hosts instead.`);

	if (!length(keys(rates)))
		return;

	let used = {};

	ctx.op('sqm', 'clear', [ 'queue' ]);

	for (let k, r in rates) {
		let i = ctx.ifs[k];
		let dev = (i.values.proto == 'pppoe') ? `pppoe-${k}` : i.values.device;
		let sid = unique_ident(k, 31, used, 'queue');

		ctx.op('sqm', 'section', sid, 'queue', {
			enabled: '1', interface: dev, download: `${r.download ?? 0}`, upload: `${r.upload ?? 0}`,
			qdisc: 'cake', script: 'piece_of_cake.qos', qdisc_advanced: '0', linklayer: 'none',
		});
		ctx.conv(`Bandwidth on ${k} -> SQM CAKE: download ${r.download != null ? r.download + ' kbit/s' : 'unlimited'}, upload ${r.upload != null ? r.upload + ' kbit/s' : 'unlimited'}.`);
	}

	ctx.need('shaper');
	ctx.recommend('autorate');
}
