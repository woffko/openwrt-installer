// pfSense / OPNsense config.xml adapters producing a vendor-neutral model.
//
// Both products descend from m0n0wall and share most legacy sections. The
// adapters read what both products write and fall back to the newer
// OPNsense MVC sections where those replace legacy ones.

'use strict';

import { at, all, kids, kid, txt, raw, flag } from './xml.uc';

// IPv4 helpers ------------------------------------------------------------

export function is_ipv4(s) {
	return type(s) == 'string' && match(s, /^[0-9]{1,3}(\.[0-9]{1,3}){3}$/) &&
		length(filter(iptoarr(s) ?? [], (o) => o <= 255)) == 4;
};

export function is_ipv6(s) {
	return type(s) == 'string' && index(s, ':') >= 0 && iptoarr(s) != null;
};

export function ip2int(s) {
	let a = iptoarr(s);

	return ((a[0] * 256 + a[1]) * 256 + a[2]) * 256 + a[3];
};

export function int2ip(n) {
	return arrtoip([ (n >> 24) & 255, (n >> 16) & 255, (n >> 8) & 255, n & 255 ]);
};

export function prefix_mask(prefix) {
	prefix = int(prefix);

	return prefix <= 0 ? 0 : ((0xffffffff << (32 - prefix)) & 0xffffffff);
};

export function netmask(prefix) {
	return int2ip(prefix_mask(prefix));
};

export function network_of(ip, prefix) {
	return ip2int(ip) & prefix_mask(prefix);
};

export function in_subnet(ip, net_ip, prefix) {
	return is_ipv4(ip) && is_ipv4(net_ip) &&
		network_of(ip, prefix) == network_of(net_ip, prefix);
};

function valid_prefix(p, max) {
	return p != null && match(p, /^[0-9]{1,3}$/) && int(p) >= 0 && int(p) <= max;
}

// Generic helpers ---------------------------------------------------------

function nonempty(s) {
	return (s != null && s != '') ? s : null;
}

function words(s) {
	return filter(split(s ?? '', /[ ,;\t\r\n]+/), (w) => w != '');
}

function b64_or_plain(s) {
	if (s == null || s == '')
		return s;

	let d = match(s, /^[A-Za-z0-9+\/]+={0,2}$/) ? b64dec(s) : null;

	// Only accept a base64 decoding that yields printable text.
	if (d != null && length(d) > 0 && match(d, /^[ -~]+$/))
		return d;

	return s;
}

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

const SKIP_IF_PREFIX = /^(lo[0-9]|enc[0-9]|pflog|pfsync|ovpn[cs][0-9]|wg[0-9]|ipsec[0-9]|gif[0-9]|gre[0-9]|tun[0-9]|tap[0-9])/;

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

		if (name)
			model.devices[name] = { type: 'unsupported', kind: 'lagg', members: words(txt(l, 'members')) };
	}

	for (let b in all(root, 'bridges/bridged')) {
		let name = txt(b, 'bridgeif');

		if (name)
			model.devices[name] = { type: 'unsupported', kind: 'bridge', members: words(txt(b, 'members')) };
	}
}

// Gateways and routes -----------------------------------------------------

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

		push(model.gateways, {
			name,
			interface: txt(g, 'interface'),
			address: (family == 4 ? is_ipv4(addr) : is_ipv6(addr)) ? addr : null,
			family,
			default: (txt(g, 'defaultgw') == '1') || name == default4 || name == default6,
		});
	}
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

function read_dhcp_legacy(root, model) {
	for (let n in at(root, 'dhcpd')?.children ?? []) {
		let from = txt(n, 'range/from');
		let to = txt(n, 'range/to');

		if (is_ipv4(from) && is_ipv4(to))
			push(model.dhcp, {
				interface: n.name,
				enabled: flag(n, 'enable'),
				start: from,
				end: to,
				lease_time: lease_seconds(txt(n, 'defaultleasetime')),
				source: 'dhcpd',
			});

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

		push(model.dns_domains, { domain, server, tls: txt(d, 'type') == 'dot' });
	}
}

// NAT and filter rules ----------------------------------------------------

function endpoint(n) {
	if (!n)
		return { any: true };

	let port = nonempty(txt(n, 'port'));
	let not = flag(n, 'not');
	let network = nonempty(txt(n, 'network'));
	let address = nonempty(txt(n, 'address'));

	if (at(n, 'any') || network == 'any')
		return { any: true, port, not };

	return { network, address, port, not };
}

