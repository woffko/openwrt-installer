// pfSense / OPNsense config.xml adapters producing a vendor-neutral model.
//
// Both products descend from m0n0wall and share most legacy sections. The
// adapters read what both products write and fall back to the newer
// OPNsense MVC sections where those replace legacy ones.

'use strict';

import { at, all, kids, kid, txt, raw, flag } from './xml.uc';
import { is_ipv4, is_ipv6, is_cidr4, valid_prefix, nonempty, words, b64_or_plain } from './util.uc';
import * as fw from './fw.uc';
import * as vpn from './vpn.uc';
import * as services from './services.uc';
import * as ipsec from './ipsec.uc';
import * as shaper from './shaper.uc';
import * as svc from './svc.uc';
import * as blocklists from './blocklists.uc';
import * as haproxy from './haproxy.uc';
import * as webgui from './webgui.uc';


function add_skip(model, section, count, note) {
	if (count > 0)
		push(model.skipped, { section, count, note });
}

// Product detection ------------------------------------------------------

export function detect(root) {
	if (root?.name == 'pfsense')
		return 'pfsense';

	if (root?.name == 'opnsense')
		return 'opnsense';

	return null;
};

// Interfaces -------------------------------------------------------------

const SKIP_IF_PREFIX = /^(lo[0-9]|enc[0-9]|pflog|pfsync|ipsec[0-9]|gif[0-9]|gre[0-9]|tun[0-9]|tap[0-9])/;

// Virtual devices that a VPN translator owns instead of a physical port.
function virtual_kind(dev) {
	if (match(dev, /^(tun_wg[0-9]+|wg[0-9]+)$/))
		return 'wireguard';

	if (match(dev, /^ovpn[cs][0-9]+$/))
		return 'openvpn';

	return null;
}

function read_interfaces(root, model) {
	let ifaces = at(root, 'interfaces');

	for (let n in ifaces?.children ?? []) {
		let key = n.name;
		let dev = txt(n, 'if');

		if (!dev || match(dev, /^lo[0-9]+$/) || txt(n, 'type') == 'group' || flag(n, 'virtual') && match(dev, /^lo/))
			continue;

		if (!match(key, /^[a-z][a-z0-9_]{0,14}$/)) {
			push(model.warnings, `Interface key "${key}" is not a valid OpenWrt interface name and was skipped.`);
			continue;
		}

		if (!match(dev, /^[A-Za-z][A-Za-z0-9_.]{0,30}$/)) {
			push(model.warnings, `Interface ${key} uses an invalid device name and was skipped.`);
			continue;
		}

		if (match(dev, SKIP_IF_PREFIX)) {
			push(model.unsupported_interfaces, { key, device: dev, descr: txt(n, 'descr') ?? '', reason: 'tunnel or virtual interface' });
			continue;
		}

		let ipaddr = txt(n, 'ipaddr') ?? '';
		let subnet = txt(n, 'subnet');
		let ipv4 = { mode: 'none' };

		if (is_ipv4(ipaddr) && valid_prefix(subnet, 32))
			ipv4 = { mode: 'static', address: ipaddr, prefix: int(subnet) };
		else if (ipaddr == 'dhcp')
			ipv4 = { mode: 'dhcp', hostname: nonempty(txt(n, 'dhcphostname')) };
		else if (ipaddr == 'pppoe' || match(dev, /^pppoe[0-9]+$/))
			ipv4 = { mode: 'pppoe' };
		else if (ipaddr != '')
			ipv4 = { mode: 'unsupported', value: ipaddr };

		let ipaddrv6 = txt(n, 'ipaddrv6') ?? '';
		let ipv6 = { mode: 'none' };

		if (is_ipv6(ipaddrv6) && valid_prefix(txt(n, 'subnetv6'), 128))
			ipv6 = { mode: 'static', address: ipaddrv6, prefix: int(txt(n, 'subnetv6')) };
		else if (ipaddrv6 == 'dhcp6')
			ipv6 = { mode: 'dhcp6', pd_len: nonempty(txt(n, 'dhcp6-ia-pd-len')) };
		else if (ipaddrv6 == 'slaac')
			ipv6 = { mode: 'slaac' };
		else if (ipaddrv6 == 'track6' || ipaddrv6 == 'idassoc6')
			ipv6 = { mode: 'track6', upstream: nonempty(txt(n, 'track6-interface')),
				prefix_id: nonempty(txt(n, 'track6-prefix-id')) };
		else if (ipaddrv6 != '')
			ipv6 = { mode: 'unsupported', value: ipaddrv6 };

		push(model.interfaces, {
			key,
			descr: nonempty(txt(n, 'descr')) ?? uc(key),
			enabled: flag(n, 'enable'),
			device: dev,
			kind: virtual_kind(dev) ?? 'network',
			ipv4,
			ipv6,
			gateway: nonempty(txt(n, 'gateway')),
			gatewayv6: nonempty(txt(n, 'gatewayv6')),
			mtu: match(txt(n, 'mtu') ?? '', /^[0-9]{3,5}$/) ? int(txt(n, 'mtu')) : null,
			spoofmac: match(lc(txt(n, 'spoofmac') ?? ''), /^([0-9a-f]{2}:){5}[0-9a-f]{2}$/) ? lc(txt(n, 'spoofmac')) : null,
			blockpriv: flag(n, 'blockpriv'),
			blockbogons: flag(n, 'blockbogons'),
		});
	}
}

