// Translate the vendor-neutral model into OpenWrt UCI operations.
//
// Device references are placeholders "${port:<freebsd port>}" that the
// first-boot applier resolves to the current Linux device by MAC address.
// Every decision is recorded in the report as converted, approximated, or
// skipped. Domain translators (fw.uc, vpn.uc, services.uc) share one
// context object.

'use strict';

import {
	is_ipv4, is_ipv6, ip2int, int2ip, netmask, network_of, in_subnet, valid_hostname, valid_domain, unique_ident, san_name
} from './util.uc';
import * as fw from './fw.uc';
import * as vpn from './vpn.uc';
import * as services from './services.uc';
import * as dhcpdns from './dhcpdns.uc';
import * as mwan from './mwan.uc';
import * as ipsec from './ipsec.uc';
import * as shaper from './shaper.uc';
import * as svc from './svc.uc';
import * as blocklists from './blocklists.uc';
import * as haproxy from './haproxy.uc';
import * as webgui from './webgui.uc';

const LAGG_POLICY = {
	failover: 'active-backup', lacp: '802.3ad', loadbalance: 'balance-xor',
	roundrobin: 'balance-rr', broadcast: 'broadcast',
};

const LAGG_HASH = { l2: 'layer2', 'l2,l3': 'layer2+3', l3: 'layer2+3', 'l3,l4': 'layer3+4', 'l2,l3,l4': 'layer3+4' };

function strip(values) {
	let out = {};

	for (let k, v in values)
		if (v != null)
			out[k] = v;

	return out;
}

function make_ctx(model, mapping, opts) {
	let ctx = {
		model, mapping, opts,
		catalog: opts.catalog,
		ops: [],
		rep: { converted: [], approximated: [], skipped: [] },
		ifs: {}, order: [], zone_of: {}, groups: {}, extra_zones: [], vpn_ifaces: {},
		dhcp_on: {}, uplinks: [], needed: {}, recommended: {}, passwordless: [],
		packages_report: [], netdevs: {}, netdev_order: [],
		anti_lockout: model.anti_lockout,
	};

	// IPv6 client interfaces and virtual IP aliases belong to their parent
	// interface's zone and get no zone, DHCP section, or uplink role.
	ctx.is_child = (k) => ctx.ifs[k]?.v6 || ctx.ifs[k]?.alias_of != null;
	ctx.vip_addrs = {};
	ctx.net_cidr = (i) => `${int2ip(network_of(i.ipv4.address, i.ipv4.prefix))}/${i.ipv4.prefix}`;

	ctx.conv = (msg) => push(ctx.rep.converted, msg);
	ctx.approx = (msg) => push(ctx.rep.approximated, msg);
	ctx.skip = (msg) => push(ctx.rep.skipped, msg);
	// Features with packages from outside the feeds are left out on request.
	ctx.declined = (f) => opts.unofficial === false && length(opts.catalog?.features?.[f]?.external ?? []) > 0;
	ctx.need = (f) => {
		if (!ctx.declined(f))
			ctx.needed[f] = true;
	};
	ctx.recommend = (f) => { ctx.recommended[f] = true; };

	ctx.op = function(config, kind, a, b, c) {
		if (kind == 'section')
			push(ctx.ops, { config, op: 'section', name: a, type: b, values: strip(c) });
		else if (kind == 'add')
			push(ctx.ops, { config, op: 'add', type: a, values: strip(b) });
		else if (kind == 'first')
			push(ctx.ops, { config, op: 'first', type: a, values: strip(b) });
		else if (kind == 'clear')
			push(ctx.ops, { config, op: 'clear', types: a, keep: b ?? [] });
	};

	// A VPN interface gets its own zone and joins an interface group.
	ctx.vpn_zone = function(iface, group) {
		if (!ctx.zone_of[iface]) {
			ctx.zone_of[iface] = iface;
			push(ctx.extra_zones, { name: iface, networks: [ iface ] });
		}

		ctx.groups[group] ??= [];
		push(ctx.groups[group], iface);
	};

	return ctx;
}

