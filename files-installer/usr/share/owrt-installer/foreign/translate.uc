// Translate the vendor-neutral model into OpenWrt UCI operations.
//
// Device references are placeholders "${port:<freebsd port>}" that the
// first-boot applier resolves to the current Linux device by MAC address.
// Every decision is recorded in the report as converted, approximated, or
// skipped.

'use strict';

import { is_ipv4, is_ipv6, ip2int, netmask, network_of, in_subnet } from './model.uc';

function san_name(s, max) {
	s = replace(s ?? '', /[^A-Za-z0-9 ._:\/()-]/g, '');

	return substr(trim(s), 0, max ?? 64);
}

function valid_hostname(s) {
	return s != null && match(s, /^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$/);
}

function valid_domain(s) {
	return s != null && length(s) <= 253 &&
		match(s, /^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)*[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$/);
}

function port_ok(p) {
	return p != null && match(p, /^[0-9]{1,5}(-[0-9]{1,5})?$/);
}

export function translate(model, mapping, opts) {
	opts ??= {};

	let ops = [];
	let rep = { converted: [], approximated: [], skipped: [] };
	let ifs = {};
	let order = [];
	let vlan_done = {};
	let bridge_lan = null;

	function conv(msg) { push(rep.converted, msg); }
	function approx(msg) { push(rep.approximated, msg); }
	function skip(msg) { push(rep.skipped, msg); }

	function op(config, kind, a, b, c) {
		if (kind == 'section')
			push(ops, { config, op: 'section', name: a, type: b, values: c });
		else if (kind == 'add')
			push(ops, { config, op: 'add', type: a, values: b });
		else if (kind == 'first')
			push(ops, { config, op: 'first', type: a, values: b });
		else if (kind == 'clear')
			push(ops, { config, op: 'clear', types: a, keep: b ?? [] });
	}

	let disabled_ports = {};

	for (let p in mapping.disabled ?? [])
		disabled_ports[p] = true;

	// Resolve a FreeBSD device to an OpenWrt L2 device expression.
	function l2dev(dev, depth) {
		if (depth > 4 || dev == null)
			return { error: 'device chain is too deep' };

		let d = model.devices[dev];

		if (!d) {
			if (disabled_ports[dev])
				return { error: `port ${dev} was excluded by the user` };

			if (mapping.ports[dev])
				return { dev: `\${port:${dev}}`, port: dev };

			return { error: `port ${dev} is not mapped to a network device` };
		}

		if (d.type == 'vlan') {
			let parent = l2dev(d.parent, depth + 1);

			if (parent.error)
				return parent;

			let name = `${parent.dev}.${d.tag}`;

			if (!vlan_done[name]) {
				vlan_done[name] = true;
				op('network', 'add', 'device', { type: '8021q', ifname: parent.dev, vid: `${d.tag}`, name });
				conv(`VLAN ${d.tag} on ${d.parent} (${dev}) -> 802.1Q device on the mapped port.`);
			}

			return { dev: name, port: parent.port, vlan: true };
		}

		if (d.type == 'pppoe')
			return l2dev(d.parent, depth + 1);

		return { error: `${d.kind ?? d.type} device ${dev} is not supported yet` };
	}

	op('network', 'clear', [ 'interface', 'device', 'route', 'route6' ], [ 'loopback' ]);
	op('dhcp', 'clear', [ 'dhcp', 'host', 'domain' ]);
	op('firewall', 'clear', [ 'zone', 'forwarding', 'redirect' ]);

	let gw_by_name = {};

	for (let g in model.gateways)
		gw_by_name[g.name] = g;

	// Interfaces ----------------------------------------------------------

	for (let i in model.interfaces) {
		let label = `${uc(i.key)} "${i.descr}" (${i.device})`;

		if (!i.enabled) {
			skip(`${label}: disabled in the source configuration.`);
			continue;
		}

		if (i.ipv4.mode == 'unsupported') {
			skip(`${label}: IPv4 type "${i.ipv4.value}" is not supported.`);
			continue;
		}

		let l2 = l2dev(i.device, 0);

		if (l2.error) {
			skip(`${label}: ${l2.error}.`);
			continue;
		}

		let netdev = l2.dev;
		let values = {};

		if (i.key == 'lan') {
			bridge_lan = { name: 'br-lan', type: 'bridge', ports: [ l2.dev ] };
			netdev = 'br-lan';
		}

		if (i.spoofmac || i.mtu) {
			let devvals = {};

			if (i.spoofmac)
				devvals.macaddr = i.spoofmac;

			if (i.mtu)
				devvals.mtu = `${i.mtu}`;

			if (netdev == 'br-lan')
				for (let k, v in devvals)
					bridge_lan[k] = v;
			else
				op('network', 'add', 'device', { name: netdev, ...devvals });

			conv(`${label}: MTU/MAC override.`);
		}

		values.device = netdev;

		let wanlike = (i.key == 'wan' || i.ipv4.mode == 'dhcp' || i.ipv4.mode == 'pppoe' || i.gateway != null);
		let address = '';

		if (i.ipv4.mode == 'static') {
			values.proto = 'static';
			values.ipaddr = i.ipv4.address;
			values.netmask = netmask(i.ipv4.prefix);
			address = `${i.ipv4.address}/${i.ipv4.prefix}`;

			let g = i.gateway ? gw_by_name[i.gateway] : null;

			if (g?.address && g.family == 4 && in_subnet(g.address, i.ipv4.address, i.ipv4.prefix))
				values.gateway = g.address;
			else if (i.gateway && i.gateway != 'none')
				approx(`${label}: gateway "${i.gateway}" could not be resolved to an on-link IPv4 address.`);
		}
		else if (i.ipv4.mode == 'dhcp') {
			values.proto = 'dhcp';
			address = 'DHCP';

			if (valid_hostname(i.ipv4.hostname))
				values.hostname = i.ipv4.hostname;
		}
		else if (i.ipv4.mode == 'pppoe') {
			let ppp = model.devices[i.device];

			if (ppp?.type != 'pppoe') {
				skip(`${label}: PPPoE device settings were not found.`);
				continue;
			}

			if (match(ppp.username ?? '', /[[:cntrl:]]/) || match(ppp.password ?? '', /[[:cntrl:]]/)) {
				skip(`${label}: PPPoE credentials contain control characters.`);
				continue;
			}

			values.proto = 'pppoe';
			values.username = ppp.username;
			values.password = ppp.password;

			if (ppp.service)
				values.service = ppp.service;

			if (ppp.mtu)
				values.mtu = `${ppp.mtu}`;

			if (length(ppp.extra_ports))
				approx(`${label}: multilink PPP ports ${join(', ', ppp.extra_ports)} are ignored.`);

			values.ipv6 = (i.ipv6.mode == 'dhcp6' || i.ipv6.mode == 'slaac') ? 'auto' : '0';
			address = 'PPPoE';
		}
		else {
			values.proto = 'none';
			address = 'no address';
		}

		let v6name = null;

		if (i.ipv6.mode == 'dhcp6' || i.ipv6.mode == 'slaac') {
			if (i.ipv4.mode == 'pppoe') {
				conv(`${label}: IPv6 over PPPoE (automatic DHCPv6 child interface).`);
			}
			else {
				v6name = `${i.key}6`;
				push(order, v6name);
				ifs[v6name] = { key: v6name, values: { device: netdev, proto: 'dhcpv6', reqaddress: 'try', reqprefix: 'auto' }, v6: true };

				if (i.ipv6.mode == 'slaac')
					approx(`${label}: SLAAC is mapped to a DHCPv6 client.`);
				else
					conv(`${label}: DHCPv6 client as interface ${v6name}.`);
			}
		}
		else if (i.ipv6.mode == 'track6') {
			values.ip6assign = '64';

			let pid = int(i.ipv6.prefix_id ?? '0');

			if (pid > 0)
				values.ip6hint = sprintf('%x', pid);

			conv(`${label}: tracked IPv6 prefix -> ip6assign.`);
		}
		else if (i.ipv6.mode == 'static') {
			values.ip6addr = `${i.ipv6.address}/${i.ipv6.prefix}`;

			let g = i.gatewayv6 ? gw_by_name[i.gatewayv6] : null;

			if (g?.address && g.family == 6)
				values.ip6gw = g.address;

			conv(`${label}: static IPv6 address.`);
		}
		else if (i.ipv6.mode == 'unsupported') {
			skip(`${label}: IPv6 type "${i.ipv6.value}" is not supported.`);
		}

		if (i.blockpriv || i.blockbogons)
			skip(`${label}: "block private/bogon networks" has no direct equivalent.`);

		push(order, i.key);
		ifs[i.key] = { key: i.key, descr: i.descr, values, wanlike, v6name, port: l2.port, address, ipv4: i.ipv4 };
		conv(`${label} -> ${i.key}: ${values.proto}${address != '' ? ' ' + address : ''}.`);
	}

	if (!ifs.lan)
		approx('The source has no enabled LAN interface; OpenWrt LAN conventions (br-lan) are not used.');

	// Uplink metrics: keep the source default WAN preferred.
	let uplinks = filter(order, (k) => ifs[k].wanlike && !ifs[k].v6);
	let primary = null;

	for (let g in model.gateways)
		if (g.default && ifs[g.interface]?.wanlike)
			primary = g.interface;

	primary ??= ifs.wan?.wanlike ? 'wan' : uplinks[0];

	if (length(uplinks) > 1) {
		let metric = 10;

		for (let k in uplinks)
			if (k != primary) {
				ifs[k].values.metric = `${metric}`;
				metric += 10;
			}

		approx(`Multiple uplinks (${join(', ', uplinks)}): ${primary} is preferred; others get higher route metrics. Gateway groups and failover are not converted.`);
	}

	if (bridge_lan)
		op('network', 'section', 'br_lan', 'device', bridge_lan);

	for (let k in order)
		op('network', 'section', k, 'interface', ifs[k].values);

	// Static routes ---------------------------------------------------------

	for (let r in model.routes) {
		let label = `Route ${r.address}/${r.prefix} via ${r.gateway}`;

		if (!r.enabled) {
			skip(`${label}: disabled in the source configuration.`);
			continue;
		}

		let g = gw_by_name[r.gateway];

		if (!g?.address || !ifs[g.interface]) {
			skip(`${label}: gateway or its interface was not converted.`);
			continue;
		}

		if (r.family == 4)
			op('network', 'add', 'route', { interface: g.interface, target: r.address, netmask: netmask(r.prefix), gateway: g.address });
		else
			op('network', 'add', 'route6', { interface: g.interface, target: `${r.address}/${r.prefix}`, gateway: g.address });

		conv(`${label} (${g.address} on ${g.interface}).`);
	}

	// DHCP ------------------------------------------------------------------

	let dhcp_on = {};
	let dnsmasq_enabled = true;

	for (let d in model.dhcp) {
		let i = ifs[d.interface];
		let label = `DHCP ${d.start}-${d.end} on ${d.interface}`;

		if (!i) {
			skip(`${label}: interface was not converted.`);
			continue;
		}

		if (i.ipv4?.mode != 'static' || !in_subnet(d.start, i.ipv4.address, i.ipv4.prefix) ||
		    !in_subnet(d.end, i.ipv4.address, i.ipv4.prefix) || ip2int(d.end) < ip2int(d.start)) {
			skip(`${label}: range does not fit the interface subnet.`);
			continue;
		}

		if (dhcp_on[d.interface]) {
			approx(`${label}: additional range ignored; OpenWrt uses one pool per interface.`);
			continue;
		}

		let base = network_of(i.ipv4.address, i.ipv4.prefix);
		let vals = {
			interface: d.interface,
			start: `${ip2int(d.start) - base}`,
			limit: `${ip2int(d.end) - ip2int(d.start) + 1}`,
			leasetime: d.lease_time ? `${d.lease_time}` : '12h',
		};

		if (!d.enabled)
			vals.ignore = '1';

		if (i.values.ip6assign) {
			vals.ra = 'server';
			vals.dhcpv6 = 'server';
		}

		op('dhcp', 'section', d.interface, 'dhcp', vals);
		dhcp_on[d.interface] = d.enabled;
		conv(`${label}${d.enabled ? '' : ' (disabled)'} -> start ${vals.start}, limit ${vals.limit}.`);
	}

	for (let k in order) {
		if (exists(dhcp_on, k) || ifs[k].v6)
			continue;

		let vals = { interface: k, ignore: '1' };

		if (ifs[k].values.ip6assign) {
			vals.ra = 'server';
			vals.dhcpv6 = 'server';
			delete vals.ignore;
			vals.dhcpv4 = 'disabled';
		}

		op('dhcp', 'section', k, 'dhcp', vals);
	}

	for (let l in model.static_leases) {
		let label = `Static lease ${l.mac}${l.ip ? ' -> ' + l.ip : ''}`;

		if (!l.ip) {
			skip(`${label}: no IPv4 address.`);
			continue;
		}

		let vals = { mac: l.mac, ip: l.ip };

		if (valid_hostname(l.hostname))
			vals.name = l.hostname;

		op('dhcp', 'add', 'host', vals);
		conv(`${label}${vals.name ? ' (' + vals.name + ')' : ''}.`);
	}

	// DNS --------------------------------------------------------------------

	let dnsmasq = {};
	let servers = [];

	if (valid_domain(model.system.domain)) {
		dnsmasq.domain = model.system.domain;
		dnsmasq.local = `/${model.system.domain}/`;
		conv(`Local domain ${model.system.domain}.`);
	}

	for (let h in model.dns_hosts) {
		let name = h.domain ? `${h.host}.${h.domain}` : h.host;

		if (!valid_domain(name)) {
			skip(`DNS host override "${name}": invalid name.`);
			continue;
		}

		op('dhcp', 'add', 'domain', { name, ip: h.ip });
		conv(`DNS host override ${name} -> ${h.ip}.`);
	}

	for (let d in model.dns_domains) {
		if (!valid_domain(d.domain)) {
			skip(`DNS domain override "${d.domain}": invalid name.`);
			continue;
		}

		push(servers, `/${d.domain}/${d.server}`);

		if (d.tls)
			approx(`DNS domain override ${d.domain} used DNS over TLS; it is forwarded in plain DNS.`);
		else
			conv(`DNS domain override ${d.domain} -> ${d.server}.`);
	}

	if (length(model.system.dns)) {
		push(servers, ...model.system.dns);

		if (model.system.dns_allow_override)
			approx(`Upstream DNS servers ${join(', ', model.system.dns)} are added to the servers learned from the uplink.`);
		else {
			dnsmasq.noresolv = '1';
			conv(`Upstream DNS servers ${join(', ', model.system.dns)} (uplink DNS ignored).`);
		}
	}

	if (length(servers))
		dnsmasq.server = servers;

	if (length(keys(dnsmasq)))
		op('dhcp', 'first', 'dnsmasq', dnsmasq);

	// System ---------------------------------------------------------------

	let sys = {};

	if (valid_hostname(model.system.hostname)) {
		sys.hostname = model.system.hostname;
		conv(`Hostname ${model.system.hostname}.`);
	}

	if (model.system.timezone) {
		let tz = opts.zoneinfo?.[model.system.timezone];

		if (tz) {
			sys.zonename = model.system.timezone;
			sys.timezone = tz;
			conv(`Time zone ${model.system.timezone}.`);
		}
		else {
			skip(`Time zone "${model.system.timezone}" is unknown to this OpenWrt release; UTC is kept.`);
		}
	}

	if (length(keys(sys)))
		op('system', 'first', 'system', sys);

	let ntp = filter(model.system.ntp, (s) => valid_domain(s) || is_ipv4(s) || is_ipv6(s));

	if (length(ntp)) {
		op('system', 'section', 'ntp', 'timeserver', { enabled: '1', server: ntp });
		conv(`NTP servers ${join(', ', ntp)}.`);
	}

	// Firewall -------------------------------------------------------------

	let zones = [];

	for (let k in order) {
		let i = ifs[k];

		if (i.v6)
			continue;

		let z = { name: k, network: [ k ], input: 'REJECT', output: 'ACCEPT', forward: 'REJECT' };

		if (i.v6name)
			push(z.network, i.v6name);

		if (k == 'lan') {
			z.input = 'ACCEPT';
			z.forward = 'ACCEPT';
		}
		else if (i.wanlike) {
			z.masq = '1';
			z.mtu_fix = '1';
		}

		push(zones, z);
		op('firewall', 'add', 'zone', z);

		if (!i.wanlike && k != 'lan' && dhcp_on[k]) {
			op('firewall', 'add', 'rule', { name: `Allow-DHCP-${k}`, src: k, proto: 'udp', dest_port: '67-68', target: 'ACCEPT', family: 'ipv4' });
			op('firewall', 'add', 'rule', { name: `Allow-DNS-${k}`, src: k, proto: [ 'tcp', 'udp' ], dest_port: '53', target: 'ACCEPT' });
			conv(`Zone ${k}: DHCP and DNS to the router are allowed for its DHCP clients.`);
		}
	}

	if (model.outbound_nat.mode == 'automatic' || model.outbound_nat.mode == 'hybrid')
		conv('Automatic outbound NAT -> masquerading on uplink zones.');

	if (model.outbound_nat.rules > 0)
		skip(`${model.outbound_nat.rules} manual outbound NAT rule(s) (mode ${model.outbound_nat.mode}) are not converted.`);

	// Pass-any rules approximate forwarding to the uplinks.
	let pass_any = {};

	for (let r in model.filter_rules) {
		if (!r.enabled || r.floating || r.action != 'pass' || r.associated_nat)
			continue;

		if (!(r.protocol == 'any' || r.protocol == null) || !r.destination.any || r.destination.port)
			continue;

		if (!(r.source.any || r.source.network == r.interface))
			continue;

		pass_any[r.interface] = true;
	}

	for (let z in zones) {
		if (ifs[z.name].wanlike)
			continue;

		if (z.name != 'lan' && !pass_any[z.name])
			continue;

		for (let u in uplinks)
			op('firewall', 'add', 'forwarding', { src: z.name, dest: u });

		if (length(uplinks)) {
			if (z.name == 'lan')
				conv(`Forwarding lan -> ${join(', ', uplinks)}.`);
			else
				approx(`Zone ${z.name}: a "pass any" rule became forwarding to ${join(', ', uplinks)}; access to the router itself stays blocked except DHCP/DNS.`);
		}
	}

	let rules_total = length(model.filter_rules);
	let rules_used = length(filter(model.filter_rules, (r) => r.associated_nat || (r.enabled && pass_any[r.interface] && r.action == 'pass')));

	if (rules_total > rules_used)
		skip(`${rules_total - rules_used} firewall filter rule(s) are not converted; review the OpenWrt zones after first boot.`);

	// Port forwards ----------------------------------------------------------

	for (let pf in model.port_forwards) {
		let label = `Port forward "${pf.descr || 'unnamed'}" ${pf.interface} ${pf.protocol}/${pf.destination.port ?? 'any'} -> ${pf.target}:${pf.target_port ?? pf.destination.port ?? ''}`;

		if (!pf.enabled) {
			skip(`${label}: disabled in the source configuration.`);
			continue;
		}

		if (!ifs[pf.interface] || ifs[pf.interface].v6) {
			skip(`${label}: interface was not converted.`);
			continue;
		}

		if (pf.family != 4) {
			skip(`${label}: IPv6 port forwards are not converted.`);
			continue;
		}

		let protos = { tcp: [ 'tcp' ], udp: [ 'udp' ], 'tcp/udp': [ 'tcp', 'udp' ] }[pf.protocol];

		if (!protos) {
			skip(`${label}: protocol ${pf.protocol} is not supported.`);
			continue;
		}

		if (!port_ok(pf.destination.port) || (pf.target_port != null && !port_ok(pf.target_port))) {
			skip(`${label}: port aliases or invalid ports are not supported.`);
			continue;
		}

		if (!is_ipv4(pf.target)) {
			skip(`${label}: target "${pf.target}" is not an IPv4 address (aliases are not converted).`);
			continue;
		}

		let vals = {
			name: san_name(pf.descr || `forward-${pf.destination.port}`),
			src: pf.interface,
			proto: protos,
			src_dport: pf.destination.port,
			dest_ip: pf.target,
			dest_port: pf.target_port ?? pf.destination.port,
			target: 'DNAT',
			family: 'ipv4',
		};

		for (let k in order)
			if (ifs[k].ipv4?.mode == 'static' && in_subnet(pf.target, ifs[k].ipv4.address, ifs[k].ipv4.prefix))
				vals.dest = k;

		let approximate = false;

		if (!pf.source.any) {
			if (pf.source.address && (is_ipv4(pf.source.address) || match(pf.source.address, /^[0-9.]+\/[0-9]{1,2}$/))) {
				vals.src_ip = pf.source.address;
			}
			else {
				skip(`${label}: source restriction "${pf.source.address ?? pf.source.network}" is not supported.`);
				continue;
			}
		}

		if (pf.destination.address && is_ipv4(pf.destination.address)) {
			vals.src_dip = pf.destination.address;
		}
		else if (!(pf.destination.any || pf.destination.network == 'wanip' || pf.destination.network == `${pf.interface}ip`)) {
			approximate = true;
		}

		if (pf.source.not || pf.destination.not)
			approximate = true;

		op('firewall', 'add', 'redirect', vals);

		if (approximate)
			approx(`${label}: destination/negation details simplified to the interface address.`);
		else
			conv(`${label}.`);
	}

	// Reported-only sections -------------------------------------------------

	for (let u in model.unsupported_interfaces)
		skip(`${uc(u.key)} "${u.descr}" (${u.device}): ${u.reason} is not converted.`);

	for (let s in model.skipped)
		skip(`${s.count} item(s) in ${s.section}: ${s.note}`);

	for (let w in model.warnings)
		skip(w);

	approx('The root password is not imported; set it in LuCI or with passwd after first boot.');

	return {
		ops,
		report: rep,
		interfaces: map(filter(order, (k) => !ifs[k].v6), (k) => ({
			key: k,
			descr: ifs[k].descr,
			port: ifs[k].port,
			proto: ifs[k].values.proto,
			address: ifs[k].address,
			uplink: ifs[k].wanlike,
		})),
	};
};