function read_devices(root, model) {
	const DEV_RE = /^[A-Za-z][A-Za-z0-9_.]{0,30}$/;

	for (let v in all(root, 'vlans/vlan')) {
		let parent = txt(v, 'if');
		let tag = txt(v, 'tag');
		let name = txt(v, 'vlanif') ?? (parent && tag ? `${parent}.${tag}` : null);

		if (!match(parent ?? '', DEV_RE) || !match(name ?? '', DEV_RE) ||
		    !match(tag ?? '', /^[0-9]{1,4}$/) || int(tag) < 1 || int(tag) > 4094) {
			push(model.warnings, 'A VLAN entry with an invalid parent or tag was skipped.');
			continue;
		}

		model.devices[name] = { type: 'vlan', parent, tag: int(tag), pcp: nonempty(txt(v, 'pcp')), descr: txt(v, 'descr') ?? '' };
	}

	for (let p in all(root, 'ppps/ppp')) {
		let name = txt(p, 'if');
		let kind = txt(p, 'type');

		if (!name)
			continue;

		if (kind != 'pppoe') {
			model.devices[name] = { type: 'unsupported', kind: kind ?? 'ppp' };
			continue;
		}

		let ports = filter(words(txt(p, 'ports')), (w) => match(w, DEV_RE));

		model.devices[name] = {
			type: 'pppoe',
			parent: ports[0],
			extra_ports: slice(ports, 1),
			username: raw(p, 'username') ?? '',
			password: b64_or_plain(raw(p, 'password') ?? ''),
			service: nonempty(txt(p, 'provider')),
			mtu: match(txt(p, 'mtu') ?? '', /^[0-9]{3,5}$/) ? int(txt(p, 'mtu')) : null,
		};
	}

	for (let l in all(root, 'laggs/lagg')) {
		let name = txt(l, 'laggif');
		let members = filter(words(txt(l, 'members')), (w) => match(w, DEV_RE));

		if (!match(name ?? '', DEV_RE) || !length(members)) {
			push(model.warnings, 'A LAGG entry without a valid name or members was skipped.');
			continue;
		}

		model.devices[name] = {
			type: 'lagg', members, proto: txt(l, 'proto') ?? 'failover',
			descr: txt(l, 'descr') ?? '', hash: nonempty(txt(l, 'lagghash')),
		};
	}

	for (let b in all(root, 'bridges/bridged')) {
		let name = txt(b, 'bridgeif');
		let members = filter(words(txt(b, 'members')), (w) => match(w, /^[a-z][a-z0-9_]{0,14}$/));

		if (!match(name ?? '', DEV_RE) || !length(members)) {
			push(model.warnings, 'A bridge entry without a valid name or members was skipped.');
			continue;
		}

		model.devices[name] = {
			type: 'bridge', members, descr: txt(b, 'descr') ?? '',
			stp: txt(b, 'proto') == 'stp' || txt(b, 'proto') == 'rstp' ? (length(words(txt(b, 'stp'))) > 0) : false,
		};
	}
}