// Network devices ----------------------------------------------------------

function netdev(ctx, name, sid, values) {
	if (!ctx.netdevs[name]) {
		ctx.netdevs[name] = { sid, values: { name, ...values } };
		push(ctx.netdev_order, name);
	}

	return ctx.netdevs[name];
}

function l2dev(ctx, dev, depth) {
	let model = ctx.model;
	let mapping = ctx.mapping;

	if (depth > 4 || dev == null)
		return { error: 'device chain is too deep' };

	let d = model.devices[dev];

	if (!d) {
		if (dev in (mapping.disabled ?? []))
			return { error: `port ${dev} was excluded by the user` };

		if (mapping.ports[dev])
			return { dev: `\${port:${dev}}`, port: dev };

		return { error: `port ${dev} is not mapped to a network device` };
	}

	if (d.type == 'vlan') {
		let parent = l2dev(ctx, d.parent, depth + 1);

		if (parent.error)
			return parent;

		let name = `${parent.dev}.${d.tag}`;

		if (!ctx.netdevs[name]) {
			netdev(ctx, name, null, { type: '8021q', ifname: parent.dev, vid: `${d.tag}` });
			ctx.conv(`VLAN ${d.tag} on ${d.parent} (${dev}) -> 802.1Q device on ${parent.bond ?? 'the mapped port'}.`);
		}

		return { dev: name, port: parent.port, vlan: true };
	}

	if (d.type == 'pppoe')
		return l2dev(ctx, d.parent, depth + 1);

	if (d.type == 'lagg') {
		let policy = LAGG_POLICY[d.proto];
		let m = match(dev, /([0-9]+)$/);
		let name = `bond${m ? m[1] : '0'}`;

		if (ctx.netdevs[name])
			return { dev: name, port: join('+', d.members), bond: name };

		if (!policy)
			return { error: `LAGG protocol "${d.proto}" is not supported` };

		let ports = [];

		for (let p in d.members) {
			let r = l2dev(ctx, p, depth + 1);

			if (r.error || r.vlan)
				return { error: `LAGG ${dev} member ${p}: ${r.error ?? 'VLAN members are not supported'}` };

			push(ports, r.dev);
		}

		let vals = { type: 'bonding', ports, policy, monitor_mode: 'mii', monitor_interval: '100' };

		if (policy == 'active-backup')
			vals.primary = ports[0];

		if (policy == '802.3ad' || policy == 'balance-xor')
			vals.xmit_hash_policy = LAGG_HASH[replace(d.hash ?? 'l2,l3', / /g, '')] ?? 'layer2+3';

		netdev(ctx, name, name, vals);
		ctx.need('bonding');
		ctx.conv(`LAGG ${dev} "${d.descr}" (${d.proto}: ${join(', ', d.members)}) -> bonding device ${name} (${policy}).`);

		return { dev: name, port: join('+', d.members), bond: name };
	}

	return { error: `${d.kind ?? d.type} device ${dev} is not supported here` };
}

// Interfaces ----------------------------------------------------------------

function iface_by_key(model, key) {
	for (let i in model.interfaces)
		if (i.key == key)
			return i;

	return null;
}