function read_nat(root, model) {
	for (let r in all(root, 'nat/rule')) {
		let disabled = flag(r, 'disabled');

		push(model.port_forwards, {
			interface: txt(r, 'interface'),
			family: txt(r, 'ipprotocol') == 'inet6' ? 6 : 4,
			protocol: txt(r, 'protocol') ?? 'tcp',
			source: endpoint(at(r, 'source')),
			destination: endpoint(at(r, 'destination')),
			target: txt(r, 'target'),
			target_port: nonempty(txt(r, 'local-port')),
			descr: txt(r, 'descr') ?? '',
			enabled: !disabled && !flag(r, 'nordr'),
		});
	}

	let outbound = at(root, 'nat/outbound');

	model.outbound_nat = {
		mode: txt(outbound, 'mode') ?? 'automatic',
		rules: length(kids(outbound, 'rule')),
	};

	add_skip(model, 'nat/onetoone', length(all(root, 'nat/onetoone')), '1:1 NAT is not converted.');
	add_skip(model, 'OPNsense/Firewall/Filter/snatrules', length(all(root, 'OPNsense/Firewall/Filter/snatrules/rule')), 'Source NAT rules are not converted.');
}

function read_filter(root, model) {
	for (let r in all(root, 'filter/rule')) {
		push(model.filter_rules, {
			interface: txt(r, 'interface'),
			action: txt(r, 'type') ?? 'pass',
			family: txt(r, 'ipprotocol') ?? 'inet',
			protocol: txt(r, 'protocol') ?? 'any',
			source: endpoint(at(r, 'source')),
			destination: endpoint(at(r, 'destination')),
			descr: txt(r, 'descr') ?? '',
			enabled: !flag(r, 'disabled'),
			floating: flag(r, 'floating'),
			associated_nat: nonempty(txt(r, 'associated-rule-id')) != null,
		});
	}

	for (let r in all(root, 'OPNsense/Firewall/Filter/rules/rule')) {
		let src = txt(r, 'source_net') ?? 'any';
		let dst = txt(r, 'destination_net') ?? 'any';

		for (let ifname in words(txt(r, 'interface')))
			push(model.filter_rules, {
				interface: ifname,
				action: txt(r, 'action') ?? 'pass',
				family: txt(r, 'ipprotocol') ?? 'inet',
				protocol: txt(r, 'protocol') ?? 'any',
				source: src == 'any' ? { any: true } : { network: src },
				destination: dst == 'any' ? { any: true, port: nonempty(txt(r, 'destination_port')) }
					: { network: dst, port: nonempty(txt(r, 'destination_port')) },
				descr: txt(r, 'description') ?? '',
				enabled: flag(r, 'enabled'),
				floating: false,
				associated_nat: false,
			});
	}
}

// Sections reported but not converted ------------------------------------

function read_skipped(root, model) {
	add_skip(model, 'aliases', length(all(root, 'aliases/alias')) + length(all(root, 'OPNsense/Firewall/Alias/aliases/alias')),
		'Firewall aliases are not converted.');
	add_skip(model, 'openvpn', length(all(root, 'openvpn/openvpn-server')) + length(all(root, 'openvpn/openvpn-client')) +
		length(all(root, 'OPNsense/OpenVPN/Instances/Instance')), 'OpenVPN is not converted.');
	add_skip(model, 'ipsec', length(all(root, 'ipsec/phase1')) + length(all(root, 'OPNsense/Swanctl/Connections/Connection')),
		'IPsec is not converted.');
	add_skip(model, 'wireguard', length(all(root, 'OPNsense/wireguard/server/servers/server')) +
		length(all(root, 'installedpackages/wireguard/tunnels/item')), 'WireGuard is not converted.');
	add_skip(model, 'users', length(filter(all(root, 'system/user'), (u) => txt(u, 'name') != 'root' && txt(u, 'name') != 'admin')),
		'Additional user accounts are not converted.');
	add_skip(model, 'packages', length(at(root, 'installedpackages')?.children ?? []), 'Installed package settings are not converted.');
	add_skip(model, 'kea', length(all(root, 'OPNsense/Kea/dhcp4/subnets/subnet4')), 'Kea DHCP subnets are not converted yet.');
	add_skip(model, 'virtualip', length(all(root, 'virtualip/vip')) + length(all(root, 'OPNsense/Interfaces/vip')),
		'Virtual IP addresses are not converted.');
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
		routes: [],
		dhcp: [],
		static_leases: [],
		dns_hosts: [],
		dns_domains: [],
		port_forwards: [],
		outbound_nat: {},
		filter_rules: [],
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
	read_dns(root, model);
	read_nat(root, model);
	read_filter(root, model);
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

		return null;
	}

	for (let i in model.interfaces) {
		if (!i.enabled)
			continue;

		let p = resolve(i.device, 0);

		if (p) {
			ports[p] ??= [];
			push(ports[p], i.key);
		}
	}

	return ports;
};