// Gateways and routes -----------------------------------------------------

function number(v) {
	return match(v ?? '', /^[0-9]{1,7}$/) ? int(v) : null;
}

function read_gateways(root, model) {
	let items = [ ...all(root, 'gateways/gateway_item'), ...all(root, 'OPNsense/Gateways/gateway_item') ];
	let default4 = txt(root, 'gateways/defaultgw4');
	let default6 = txt(root, 'gateways/defaultgw6');

	for (let g in items) {
		let name = txt(g, 'name');
		let addr = txt(g, 'gateway');

		if (!name || flag(g, 'disabled'))
			continue;

		let family = txt(g, 'ipprotocol') == 'inet6' ? 6 : 4;
		let monitor = txt(g, 'monitor');

		push(model.gateways, {
			name,
			interface: txt(g, 'interface'),
			address: (family == 4 ? is_ipv4(addr) : is_ipv6(addr)) ? addr : null,
			dynamic: addr == null || addr == '' || addr == 'dynamic',
			family,
			default: (txt(g, 'defaultgw') == '1') || name == default4 || name == default6,
			monitor: (family == 4 ? is_ipv4(monitor) : is_ipv6(monitor)) ? monitor : null,
			monitor_disable: flag(g, 'monitor_disable'),
			weight: number(txt(g, 'weight')),
			priority: number(txt(g, 'priority')),
			// pfSense keeps the probe interval in milliseconds, OPNsense in seconds.
			interval_ms: number(txt(g, 'interval')) == null ? null :
				(model.product == 'opnsense' ? number(txt(g, 'interval')) * 1000 : number(txt(g, 'interval'))),
			latencylow: number(txt(g, 'latencylow')),
			latencyhigh: number(txt(g, 'latencyhigh')),
			losslow: number(txt(g, 'losslow')),
			losshigh: number(txt(g, 'losshigh')),
		});
	}

	// Gateway groups: tiers of gateways. pfSense lists "GATEWAY|TIER|VIP"
	// items; OPNsense keeps tier N in <item> (N = 1) or <itemN>.
	for (let g in all(root, 'gateways/gateway_group')) {
		let name = txt(g, 'name');
		let tiers = {};

		if (!name)
			continue;

		for (let c in g.children ?? []) {
			let m = match(c.name, /^item([0-9]?)$/);

			if (!m)
				continue;

			for (let v in split(trim(c.text), ',')) {
				let p = split(trim(v), '|');
				let tier = (length(p) > 1) ? int(p[1]) : (m[1] == '' ? 1 : int(m[1]));

				if (p[0] != '' && tier >= 1 && tier <= 5) {
					tiers[tier] ??= [];
					push(tiers[tier], p[0]);
				}
			}
		}

		push(model.gateway_groups, {
			name,
			trigger: txt(g, 'trigger') ?? 'down',
			descr: txt(g, 'descr') ?? '',
			tiers: map(sort(map(keys(tiers), (k) => int(k))), (t) => ({ tier: t, gateways: tiers[t] })),
		});
	}

	model.default_gw4 = nonempty(default4);
	model.gw_switch_default = flag(root, 'system/gw_switch_default');
	model.skip_rules_gw_down = flag(root, 'system/skip_rules_gw_down');
	model.lb_sticky = flag(root, 'system/lb_use_sticky');
}