function translate_interfaces(ctx) {
	let model = ctx.model;
	let ifs = ctx.ifs;
	let order = ctx.order;
	let gw_by_name = ctx.gw_by_name;
	let bridge_member = {};

	for (let i in model.interfaces) {
		let d = model.devices[i.device];

		if (i.enabled && d?.type == 'bridge')
			for (let m in d.members)
				bridge_member[m] = i.key;
	}

	for (let i in model.interfaces) {
		let label = `${uc(i.key)} "${i.descr}" (${i.device})`;

		if (i.kind != 'network') {
			if (i.enabled)
				ctx.vpn_ifaces[i.key] = i.device;

			continue;
		}

		if (bridge_member[i.key]) {
			ctx.conv(`${label}: member of the bridge on ${bridge_member[i.key]}.`);
			continue;
		}

		if (!i.enabled) {
			ctx.skip(`${label}: disabled in the source configuration.`);
			continue;
		}

		if (i.ipv4.mode == 'unsupported') {
			ctx.skip(`${label}: IPv4 type "${i.ipv4.value}" is not supported.`);
			continue;
		}

		let dev = model.devices[i.device];
		let l2;
		let netname;

		if (dev?.type == 'bridge') {
			let ports = [];
			let names = [];
			let err = null;

			for (let m in dev.members) {
				let mi = iface_by_key(model, m);
				let r = mi ? l2dev(ctx, mi.device, 0) : { error: `member ${m} does not exist` };

				if (r.error) {
					err = r.error;
					break;
				}

				push(ports, r.dev);
				push(names, r.port);
			}

			if (err) {
				ctx.skip(`${label}: bridge member ${err}.`);
				continue;
			}

			netname = i.key == 'lan' ? 'br-lan' : `br-${i.key}`;
			netdev(ctx, netname, i.key == 'lan' ? 'br_lan' : `br_${i.key}`, { type: 'bridge', ports, stp: dev.stp ? '1' : null });
			l2 = { dev: netname, port: join('+', names) };
			ctx.conv(`Bridge ${i.device} "${dev.descr}" (${join(', ', dev.members)}) -> ${netname}.`);
		}
		else {
			l2 = l2dev(ctx, i.device, 0);

			if (l2.error) {
				ctx.skip(`${label}: ${l2.error}.`);
				continue;
			}

			netname = l2.dev;

			if (i.key == 'lan') {
				netdev(ctx, 'br-lan', 'br_lan', { type: 'bridge', ports: [ l2.dev ] });
				netname = 'br-lan';
			}
		}

		if (i.spoofmac || i.mtu) {
			let nd = ctx.netdevs[netname] ?? netdev(ctx, netname, null, {});

			if (i.spoofmac)
				nd.values.macaddr = i.spoofmac;

			if (i.mtu)
				nd.values.mtu = `${i.mtu}`;

			ctx.conv(`${label}: MTU/MAC override.`);
		}

		let values = { device: netname };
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
				ctx.approx(`${label}: gateway "${i.gateway}" could not be resolved to an on-link IPv4 address.`);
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
				ctx.skip(`${label}: PPPoE device settings were not found.`);
				continue;
			}

			if (match(ppp.username ?? '', /[[:cntrl:]]/) || match(ppp.password ?? '', /[[:cntrl:]]/)) {
				ctx.skip(`${label}: PPPoE credentials contain control characters.`);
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
				ctx.approx(`${label}: multilink PPP ports ${join(', ', ppp.extra_ports)} are ignored.`);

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
				ctx.conv(`${label}: IPv6 over PPPoE (automatic DHCPv6 child interface).`);
			}
			else {
				v6name = `${i.key}6`;
				push(order, v6name);
				ifs[v6name] = { key: v6name, values: { device: netname, proto: 'dhcpv6', reqaddress: 'try', reqprefix: 'auto' }, v6: true };

				if (i.ipv6.mode == 'slaac')
					ctx.approx(`${label}: SLAAC is mapped to a DHCPv6 client.`);
				else
					ctx.conv(`${label}: DHCPv6 client as interface ${v6name}.`);
			}
		}
		else if (i.ipv6.mode == 'track6') {
			values.ip6assign = '64';

			let pid = int(i.ipv6.prefix_id ?? '0');

			if (pid > 0)
				values.ip6hint = sprintf('%x', pid);

			ctx.conv(`${label}: tracked IPv6 prefix -> ip6assign.`);
		}
		else if (i.ipv6.mode == 'static') {
			values.ip6addr = `${i.ipv6.address}/${i.ipv6.prefix}`;

			let g = i.gatewayv6 ? gw_by_name[i.gatewayv6] : null;

			if (g?.address && g.family == 6)
				values.ip6gw = g.address;

			ctx.conv(`${label}: static IPv6 address.`);
		}
		else if (i.ipv6.mode == 'unsupported') {
			ctx.skip(`${label}: IPv6 type "${i.ipv6.value}" is not supported.`);
		}

		push(order, i.key);
		ifs[i.key] = { key: i.key, descr: i.descr, values, wanlike, v6name, port: l2.port, address, ipv4: i.ipv4, src: i };
		ctx.zone_of[i.key] = i.key;
		ctx.conv(`${label} -> ${i.key}: ${values.proto}${address != '' ? ' ' + address : ''}.`);
	}

	// Filter rules on bridge members apply to the bridge zone.
	for (let m, b in bridge_member)
		if (ctx.zone_of[b]) {
			ctx.zone_of[m] = b;
		}

	if (!ifs.lan)
		ctx.approx('The source has no enabled LAN interface; OpenWrt LAN conventions (br-lan) are not used.');

	// Uplink metrics: keep the source default WAN preferred.
	let uplinks = filter(order, (k) => ifs[k].wanlike && !ctx.is_child(k));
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

		ctx.approx(`Multiple uplinks (${join(', ', uplinks)}): ${primary} is preferred; others get higher route metrics${length(model.gateway_groups) || (model.product == 'opnsense' && model.gw_switch_default) ? (ctx.declined('multiwan') ? '' : ' (mwan3 handles failover and balancing)') : ''}.`);
	}

	ctx.uplinks = uplinks;
	ctx.primary_uplink = primary;
}

