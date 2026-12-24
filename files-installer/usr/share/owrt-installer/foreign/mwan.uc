// Gateway groups, default gateway switching, and policy routing rules to
// mwan3 (dl12345/mwan3, nftables, built by the project).
//
//   gateway       -> mwan3 interface named after the OpenWrt interface:
//                    track_ip from the monitor address (or the gateway
//                    address), track_gateway for dynamic gateways without a
//                    monitor address, quality checks when a group triggers on
//                    loss or latency
//   group tier    -> member metric; gateway weight -> member weight
//   group         -> policy (last_resort default: pfSense and OPNsense fall
//                    back to the default route when every member is down)
//   default group -> default rule for IPv4
//   rule gateway  -> mwan3 rule ahead of the default rule
//
// mwan3 puts some UCI values into its nft batch unvalidated, so every value
// written here is checked; names are at most 15 characters.

'use strict';

import { is_ipv4, is_cidr4, ident, unique_ident, int_in } from './util.uc';

// Quality thresholds (ms, %) that pfSense and OPNsense use by default.
const DEFAULTS = { latencylow: 200, latencyhigh: 500, losslow: 10, losshigh: 20 };

function gw_label(g) {
	return `Gateway ${g.name}`;
}

export function emit(ctx) {
	let m = ctx.model;
	let gws = {};

	for (let g in m.gateways)
		gws[g.name] = g;

	let groups = {};

	for (let grp in m.gateway_groups)
		groups[grp.name] = grp;

	let rules = ctx.pbr ?? [];
	let default_group = groups[m.default_gw4] ? m.default_gw4 : null;
	let switching = (m.product == 'opnsense' && m.gw_switch_default);

	if (!length(m.gateway_groups) && !length(rules) && !switching)
		return;

	if (ctx.declined('multiwan')) {
		ctx.skip('Gateway groups, gateway switching, and rules with a gateway are not converted: they need mwan3, an unofficial package, which was declined. The preferred uplink carries all traffic.');
		return;
	}

	let ifaces = {};
	let members = {};
	let used_names = {};
	let quality = {};

	// Gateways whose groups fail over on loss or latency need quality checks.
	for (let grp in m.gateway_groups)
		if (match(grp.trigger, /loss|latency/))
			for (let t in grp.tiers)
				for (let n in t.gateways)
					quality[n] = true;

	function iface_of(name, label) {
		let g = gws[name];

		if (!g) {
			ctx.skip(`${label}: gateway ${name} is not defined.`);
			return null;
		}

		if (g.family != 4) {
			ctx.skip(`${label}: IPv6 gateway ${name} is not converted to mwan3 (IPv6 multi-WAN is not enabled).`);
			return null;
		}

		let i = ctx.ifs[g.interface];

		if (!i || ctx.is_child(g.interface) || !i.wanlike) {
			ctx.skip(`${label}: gateway ${name} is not on a converted uplink.`);
			return null;
		}

		if (!ifaces[g.interface]) {
			let v = { enabled: '1', family: 'ipv4', initial_state: 'online', reliability: '1', count: '1',
				timeout: '2', down: '3', up: '3' };
			let secs = int((g.interval_ms ?? 1000) / 1000);

			v.interval = `${secs < 1 ? 1 : (secs > 60 ? 60 : secs)}`;

			if (g.monitor_disable) {
				ctx.approx(`${gw_label(g)}: monitoring is disabled in the source; mwan3 uses the link state of ${g.interface} only.`);
			}
			else if (g.monitor && is_ipv4(g.monitor)) {
				v.track_ip = [ g.monitor ];
			}
			else if (g.address && is_ipv4(g.address)) {
				v.track_ip = [ g.address ];
			}
			else {
				v.track_gateway = '1';
			}

			if (quality[name] && !g.monitor_disable) {
				v.check_quality = '1';
				v.failure_latency = `${int_in(g.latencyhigh, 1, 100000) ?? DEFAULTS.latencyhigh}`;
				v.recovery_latency = `${int_in(g.latencylow, 1, 100000) ?? DEFAULTS.latencylow}`;
				v.failure_loss = `${int_in(g.losshigh, 0, 100) ?? DEFAULTS.losshigh}`;
				v.recovery_loss = `${int_in(g.losslow, 0, 100) ?? DEFAULTS.losslow}`;
			}

			ifaces[g.interface] = v;
			used_names[g.interface] = true;
			ctx.conv(`${gw_label(g)} -> mwan3 interface ${g.interface}: ${v.track_ip ? 'tracks ' + join(', ', v.track_ip) : (v.track_gateway ? 'tracks the DHCP/PPP gateway' : 'link state')} every ${v.interval} s${v.check_quality ? ', latency ' + v.recovery_latency + '/' + v.failure_latency + ' ms, loss ' + v.recovery_loss + '/' + v.failure_loss + ' %' : ''}.`);
		}

		return g.interface;
	}

	let member_of = {};

	function member(iface, metric, weight) {
		let w = int_in(weight, 1, 1000) ?? 1;
		let key = `${iface}|${metric}|${w}`;

		if (!member_of[key]) {
			let sid = unique_ident(`${iface}_m${metric}_w${w}`, 15, used_names, 'member');

			members[sid] = { interface: iface, metric: `${metric}`, weight: `${w}` };
			member_of[key] = sid;
		}

		return member_of[key];
	}

	let policies = {};
	let policy_of_group = {};
	let last_resort = m.skip_rules_gw_down ? 'unreachable' : 'default';

	for (let grp in m.gateway_groups) {
		let label = `Gateway group ${grp.name}`;
		let use = [];

		for (let t in grp.tiers)
			for (let n in t.gateways) {
				let k = iface_of(n, label);

				if (k)
					push(use, member(k, t.tier, gws[n].weight));
			}

		if (!length(use)) {
			ctx.skip(`${label}: no member could be converted.`);
			continue;
		}

		let sid = unique_ident(lc(grp.name), 15, used_names, 'policy');

		policies[sid] = { use_member: use, last_resort };
		policy_of_group[grp.name] = sid;

		let tiers = length(grp.tiers);

		ctx.conv(`${label} (${grp.descr != '' ? grp.descr + ', ' : ''}trigger ${grp.trigger}) -> mwan3 policy ${sid}: ${length(use)} member(s) in ${tiers} tier(s).`);

		if (grp.trigger == 'down')
			ctx.conv(`${label}: members fail over on loss of the tracked address, as for "member down".`);
	}

	// OPNsense default gateway switching: fail over by gateway priority.
	if (switching && !default_group) {
		let ups = filter(m.gateways, (g) => g.family == 4 && ctx.ifs[g.interface]?.wanlike && !ctx.is_child(g.interface));
		let use = [];
		let prio = sort(map(ups, (g) => g.priority ?? 255), (a, b) => a - b);
		let tiers = {};

		for (let p in prio)
			tiers[p] ??= length(keys(tiers)) + 1;

		for (let g in ups) {
			let k = iface_of(g.name, 'Default gateway switching');

			if (k)
				push(use, member(k, tiers[g.priority ?? 255], g.weight));
		}

		if (length(use) > 1) {
			let sid = unique_ident('default_switch', 15, used_names, 'policy');

			policies[sid] = { use_member: use, last_resort: 'default' };
			default_group = sid;
			policy_of_group[sid] = sid;
			ctx.conv(`Default gateway switching -> mwan3 policy ${sid} ordered by gateway priority.`);
		}
	}

	let mrules = [];
	let used_rules = {};
	let sticky = m.lb_sticky;

	for (let r in rules) {
		let label = `Rule "${r.name}" gateway ${r.gateway}`;
		let pol = policy_of_group[r.gateway];

		if (!pol && gws[r.gateway]) {
			let k = iface_of(r.gateway, label);

			if (!k)
				continue;

			pol = unique_ident(`${k}_only`, 15, used_names, 'policy');

			if (!policies[pol]) {
				policies[pol] = { use_member: [ member(k, 1, gws[r.gateway].weight) ], last_resort };
				policy_of_group[r.gateway] = pol;
			}
		}

		if (!pol) {
			ctx.skip(`${label}: the gateway or group was not converted.`);
			continue;
		}

		if (r.family == 'ipv6') {
			ctx.skip(`${label}: only IPv4 policy routing is converted.`);
			continue;
		}

		let bad = filter([ ...(r.src_ip ?? []), ...(r.dest_ip ?? []) ], (a) => !(is_ipv4(a) || is_cidr4(a)));

		if (length(bad) || r.negated) {
			ctx.skip(`${label}: negated or non-IPv4 addresses are not supported by mwan3 rules.`);
			continue;
		}

		for (let src in r.src_ifaces)
		for (let proto in (r.protos ?? [ 'all' ])) {
			let v = {
				family: 'ipv4',
				proto,
				src_iface: src,
				src_ip: length(r.src_ip ?? []) ? join(',', r.src_ip) : null,
				dest_ip: length(r.dest_ip ?? []) ? join(',', r.dest_ip) : null,
				src_port: length(r.src_port ?? []) ? join(',', r.src_port) : null,
				dest_port: length(r.dest_port ?? []) ? join(',', r.dest_port) : null,
				sticky: (sticky && length(policies[pol].use_member) > 1) ? '1' : null,
				use_policy: pol,
			};

			push(mrules, { sid: unique_ident(`r_${ident(r.name, 10) ?? 'rule'}`, 15, used_rules, 'rule'), values: v });
		}

		ctx.conv(`${label} -> mwan3 rule(s) from ${join(', ', r.src_ifaces)} via policy ${pol}.`);
	}

	if (!length(keys(policies))) {
		ctx.approx('No gateway group or policy route could be converted; mwan3 is not configured.');
		return;
	}

	ctx.op('mwan3', 'clear', [ 'interface', 'member', 'policy', 'rule' ]);

	for (let k, v in ifaces)
		ctx.op('mwan3', 'section', k, 'interface', v);

	for (let k, v in members)
		ctx.op('mwan3', 'section', k, 'member', v);

	for (let k, v in policies)
		ctx.op('mwan3', 'section', k, 'policy', v);

	for (let r in mrules)
		ctx.op('mwan3', 'section', r.sid, 'rule', r.values);

	if (default_group) {
		let pol = policy_of_group[default_group];

		ctx.op('mwan3', 'section', 'default_rule_v4', 'rule', {
			family: 'ipv4', dest_ip: '0.0.0.0/0', proto: 'all', use_policy: pol,
			sticky: (sticky && length(policies[pol].use_member) > 1) ? '1' : null,
		});
		ctx.conv(`Default gateway ${m.default_gw4 ?? 'switching'} -> mwan3 default rule with policy ${pol}.`);
	}

	let v6_groups = 0;

	for (let grp in m.gateway_groups)
		for (let t in grp.tiers)
			for (let n in t.gateways)
				if (gws[n]?.family == 6)
					v6_groups++;

	if (v6_groups)
		ctx.skip('IPv6 gateway groups are not converted; IPv6 multi-WAN of this mwan3 version is not enabled by the import.');

	ctx.need('multiwan');
}