function read_routes(root, model) {
	for (let r in all(root, 'staticroutes/route')) {
		let network = txt(r, 'network') ?? '';
		let m = match(network, /^([^\/]+)\/([0-9]{1,3})$/);
		let disabled = flag(r, 'disabled') || (at(r, 'enabled') && !flag(r, 'enabled'));

		if (!m || (!is_ipv4(m[1]) && !is_ipv6(m[1]))) {
			push(model.warnings, `Static route "${network}" has an unsupported network and was skipped.`);
			continue;
		}

		push(model.routes, {
			address: m[1],
			prefix: int(m[2]),
			family: is_ipv4(m[1]) ? 4 : 6,
			gateway: txt(r, 'gateway'),
			descr: txt(r, 'descr') ?? '',
			enabled: !disabled,
		});
	}
}

// System -----------------------------------------------------------------

function read_system(root, model) {
	let s = at(root, 'system');

	model.system = {
		hostname: nonempty(txt(s, 'hostname')),
		domain: nonempty(txt(s, 'domain')),
		timezone: nonempty(txt(s, 'timezone')),
		dns: filter(map(kids(s, 'dnsserver'), (n) => trim(n.text)), (v) => is_ipv4(v) || is_ipv6(v)),
		dns_allow_override: flag(s, 'dnsallowoverride'),
		ntp: words(txt(s, 'timeservers')),
	};
}

// DHCP -------------------------------------------------------------------

function lease_seconds(v) {
	return match(v ?? '', /^[0-9]{2,9}$/) ? int(v) : null;
}

function ipv4_list(node, name) {
	return filter(map(kids(node, name), (c) => trim(c.text)), (v) => is_ipv4(v));
}

function read_dhcp_legacy(root, model) {
	for (let n in at(root, 'dhcpd')?.children ?? []) {
		let from = txt(n, 'range/from');
		let to = txt(n, 'range/to');

		if (is_ipv4(from) && is_ipv4(to)) {
			// Additional pools (pfSense "pool" entries) of the same subnet.
			let pools = [];

			for (let p in kids(n, 'pool')) {
				let pf = txt(p, 'range/from');
				let pt = txt(p, 'range/to');

				if (is_ipv4(pf) && is_ipv4(pt))
					push(pools, [ pf, pt ]);
			}

			push(model.dhcp, {
				interface: n.name,
				enabled: flag(n, 'enable'),
				start: from,
				end: to,
				pools,
				lease_time: lease_seconds(txt(n, 'defaultleasetime')),
				options: {
					dns: ipv4_list(n, 'dnsserver'),
					routers: is_ipv4(txt(n, 'gateway')) ? [ txt(n, 'gateway') ] : [],
					ntp: ipv4_list(n, 'ntpserver'),
					domain: nonempty(txt(n, 'domain')),
					search: words(replace(txt(n, 'domainsearchlist') ?? '', /;/g, ' ')),
				},
				source: 'dhcpd',
			});
		}

		for (let m in kids(n, 'staticmap')) {
			let mac = lc(txt(m, 'mac') ?? '');
			let ip = txt(m, 'ipaddr');

			if (!match(mac, /^([0-9a-f]{2}:){5}[0-9a-f]{2}$/))
				continue;

			push(model.static_leases, {
				interface: n.name,
				mac,
				ip: is_ipv4(ip) ? ip : null,
				hostname: nonempty(txt(m, 'hostname')),
				descr: txt(m, 'descr') ?? '',
			});
		}
	}
}