// Virtual IPs ----------------------------------------------------------------

function translate_vips(ctx) {
	let ifs = ctx.ifs;
	let carp_by_uniqid = {};
	let used = {};
	let n = 0;

	for (let k in ctx.order)
		used[k] = true;

	for (let v in ctx.model.vips)
		if (v.uniqid)
			carp_by_uniqid[`_vip${v.uniqid}`] = v;

	for (let v in ctx.model.vips) {
		n++;

		let label = `Virtual IP ${v.address ?? 'invalid'}${v.prefix != null ? '/' + v.prefix : ''} (${v.mode}${v.descr != '' ? ', "' + v.descr + '"' : ''})`;
		// An IP alias stacked on a CARP address names that VIP as its interface.
		let key = carp_by_uniqid[v.interface]?.interface ?? v.interface;
		let i = ifs[key];

		if (!v.address || v.prefix == null || v.mode == 'unknown') {
			ctx.skip(`${label}: invalid address or mode.`);
			continue;
		}

		if (!i || ctx.is_child(key)) {
			ctx.skip(`${label}: interface ${key} was not converted.`);
			continue;
		}

		let host_prefix = (v.family == 4) ? 32 : 128;

		if (v.mode in [ 'proxyarp', 'other' ] && v.prefix != host_prefix) {
			ctx.skip(`${label}: ${v.mode == 'other' ? 'routed' : 'proxy ARP'} networks are not converted; add the addresses or routes manually.`);
			continue;
		}

		let cidr = `${v.address}/${v.prefix}`;

		if (v.family == 6) {
			if (!i.values.ip6addr) {
				ctx.skip(`${label}: ${key} has no static IPv6 address.`);
				continue;
			}

			if (type(i.values.ip6addr) != 'array')
				i.values.ip6addr = [ i.values.ip6addr ];

			push(i.values.ip6addr, cidr);
		}
		else if (i.values.proto == 'static') {
			if (type(i.values.ipaddr) != 'array') {
				i.values.ipaddr = [ `${i.ipv4.address}/${i.ipv4.prefix}` ];
				i.values.netmask = null;
			}

			push(i.values.ipaddr, cidr);
		}
		else if (i.values.proto in [ 'dhcp', 'pppoe' ]) {
			// Addresses on a dynamic uplink live on an alias interface.
			let alias = unique_ident(`${key}_vip`, 15, used, 'vip');

			ifs[alias] = { key: alias, alias_of: key, values: { device: `@${key}`, proto: 'static', ipaddr: [ cidr ] } };
			push(ctx.order, alias);
			i.aliases ??= [];
			push(i.aliases, alias);
			ctx.zone_of[alias] = ctx.zone_of[key];
		}
		else {
			ctx.skip(`${label}: ${key} has no address to add it to.`);
			continue;
		}

		ctx.vip_addrs[v.address] = key;

		if (v.mode == 'ipalias')
			ctx.conv(`${label} -> additional address on ${key}.`);
		else if (v.mode == 'carp')
			ctx.approx(`${label} -> plain address on ${key}; CARP high availability (VHID ${v.vhid ?? '?'}) is not converted. ha-cluster is installed disabled for a cluster set up under Services > High Availability.`);
		else
			ctx.approx(`${label} -> address ${cidr} on ${key}; the router answers for it instead of ${v.mode == 'other' ? 'routing it' : 'proxy ARP'}.`);
	}
}

