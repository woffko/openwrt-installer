// Simple services: SNMP, LLDP, Wake-on-LAN, remote syslog, NTP server, and
// mDNS reflection.
//
//   SNMP   pfSense snmpd, OPNsense os-net-snmp -> snmpd UCI (read-only
//          community, location, contact, bind address and port)
//   LLDP   pfSense lldpd package, OPNsense os-lldpd -> lldpd interfaces and
//          protocols
//   WoL    wake-on-LAN entries -> etherwake targets (LuCI Wake on LAN)
//   syslog remote servers -> system log_ip/log_port/log_proto (one server)
//   NTP    server interfaces -> system.ntp enable_server and interface
//   mDNS   pfSense Avahi reflection, OPNsense os-mdns-repeater -> Avahi
//          enable-reflector on the allowed interfaces

'use strict';

import { at, all, txt, flag } from './xml.uc';
import { is_ipv4, is_ipv6, valid_domain, valid_hostname, int_in, unique_ident } from './util.uc';

// Values that end up in daemon configuration files as single words or
// quoted strings.
function word(v, max) {
	return (v != null && match(v, /^[A-Za-z0-9._@%+=:,\/-]+$/) && length(v) <= (max ?? 64)) ? v : null;
}

function text(v, max) {
	return (v != null && v != '' && !match(v, /[[:cntrl:]"\\]/) && length(v) <= (max ?? 255)) ? v : null;
}

function keys_of(s) {
	return filter(map(split(s ?? '', ','), (x) => trim(x)), (x) => x != '');
}

export function read(root, model) {
	let s = {};
	let p = model.product;

	// SNMP
	if (p == 'pfsense' && flag(root, 'snmpd/enable')) {
		s.snmp = {
			community: txt(root, 'snmpd/rocommunity'), location: txt(root, 'snmpd/syslocation'),
			contact: txt(root, 'snmpd/syscontact'), port: txt(root, 'snmpd/pollport'),
			bind: keys_of(txt(root, 'snmpd/bindip')),
		};
	}
	else if (p == 'opnsense' && flag(root, 'OPNsense/netsnmp/general/enabled')) {
		let g = at(root, 'OPNsense/netsnmp/general');

		s.snmp = {
			community: txt(g, 'community'), location: txt(g, 'syslocation'), contact: txt(g, 'syscontact'),
			port: null, bind: [],
		};
	}

	// LLDP
	let lp = at(root, 'installedpackages/lldpd/config');

	if (lp && txt(lp, 'enable') == 'yes')
		s.lldp = {
			interfaces: keys_of(txt(lp, 'interfaces')),
			cdp: !(txt(lp, 'cdp_proto') in [ null, '', 'disabled' ]),
			edp: !(txt(lp, 'edp_proto') in [ null, '', 'disabled' ]),
			fdp: !(txt(lp, 'fdp_proto') in [ null, '', 'disabled' ]),
			sonmp: !(txt(lp, 'ndp_proto') in [ null, '', 'disabled' ]),
		};
	else if (flag(root, 'OPNsense/lldpd/general/enabled'))
		s.lldp = {
			interfaces: keys_of(txt(root, 'OPNsense/lldpd/general/interface')),
			cdp: flag(root, 'OPNsense/lldpd/general/cdp'), edp: false, fdp: flag(root, 'OPNsense/lldpd/general/fdp'),
			sonmp: false,
		};

	// Wake-on-LAN
	s.wol = [];

	for (let w in all(root, 'wol/wolentry'))
		push(s.wol, { interface: txt(w, 'interface'), mac: lc(txt(w, 'mac') ?? ''), descr: txt(w, 'descr') ?? '' });

	// Remote syslog
	s.syslog = [];

	if (p == 'pfsense' && flag(root, 'syslog/enable')) {
		for (let k in [ 'remoteserver', 'remoteserver2', 'remoteserver3' ]) {
			let v = txt(root, `syslog/${k}`);
			// "[v6]:port", "v4-or-host:port", or a bare address.
			let m = match(v ?? '', /^\[([0-9A-Fa-f:.]+)\](:([0-9]{1,5}))?$/) ??
				match(v ?? '', /^([^:]+)(:([0-9]{1,5}))?$/) ??
				(is_ipv6(v) ? [ v, v, null, null ] : null);

			if (v && m)
				push(s.syslog, { host: m[1], port: m[3] ?? '514', proto: 'udp' });
		}
	}
	else if (p == 'opnsense') {
		for (let d in all(root, 'OPNsense/Syslog/destinations/destination'))
			if (flag(d, 'enabled'))
				push(s.syslog, {
					host: txt(d, 'hostname'), port: txt(d, 'port') ?? '514',
					proto: { udp4: 'udp', udp6: 'udp', tcp4: 'tcp', tcp6: 'tcp' }[txt(d, 'transport')] ?? 'unsupported',
				});
	}

	// NTP server
	if ((p == 'pfsense' && txt(root, 'ntpd/enable') != 'disabled' && at(root, 'ntpd')) ||
	    (p == 'opnsense' && at(root, 'ntpd')))
		s.ntp = { interfaces: keys_of(txt(root, 'ntpd/interface')) };

	// mDNS reflection
	let av = at(root, 'installedpackages/avahi/config');

	if (av && txt(av, 'enable') == 'yes')
		s.mdns = {
			interfaces: (txt(av, 'action') ?? 'allow') == 'allow' ? keys_of(txt(av, 'interfaces')) : null,
			reflect: txt(av, 'reflection') == 'yes',
		};
	else if (flag(root, 'OPNsense/MDNSRepeater/enabled'))
		s.mdns = { interfaces: keys_of(txt(root, 'OPNsense/MDNSRepeater/interfaces')), reflect: true };

	model.svc = s;
}

export function device_of(ctx, k) {
	let i = ctx.ifs[k];

	if (!i || ctx.is_child(k))
		return null;

	return (i.values.proto == 'pppoe') ? `pppoe-${k}` : i.values.device;
};

function converted_keys(ctx, list, label) {
	let out = [];

	for (let k in list ?? []) {
		if (ctx.ifs[k] && !ctx.is_child(k))
			push(out, k);
		else
			ctx.skip(`${label}: interface ${k} was not converted.`);
	}

	return out;
}

function emit_snmp(ctx, sn) {
	let community = word(sn.community, 64);

	if (!community) {
		ctx.skip('SNMP: the read-only community contains characters that snmpd.conf cannot hold; set it in LuCI.');
		return;
	}

	let port = int_in(sn.port ?? '161', 1, 65535) ?? 161;
	let addr = `UDP:${port},UDP6:${port}`;
	let bind = converted_keys(ctx, sn.bind, 'SNMP bind address');

	if (length(bind) == 1 && ctx.ifs[bind[0]].ipv4?.mode == 'static')
		addr = `UDP:${ctx.ifs[bind[0]].ipv4.address}:${port}`;
	else if (length(bind))
		ctx.approx(`SNMP listens on all addresses; the source bound it to ${join(', ', sn.bind)}.`);

	ctx.op('snmpd', 'first', 'agent', { agentaddress: addr });
	ctx.op('snmpd', 'section', 'public', 'com2sec', { secname: 'ro', source: 'default', community });
	ctx.op('snmpd', 'section', 'public6', 'com2sec6', { secname: 'ro', source: 'default', community });
	ctx.op('snmpd', 'first', 'system', {
		sysLocation: text(sn.location), sysContact: text(sn.contact),
		sysName: valid_hostname(ctx.model.system.hostname) ? ctx.model.system.hostname : null,
	});
	ctx.conv(`SNMP -> snmpd on ${addr} with the read-only community of the source${text(sn.location) ? ', location "' + sn.location + '"' : ''}.`);
	ctx.need('snmp');
}

function emit_lldp(ctx, l) {
	let ifs = converted_keys(ctx, l.interfaces, 'LLDP');

	if (!length(ifs)) {
		ctx.skip('LLDP: none of its interfaces was converted.');
		return;
	}

	ctx.op('lldpd', 'first', 'lldpd', {
		interface: ifs, enable_cdp: l.cdp ? '1' : '0', enable_fdp: l.fdp ? '1' : '0',
		enable_edp: l.edp ? '1' : '0', enable_sonmp: l.sonmp ? '1' : '0',
	});
	ctx.conv(`LLDP -> lldpd on ${join(', ', ifs)}${l.cdp ? ' with CDP' : ''}.`);
	ctx.need('lldp');
}

function emit_wol(ctx, list) {
	let used = {};
	let iface = null;
	let n = 0;

	for (let w in list) {
		let label = `Wake-on-LAN entry ${w.mac}${w.descr != '' ? ' ("' + w.descr + '")' : ''}`;

		if (!match(w.mac, /^([0-9a-f]{2}:){5}[0-9a-f]{2}$/)) {
			ctx.skip(`${label}: invalid MAC address.`);
			continue;
		}

		let dev = device_of(ctx, w.interface);

		if (!dev) {
			ctx.skip(`${label}: interface ${w.interface} was not converted.`);
			continue;
		}

		if (iface && iface != dev)
			ctx.approx(`${label}: etherwake sends on one interface (${iface}); select ${w.interface} in LuCI when waking this host.`);

		iface ??= dev;

		if (!n)
			ctx.op('etherwake', 'clear', [ 'target' ]);

		ctx.op('etherwake', 'add', 'target', {
			name: text(w.descr, 64) ?? unique_ident('host', 15, used, 'host'), mac: w.mac, wakeonboot: 'off',
		});
		n++;
		ctx.conv(`${label} -> etherwake target.`);
	}

	if (n) {
		ctx.op('etherwake', 'first', 'etherwake', { interface: iface, broadcast: 'off' });
		ctx.need('wol');
	}
}

function emit_syslog(ctx, list) {
	let first = null;

	for (let r in list) {
		let label = `Remote syslog ${r.host}:${r.port}`;

		if (!(is_ipv4(r.host) || is_ipv6(r.host) || valid_domain(r.host)) || int_in(r.port, 1, 65535) == null ||
		    r.proto == 'unsupported') {
			ctx.skip(`${label}: only plain UDP or TCP to an address or host name is converted.`);
			continue;
		}

		if (first) {
			ctx.skip(`${label}: OpenWrt sends the log to one server; ${first} is used.`);
			continue;
		}

		first = r.host;
		ctx.op('system', 'first', 'system', { log_ip: r.host, log_port: `${int(r.port)}`, log_proto: r.proto });
		ctx.conv(`${label} (${r.proto}) -> system log forwarding.`);
	}
}

function emit_ntp(ctx, n) {
	let ifs = converted_keys(ctx, n.interfaces, 'NTP server');
	let v = { enable_server: '1' };

	if (length(ifs) == 1)
		v.interface = ifs[0];
	else if (length(ifs) > 1)
		ctx.approx(`NTP server: it answers on all interfaces; the source served ${join(', ', ifs)} (the firewall zones still limit access).`);

	ctx.op('system', 'first', 'timeserver', v);
	ctx.conv(`NTP server -> sysntpd${v.interface ? ' on ' + v.interface : ''}.`);
}

function emit_mdns(ctx, m) {
	if (!m.reflect) {
		ctx.skip('mDNS: Avahi without reflection only announces the firewall itself; it is not converted.');
		return;
	}

	let ifs = (m.interfaces == null) ? filter(ctx.order, (k) => !ctx.is_child(k) && !ctx.ifs[k].wanlike) :
		converted_keys(ctx, m.interfaces, 'mDNS reflection');

	if (length(ifs) < 2) {
		ctx.skip('mDNS reflection needs at least two converted interfaces.');
		return;
	}

	let devs = map(ifs, (k) => device_of(ctx, k));
	let conf = join('\n', [
		'# Written by the pfSense/OPNsense configuration import: mDNS reflection.',
		'[server]', 'use-ipv4=yes', 'use-ipv6=yes', 'check-response-ttl=no', 'use-iff-running=no',
		`allow-interfaces=${join(',', devs)}`, '',
		'[publish]', 'publish-addresses=yes', 'publish-hinfo=yes', 'publish-workstation=no', 'publish-domain=yes', '',
		'[reflector]', 'enable-reflector=yes', 'reflect-ipv=no', '',
		'[rlimits]', 'rlimit-core=0', 'rlimit-data=4194304', 'rlimit-fsize=0', 'rlimit-nofile=30',
		'rlimit-stack=4194304', 'rlimit-nproc=3', '',
	]);

	push(ctx.ops, { config: 'file', op: 'file', path: '/etc/avahi/avahi-daemon.conf', content: conf, mode: '0644', subst: true });

	// Reflection needs mDNS from every reflected zone to reach the router.
	for (let k in ifs)
		ctx.op('firewall', 'add', 'rule', {
			name: `Allow-mDNS-${k}`, src: ctx.zone_of[k], proto: 'udp', dest_port: '5353', dest_ip: '224.0.0.251',
			target: 'ACCEPT', family: 'ipv4',
		});

	ctx.conv(`mDNS reflection -> Avahi reflector between ${join(', ', ifs)} (multicast DNS from these zones is allowed).`);
	ctx.need('mdns');
}

export function emit(ctx) {
	let s = ctx.model.svc ?? {};

	if (s.snmp)
		emit_snmp(ctx, s.snmp);

	if (s.lldp)
		emit_lldp(ctx, s.lldp);

	if (length(s.wol))
		emit_wol(ctx, s.wol);

	if (length(s.syslog))
		emit_syslog(ctx, s.syslog);

	if (s.ntp)
		emit_ntp(ctx, s.ntp);

	if (s.mdns)
		emit_mdns(ctx, s.mdns);
}