function read_dhcp_dnsmasq(root, model) {
	let d = at(root, 'dnsmasq');

	if (!d)
		return;

	for (let r in kids(d, 'dhcp_ranges')) {
		let start = txt(r, 'start_addr');
		let end = txt(r, 'end_addr');

		if (!is_ipv4(start) || !is_ipv4(end))
			continue;

		push(model.dhcp, {
			interface: txt(r, 'interface'),
			enabled: flag(d, 'enable'),
			start,
			end,
			lease_time: lease_seconds(txt(r, 'lease_time')),
			source: 'dnsmasq',
		});
	}

	for (let h in kids(d, 'hosts')) {
		let mac = lc(txt(h, 'hwaddr') ?? '');
		let ip = txt(h, 'ip');
		let host = nonempty(txt(h, 'host'));

		if (match(mac, /^([0-9a-f]{2}:){5}[0-9a-f]{2}$/))
			push(model.static_leases, {
				interface: null,
				mac,
				ip: is_ipv4(ip) ? ip : null,
				hostname: host,
				descr: txt(h, 'descr') ?? '',
			});
		else if (host && (is_ipv4(ip) || is_ipv6(ip)))
			push(model.dns_hosts, { host, domain: nonempty(txt(h, 'domain')), ip });
	}

	for (let o in kids(d, 'domainoverrides')) {
		let domain = txt(o, 'domain');
		let ip = txt(o, 'ip');

		if (domain && (is_ipv4(ip) || is_ipv6(ip)))
			push(model.dns_domains, { domain, server: ip });
	}
}

// Kea (OPNsense) -----------------------------------------------------------

function kea_ranges(text) {
	let ranges = [];

	for (let line in split(text ?? '', /[\n,]/)) {
		line = trim(line);

		let m = match(line, /^([0-9.]+)[ ]*-[ ]*([0-9.]+)$/);

		if (m && is_ipv4(m[1]) && is_ipv4(m[2]))
			push(ranges, [ m[1], m[2] ]);
		else if (is_cidr4(line))
			push(ranges, [ line ]);
		else if (line != '')
			push(ranges, null);
	}

	return ranges;
}

function read_kea(root, model) {
	let g = at(root, 'OPNsense/Kea/dhcp4/general');
	let subnets = all(root, 'OPNsense/Kea/dhcp4/subnets/subnet4');

	model.kea = null;

	if (!flag(g, 'enabled') || !length(subnets))
		return;

	let by_uuid = {};

	model.kea = {
		interfaces: filter(split(txt(g, 'interfaces') ?? '', ','), (k) => k != ''),
		lifetime: lease_seconds(txt(g, 'valid_lifetime')),
		subnets: [],
	};

	for (let n in subnets) {
		let cidr = txt(n, 'subnet');
		let o = at(n, 'option_data');
		let entry = {
			cidr: is_cidr4(cidr) ? cidr : null,
			descr: txt(n, 'description') ?? '',
			pools: kea_ranges(txt(n, 'pools')),
			autocollect: flag(n, 'option_data_autocollect'),
			options: {
				dns: filter(words(replace(txt(o, 'domain_name_servers') ?? '', /,/g, ' ')), (v) => is_ipv4(v)),
				routers: filter(words(replace(txt(o, 'routers') ?? '', /,/g, ' ')), (v) => is_ipv4(v)),
				ntp: filter(words(replace(txt(o, 'ntp_servers') ?? '', /,/g, ' ')), (v) => is_ipv4(v)),
				domain: nonempty(txt(o, 'domain_name')),
				search: words(replace(txt(o, 'domain_search') ?? '', /,/g, ' ')),
			},
			reservations: [],
		};

		push(model.kea.subnets, entry);
		by_uuid[n.attrs?.uuid ?? ''] = entry;
	}

	for (let r in all(root, 'OPNsense/Kea/dhcp4/reservations/reservation')) {
		let s = by_uuid[txt(r, 'subnet') ?? ''];
		let mac = lc(txt(r, 'hw_address') ?? '');

		if (!s || !match(mac, /^([0-9a-f]{2}:){5}[0-9a-f]{2}$/))
			continue;

		push(s.reservations, {
			mac,
			ip: is_ipv4(txt(r, 'ip_address')) ? txt(r, 'ip_address') : null,
			hostname: nonempty(txt(r, 'hostname')),
			descr: txt(r, 'description') ?? '',
		});
	}

	add_skip(model, 'kea', length(all(root, 'OPNsense/Kea/dhcp6/subnets/subnet6')),
		'Kea DHCPv6 subnets are not converted; odhcpd serves DHCPv6 and router advertisements.');
}