function emit_network(ctx) {
	for (let name in ctx.netdev_order) {
		let nd = ctx.netdevs[name];

		if (nd.sid)
			ctx.op('network', 'section', nd.sid, 'device', nd.values);
		else
			ctx.op('network', 'add', 'device', nd.values);
	}

	for (let k in ctx.order)
		ctx.op('network', 'section', k, 'interface', ctx.ifs[k].values);
}

// Routes, DHCP, DNS, system --------------------------------------------------

function translate_routes(ctx) {
	for (let r in ctx.model.routes) {
		let label = `Route ${r.address}/${r.prefix} via ${r.gateway}`;

		if (!r.enabled) {
			ctx.skip(`${label}: disabled in the source configuration.`);
			continue;
		}

		let g = ctx.gw_by_name[r.gateway];

		if (!g?.address || !ctx.ifs[g.interface]) {
			ctx.skip(`${label}: gateway or its interface was not converted.`);
			continue;
		}

		if (r.family == 4)
			ctx.op('network', 'add', 'route', { interface: g.interface, target: r.address, netmask: netmask(r.prefix), gateway: g.address });
		else
			ctx.op('network', 'add', 'route6', { interface: g.interface, target: `${r.address}/${r.prefix}`, gateway: g.address });

		ctx.conv(`${label} (${g.address} on ${g.interface}).`);
	}
}