// DHCP and DNS backends of the source: dhcp_source is kea, dnsmasq, isc, or
// none; dns_source is unbound, dnsmasq, or none.
function read_backends(root, model) {
	let dm = at(root, 'dnsmasq');

	if (model.product == 'pfsense' && length(model.dhcp))
		model.dhcp_source = txt(root, 'dhcpbackend') == 'kea' ? 'kea' : 'isc';
	else if (model.kea)
		model.dhcp_source = 'kea';
	else if (length(filter(model.dhcp, (d) => d.source == 'dnsmasq' && d.enabled)))
		model.dhcp_source = 'dnsmasq';
	else if (length(model.dhcp))
		model.dhcp_source = 'isc';
	else
		model.dhcp_source = 'none';

	let ub = at(root, 'OPNsense/unboundplus/general');
	let dm_port = txt(dm, 'port') ?? '';

	if (model.product == 'pfsense' && at(root, 'unbound') && flag(at(root, 'unbound'), 'enable')) {
		let u = at(root, 'unbound');

		model.dns_source = 'unbound';
		model.unbound = {
			dnssec: flag(u, 'dnssec'),
			forwarding: flag(u, 'forwarding'),
			forward_tls: flag(u, 'forward_tls_upstream'),
			regdhcp: flag(u, 'regdhcp'),
			regdhcpstatic: flag(u, 'regdhcpstatic'),
			custom: nonempty(b64_or_plain(txt(u, 'custom_options'))),
		};
	}
	else if (model.product == 'opnsense' && flag(ub, 'enabled') && (txt(ub, 'port') ?? '53') == '53') {
		model.dns_source = 'unbound';
		model.unbound = {
			dnssec: flag(ub, 'dnssec'),
			forwarding: flag(at(root, 'OPNsense/unboundplus/forwarding'), 'enabled'),
			forward_tls: false,
			regdhcp: flag(ub, 'regdhcp'),
			regdhcpstatic: flag(ub, 'regdhcpstatic'),
		};
	}
	else if (dm && flag(dm, 'enable') && (dm_port == '' || dm_port == '53')) {
		model.dns_source = 'dnsmasq';
		model.unbound = null;
		model.dnsmasq_regdhcp = flag(dm, 'regdhcp') || flag(dm, 'regdhcpstatic');
	}
	else {
		model.dns_source = 'none';
		model.unbound = null;
	}
}

// Virtual IPs ------------------------------------------------------------

function read_vips(root, model) {
	for (let v in all(root, 'virtualip/vip')) {
		let addr = txt(v, 'subnet') ?? '';
		let bits = txt(v, 'subnet_bits');
		let m = match(addr, /^([^\/]+)\/([0-9]+)$/);

		if (m) {
			addr = m[1];
			bits ??= m[2];
		}

		let family = is_ipv4(addr) ? 4 : (is_ipv6(addr) ? 6 : null);
		let mode = txt(v, 'mode');

		push(model.vips, {
			mode: (mode in [ 'ipalias', 'carp', 'proxyarp', 'other' ]) ? mode : 'unknown',
			interface: txt(v, 'interface'),
			address: family ? addr : null,
			family,
			prefix: (family && valid_prefix(bits, family == 4 ? 32 : 128)) ? int(bits) : null,
			descr: txt(v, 'descr') ?? '',
			uniqid: txt(v, 'uniqid'),
			vhid: txt(v, 'vhid'),
		});
	}
}

// DNS overrides ----------------------------------------------------------

function read_dns(root, model) {
	for (let base in [ 'unbound', 'dnsmasq' ]) {
		// OPNsense dnsmasq hosts and overrides are read by read_dhcp_dnsmasq().
		if (base == 'dnsmasq' && model.product == 'opnsense')
			continue;

		for (let h in all(root, `${base}/hosts`)) {
			let host = txt(h, 'host');

			for (let ip in words(txt(h, 'ip')))
				if (host && (is_ipv4(ip) || is_ipv6(ip)))
					push(model.dns_hosts, { host, domain: nonempty(txt(h, 'domain')), ip });
		}

		for (let o in all(root, `${base}/domainoverrides`)) {
			let domain = txt(o, 'domain');

			for (let ip in words(txt(o, 'ip')))
				if (domain && (is_ipv4(ip) || is_ipv6(ip)))
					push(model.dns_domains, { domain, server: ip });
		}
	}

	for (let h in all(root, 'OPNsense/unboundplus/hosts/host')) {
		let host = txt(h, 'hostname');
		let ip = txt(h, 'server');
		let rr = txt(h, 'rr') ?? 'A';

		if (!flag(h, 'enabled') || !(rr == 'A' || rr == 'AAAA'))
			continue;

		if (host && (is_ipv4(ip) || is_ipv6(ip)))
			push(model.dns_hosts, { host, domain: nonempty(txt(h, 'domain')), ip });
	}

	for (let d in all(root, 'OPNsense/unboundplus/dots/dot')) {
		let domain = txt(d, 'domain');
		let server = txt(d, 'server');

		if (!flag(d, 'enabled') || !domain || !(is_ipv4(server) || is_ipv6(server)))
			continue;

		push(model.dns_domains, { domain, server, tls: txt(d, 'type') == 'dot', port: nonempty(txt(d, 'port')),
			tls_name: nonempty(txt(d, 'verify')) });
	}
}

// Sections reported but not converted ------------------------------------

function read_skipped(root, model) {
}

// Entry point ------------------------------------------------------------

export function build(root) {
	let product = detect(root);

	if (!product)
		die(`MODEL: unsupported configuration root <${root?.name}>; expected <pfsense> or <opnsense>`);

	let model = {
		product,
		config_version: nonempty(txt(root, 'version')),
		system: {},
		interfaces: [],
		unsupported_interfaces: [],
		devices: {},
		gateways: [],
		gateway_groups: [],
		routes: [],
		dhcp: [],
		static_leases: [],
		kea: null,
		unbound: null,
		vips: [],
		dns_hosts: [],
		dns_domains: [],
		port_forwards: [],
		outbound_nat: {},
		onetoone: [],
		aliases: {},
		filter_rules: [],
		wireguard: { tunnels: [], peers: [] },
		openvpn: [],
		ddns: [],
		upnp: null,
		ssh_keys: [],
		users: [],
		packages: [],
		features: {},
		skipped: [],
		warnings: [],
	};

	read_system(root, model);
	read_interfaces(root, model);
	read_devices(root, model);
	read_gateways(root, model);
	read_routes(root, model);
	read_dhcp_legacy(root, model);
	read_dhcp_dnsmasq(root, model);
	read_kea(root, model);
	read_backends(root, model);
	read_vips(root, model);
	read_dns(root, model);
	fw.read(root, model);
	vpn.read(root, model);
	services.read(root, model);
	ipsec.read(root, model);
	shaper.read(root, model);
	svc.read(root, model);
	blocklists.read(root, model);
	haproxy.read(root, model);
	webgui.read(root, model);
	read_skipped(root, model);

	return model;
};

// Physical ports referenced by enabled interfaces, resolved through VLAN and
// PPPoE devices. Returns { port: [ interface keys ] }.
export function physical_ports(model) {
	let ports = {};

	function resolve(dev, depth) {
		if (depth > 4 || dev == null)
			return null;

		let d = model.devices[dev];

		if (!d)
			return dev;

		if (d.type == 'vlan' || d.type == 'pppoe')
			return resolve(d.parent, depth + 1);

		if (d.type == 'lagg')
			return d.members;

		return null;
	}

	for (let i in model.interfaces) {
		if (!i.enabled || i.kind != 'network')
			continue;

		let p = resolve(i.device, 0);

		for (let port in (type(p) == 'array' ? p : (p ? [ p ] : []))) {
			ports[port] ??= [];
			push(ports[port], i.key);
		}
	}

	return ports;
};