function translate_dhcp(ctx) {
	let ifs = ctx.ifs;
	let dhcp_on = ctx.dhcp_on;

	for (let d in ctx.model.dhcp) {
		let i = ifs[d.interface];
		let label = `DHCP ${d.start}-${d.end} on ${d.interface}`;

		if (!i) {
			ctx.skip(`${label}: interface was not converted.`);
			continue;
		}

		if (i.ipv4?.mode != 'static' || !in_subnet(d.start, i.ipv4.address, i.ipv4.prefix) ||
		    !in_subnet(d.end, i.ipv4.address, i.ipv4.prefix) || ip2int(d.end) < ip2int(d.start)) {
			ctx.skip(`${label}: range does not fit the interface subnet.`);
			continue;
		}

		if (exists(dhcp_on, d.interface)) {
			ctx.approx(`${label}: additional range ignored; OpenWrt uses one pool per interface.`);
			continue;
		}

		if (length(d.pools))
			ctx.approx(`${label}: ${length(d.pools)} additional pool(s) ignored; dnsmasq uses one pool per interface.`);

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

		ctx.op('dhcp', 'section', d.interface, 'dhcp', vals);
		dhcp_on[d.interface] = d.enabled;
		ctx.conv(`${label}${d.enabled ? '' : ' (disabled)'} -> start ${vals.start}, limit ${vals.limit}.`);
	}

	for (let k in ctx.order) {
		if (exists(dhcp_on, k) || ctx.is_child(k))
			continue;

		let vals = { interface: k, ignore: '1' };

		if (ifs[k].values.ip6assign) {
			vals.ra = 'server';
			vals.dhcpv6 = 'server';
			delete vals.ignore;
			vals.dhcpv4 = 'disabled';
		}

		ctx.op('dhcp', 'section', k, 'dhcp', vals);
	}

	let hosts = {};

	for (let l in ctx.model.static_leases) {
		let label = `Static lease ${l.mac}${l.ip ? ' -> ' + l.ip : ''}`;

		if (!l.ip) {
			ctx.skip(`${label}: no IPv4 address.`);
			continue;
		}

		let vals = { mac: l.mac, ip: l.ip };

		if (valid_hostname(l.hostname)) {
			vals.name = l.hostname;

			// The source put static mappings into DNS; dnsmasq does that only
			// with "dns" (otherwise just while the host holds a lease).
			if (dhcpdns.registers_static(ctx.model))
				vals.dns = '1';
		}

		// dnsmasq does not start with two entries for one address, but one
		// entry can name several devices, such as the wired and the wireless
		// port of a laptop.
		let first = hosts[l.ip];

		if (first) {
			if (!(l.mac in first.mac))
				push(first.mac, l.mac);

			if (vals.name && !first.name) {
				first.name = vals.name;
				first.dns = vals.dns;
			}
			else if (vals.dns && vals.name != first.name) {
				ctx.op('dhcp', 'add', 'domain', { name: valid_domain(ctx.model.system.domain) ?
					`${vals.name}.${ctx.model.system.domain}` : vals.name, ip: l.ip });
			}

			ctx.approx(`${label}: shares one entry${first.name ? ' (' + first.name + ')' : ''} with another device that has this address.`);
			continue;
		}

		hosts[l.ip] = { ...vals, mac: [ l.mac ] };
		ctx.conv(`${label}${vals.name ? ' (' + vals.name + ')' : ''}.`);
	}

	for (let ip, vals in hosts)
		ctx.op('dhcp', 'add', 'host', { ...vals, mac: length(vals.mac) > 1 ? vals.mac : vals.mac[0] });
}

function translate_dns(ctx) {
	let model = ctx.model;
	let dnsmasq = {};
	let servers = [];
	let role = dhcpdns.dnsmasq_dns_role(ctx);

	if (valid_domain(model.system.domain)) {
		dnsmasq.domain = model.system.domain;
		dnsmasq.local = `/${model.system.domain}/`;
		ctx.conv(`Local domain ${model.system.domain}.`);
	}

	for (let h in model.dns_hosts) {
		let name = h.domain ? `${h.host}.${h.domain}` : h.host;

		if (!valid_domain(name)) {
			ctx.skip(`DNS host override "${name}": invalid name.`);
			continue;
		}

		ctx.op('dhcp', 'add', 'domain', { name, ip: h.ip });
		ctx.conv(`DNS host override ${name} -> ${h.ip}.`);
	}

	// Reserved Kea names in dnsmasq DNS (only when the source registered them).
	if (role.full)
		for (let r in ctx.reservation_names ?? []) {
			let name = valid_domain(model.system.domain) ? `${r.host}.${model.system.domain}` : r.host;

			ctx.op('dhcp', 'add', 'domain', { name, ip: r.ip });
			ctx.conv(`DHCP reservation name ${name} -> ${r.ip} in local DNS.`);
		}

	// With Unbound, dnsmasq keeps local names only; Unbound gets the upstream
	// servers and domain overrides.
	if (!role.full) {
		dnsmasq.port = role.port;

		if (length(keys(dnsmasq)))
			ctx.op('dhcp', 'first', 'dnsmasq', dnsmasq);

		return;
	}

	for (let d in model.dns_domains) {
		if (!valid_domain(d.domain)) {
			ctx.skip(`DNS domain override "${d.domain}": invalid name.`);
			continue;
		}

		push(servers, `/${d.domain}/${d.server}`);

		if (d.tls)
			ctx.approx(`DNS domain override ${d.domain} used DNS over TLS; it is forwarded in plain DNS.`);
		else
			ctx.conv(`DNS domain override ${d.domain} -> ${d.server}.`);
	}

	if (length(model.system.dns)) {
		push(servers, ...model.system.dns);

		if (model.system.dns_allow_override)
			ctx.approx(`Upstream DNS servers ${join(', ', model.system.dns)} are added to the servers learned from the uplink.`);
		else {
			dnsmasq.noresolv = '1';
			ctx.conv(`Upstream DNS servers ${join(', ', model.system.dns)} (uplink DNS ignored).`);
		}
	}

	if (length(servers))
		dnsmasq.server = servers;

	if (length(keys(dnsmasq)))
		ctx.op('dhcp', 'first', 'dnsmasq', dnsmasq);
}

function translate_system(ctx) {
	let model = ctx.model;
	let sys = {};

	if (valid_hostname(model.system.hostname)) {
		sys.hostname = model.system.hostname;
		ctx.conv(`Hostname ${model.system.hostname}.`);
	}
	else if (model.system.hostname) {
		// pfSense accepts names such as "fw_primary".
		let name = replace(replace(model.system.hostname, /[^A-Za-z0-9-]+/g, '-'), /^-+|-+$/g, '');

		if (valid_hostname(name)) {
			sys.hostname = name;
			ctx.approx(`Hostname ${san_name(model.system.hostname)} is not valid on OpenWrt; ${name} is used.`);
		}
		else {
			ctx.skip(`Hostname "${san_name(model.system.hostname)}" is not valid on OpenWrt; the default is kept.`);
		}
	}

	if (model.system.timezone) {
		let tz = ctx.opts.zoneinfo?.[model.system.timezone];

		if (tz) {
			sys.zonename = model.system.timezone;
			sys.timezone = tz;
			ctx.conv(`Time zone ${model.system.timezone}.`);
		}
		else {
			ctx.skip(`Time zone "${model.system.timezone}" is unknown to this OpenWrt release; UTC is kept.`);
		}
	}

	if (length(keys(sys)))
		ctx.op('system', 'first', 'system', sys);

	let ntp = filter(model.system.ntp, (s) => valid_domain(s) || is_ipv4(s) || is_ipv6(s));

	if (length(ntp)) {
		ctx.op('system', 'section', 'ntp', 'timeserver', { enabled: '1', server: ntp });
		ctx.conv(`NTP servers ${join(', ', ntp)}.`);
	}
}

// Packages -------------------------------------------------------------------

function resolve_packages(ctx) {
	let cat = ctx.catalog ?? { features: {} };
	let required = {};
	let recommended = {};
	let external = {};

	function add(set, f) {
		let e = cat.features?.[f];

		for (let p in e?.packages ?? [])
			set[p] = true;

		for (let p in e?.external ?? [])
			external[p] = set === required ? 'required' : (external[p] ?? 'recommended');
	}

	for (let f in keys(ctx.needed))
		add(required, f);

	for (let f in keys(ctx.recommended))
		if (!ctx.needed[f])
			add(recommended, f);

	for (let p in keys(required))
		delete recommended[p];

	return {
		features: sort(keys(ctx.needed)),
		required: sort(keys(required)),
		recommended: sort(keys(recommended)),
		external: map(sort(keys(external)), (p) => ({ name: p, use: external[p], ...(cat.external?.[p] ?? {}) })),
		report: ctx.packages_report,
	};
}

// Entry point ----------------------------------------------------------------

export function translate(model, mapping, opts) {
	let ctx = make_ctx(model, mapping, opts ?? {});

	ctx.gw_by_name = {};

	for (let g in model.gateways)
		ctx.gw_by_name[g.name] = g;

	ctx.op('network', 'clear', [ 'interface', 'device', 'route', 'route6' ], [ 'loopback' ]);
	ctx.op('dhcp', 'clear', [ 'dhcp', 'host', 'domain' ]);
	ctx.op('firewall', 'clear', [ 'zone', 'forwarding', 'redirect', 'rule', 'nat', 'ipset' ]);

	if (length(model.ddns))
		ctx.op('ddns', 'clear', [ 'service' ]);

	translate_interfaces(ctx);
	translate_vips(ctx);
	translate_routes(ctx);
	dhcpdns.choose(ctx);

	if (ctx.dhcp_backend == 'kea' && !dhcpdns.emit_kea(ctx))
		ctx.dhcp_backend = 'dnsmasq';

	if (ctx.dhcp_backend != 'kea') {
		dhcpdns.kea_to_dnsmasq(ctx);
		translate_dhcp(ctx);
	}

	translate_dns(ctx);
	dhcpdns.emit_dns_backend(ctx);
	translate_system(ctx);

	vpn.emit(ctx);

	for (let g, members in model.ifgroups ?? {}) {
		let zones = filter(map(members, (m) => ctx.zone_of[m]), (z) => z != null);

		if (length(zones)) {
			ctx.groups[lc(g)] ??= [];
			push(ctx.groups[lc(g)], ...zones);
		}
	}

	emit_network(ctx);
	ipsec.emit(ctx);
	services.emit(ctx);
	svc.emit(ctx);
	blocklists.emit(ctx);
	haproxy.emit(ctx);
	webgui.emit(ctx);
	fw.emit(ctx);

	if (ctx.model.certificate_authorities)
		ctx.skip(`Certificates: ${ctx.model.certificate_authorities} certificate authorities and their certificates are not imported, except those of a converted OpenVPN instance${ctx.haproxy_certs ? ' or HAProxy service' : ''}.`);
	ipsec.emit_firewall(ctx);
	mwan.emit(ctx);
	shaper.emit(ctx);
	services.emit_late(ctx);

	// A cluster that serves DHCP with Kea replicates leases through Kea's
	// own high availability hooks.
	if (ctx.needed.ha && ctx.needed.kea)
		ctx.need('ha-kea');

	for (let u in model.unsupported_interfaces)
		if (!(u.device == 'enc0' && ctx.ipsec_zone))
			ctx.skip(`${uc(u.key)} "${u.descr}" (${u.device}): ${u.reason} is not converted.`);

	for (let k, dev in ctx.vpn_ifaces)
		if (!ctx.zone_of[k])
			ctx.skip(`${uc(k)} (${dev}): the VPN instance behind this interface was not converted.`);

	for (let s in model.skipped)
		ctx.skip(`${s.count} item(s) in ${s.section}: ${s.note}`);

	for (let w in model.warnings)
		ctx.skip(w);

	ctx.approx('The root password is not imported; set it in LuCI or with passwd after first boot.');

	if (length(ctx.passwordless))
		ctx.approx(`Imported users have no password: ${join(', ', ctx.passwordless)}. Set one with passwd USER after first boot.`);

	return {
		ops: ctx.ops,
		report: ctx.rep,
		blocks_lost: ctx.lost_blocks,
		packages: resolve_packages(ctx),
		backends: {
			dhcp_source: ctx.model.dhcp_source, dhcp: ctx.dhcp_backend, luci_kea: ctx.luci_kea,
			dns_source: ctx.model.dns_source, dns: ctx.dns_backend,
		},
		interfaces: map(filter(ctx.order, (k) => !ctx.is_child(k)), (k) => ({
			key: k,
			descr: ctx.ifs[k].descr,
			port: ctx.ifs[k].port,
			proto: ctx.ifs[k].values.proto,
			address: ctx.ifs[k].address,
			uplink: ctx.ifs[k].wanlike,
		})),
	};
};
