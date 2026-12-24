// DHCP and DNS servers of the converted system (decided 2026-11-20).
//
// DHCP: ISC dhcpd and dnsmasq sources are served by dnsmasq and odhcpd. A
// source that explicitly used Kea (OPNsense Kea DHCPv4, pfSense with the Kea
// backend) keeps Kea unless the user chooses dnsmasq; luci-app-kea is added
// unless the user declines it. DNS: a dnsmasq (DNS Forwarder) source keeps
// dnsmasq; an Unbound source keeps Unbound (recursion, DNSSEC, host overrides
// as local data, domain overrides and DNS over TLS as forward zones) unless
// the user chooses dnsmasq. The four resulting stacks are dnsmasq for both,
// Kea with dnsmasq DNS, dnsmasq DHCP with Unbound, and Kea with Unbound
// (dnsmasq disabled). DHCP host names reach DNS only when the source
// registered them.
//
// Generated Kea JSON follows the constraints found with luci-app-kea: no
// lease or log file names (Kea 3.0 accepts lease files only in /var/lib/kea
// and log files only in /var/log/kea), loggers to syslog, an "interface" on
// every subnet, provenance in "user-context". Device names are placeholders
// that the first-boot applier resolves.

'use strict';

import {
	is_ipv4, is_ipv6, ip2int, int2ip, network_of, prefix_mask, valid_hostname, valid_domain, unique_ident, int_in
} from './util.uc';

const LABEL = { kea: 'Kea', dnsmasq: 'dnsmasq', isc: 'ISC dhcpd', none: 'no DHCP server', unbound: 'Unbound' };

export function choose(ctx) {
	let m = ctx.model;
	let o = ctx.opts;

	ctx.dhcp_backend = 'dnsmasq';

	if (m.dhcp_source == 'kea')
		ctx.dhcp_backend = (o.dhcp == 'dnsmasq') ? 'dnsmasq' : 'kea';
	else if (o.dhcp == 'kea')
		ctx.approx(`Kea was requested, but the source used ${LABEL[m.dhcp_source]}; dnsmasq serves DHCP.`);

	ctx.luci_kea = (ctx.dhcp_backend == 'kea' && o.luci_kea !== false && !ctx.declined('kea-luci'));
	ctx.dns_backend = 'dnsmasq';

	if (m.dns_source == 'unbound')
		ctx.dns_backend = (o.dns == 'dnsmasq') ? 'dnsmasq' : 'unbound';
	else if (o.dns == 'unbound')
		ctx.approx(`Unbound was requested, but the source used ${m.dns_source == 'dnsmasq' ? 'the DNS Forwarder (dnsmasq)' : 'no DNS server'}; dnsmasq serves DNS.`);

	if (m.dhcp_source == 'kea' && ctx.dhcp_backend == 'kea')
		ctx.conv(`DHCP server: Kea as in the source, ${ctx.luci_kea ? 'with' : 'without'} luci-app-kea.`);
	else if (m.dhcp_source == 'kea') {
		ctx.approx('DHCP server: dnsmasq instead of Kea (selected); one pool per interface, no per-subnet options.');
		// The Kea feature is then neither installed nor recommended.
		m.features.kea = false;
	}
	else if (m.dhcp_source != 'none')
		ctx.conv(`DHCP server: dnsmasq and odhcpd (the source used ${LABEL[m.dhcp_source]}).`);

	if (m.dns_source == 'unbound' && ctx.dns_backend == 'unbound')
		ctx.conv(`DNS server: Unbound as in the source${m.unbound?.dnssec ? ', with DNSSEC validation' : ''}.`);
	else if (m.dns_source == 'unbound')
		ctx.approx('DNS server: dnsmasq instead of Unbound (selected); dnsmasq forwards to upstream servers instead of resolving recursively and does not validate DNSSEC.');
	else
		ctx.conv('DNS server: dnsmasq as in the source.');
}

// Names of DHCP clients reach DNS only when the source registered them.
export function registers_static(m) {
	return !!(m.unbound?.regdhcpstatic || m.dnsmasq_regdhcp);
}

function registers_dynamic(m) {
	return !!(m.unbound?.regdhcp || m.dnsmasq_regdhcp);
}

// DHCP scopes ----------------------------------------------------------------

function iface_ip(i) {
	return i.ipv4.address;
}

function iface_for_cidr(ctx, cidr) {
	let p = split(cidr, '/');
	let net = network_of(p[0], int(p[1]));

	for (let k in ctx.order) {
		let i = ctx.ifs[k];

		if (!ctx.is_child(k) && i.ipv4?.mode == 'static' && i.ipv4.prefix == int(p[1]) &&
		    network_of(i.ipv4.address, i.ipv4.prefix) == net)
			return k;
	}

	return null;
}

// Pools as [ first, last ] integer pairs inside the interface subnet.
function check_pool(ctx, label, i, pool) {
	let first, last;

	if (pool == null) {
		ctx.skip(`${label}: a pool is neither a range nor a prefix.`);
		return null;
	}

	if (length(pool) == 1) {
		let p = split(pool[0], '/');
		let prefix = int(p[1]);

		first = network_of(p[0], prefix);
		last = first + (0xffffffff - prefix_mask(prefix));
	}
	else {
		first = ip2int(pool[0]);
		last = ip2int(pool[1]);
	}

	let net = network_of(i.ipv4.address, i.ipv4.prefix);
	let bcast = net + (0xffffffff - prefix_mask(i.ipv4.prefix));

	if (last < first || first < net || last > bcast) {
		ctx.skip(`${label}: pool ${int2ip(first)}-${int2ip(last)} does not fit the interface subnet.`);
		return null;
	}

	return [ first, last ];
}

// One scope per served interface: { key, cidr, pools, options, autocollect,
// reservations, lifetime, enabled, descr, origin }.
function scopes(ctx) {
	let m = ctx.model;
	let out = [];

	if (m.kea) {
		for (let s in m.kea.subnets) {
			let label = `Kea subnet ${s.cidr ?? 'invalid'}${s.descr != '' ? ' "' + s.descr + '"' : ''}`;

			if (!s.cidr) {
				ctx.skip(`${label}: invalid subnet.`);
				continue;
			}

			let key = iface_for_cidr(ctx, s.cidr);

			if (!key) {
				ctx.skip(`${label}: no converted interface has this subnet.`);
				continue;
			}

			push(out, {
				key, cidr: s.cidr, pools: s.pools, options: s.options, autocollect: s.autocollect,
				reservations: s.reservations, lifetime: m.kea.lifetime, enabled: true, descr: s.descr,
				origin: 'Kea subnet', label,
			});
		}

		return out;
	}

	for (let d in m.dhcp) {
		let i = ctx.ifs[d.interface];
		let label = `DHCP ${d.start}-${d.end} on ${d.interface}`;

		if (d.source != 'dhcpd')
			continue;

		if (!i || i.ipv4?.mode != 'static') {
			ctx.skip(`${label}: interface was not converted or has no static address.`);
			continue;
		}

		push(out, {
			key: d.interface,
			cidr: `${int2ip(network_of(i.ipv4.address, i.ipv4.prefix))}/${i.ipv4.prefix}`,
			pools: [ [ d.start, d.end ], ...(d.pools ?? []) ],
			options: d.options ?? {}, autocollect: true,
			reservations: filter(m.static_leases, (l) => l.interface == d.interface),
			lifetime: d.lease_time, enabled: d.enabled, descr: '', origin: 'dhcpd', label,
		});
	}

	return out;
}

// OPNsense Kea source served by dnsmasq: the first pool of each subnet
// becomes the dnsmasq range; the legacy translator reports the rest.
export function kea_to_dnsmasq(ctx) {
	let m = ctx.model;

	if (!m.kea)
		return;

	let dhcp = [];
	let leases = [];

	for (let s in scopes(ctx)) {
		let i = ctx.ifs[s.key];

		for (let p in s.pools) {
			let r = check_pool(ctx, s.label, i, p);

			if (r)
				push(dhcp, { interface: s.key, enabled: true, start: int2ip(r[0]), end: int2ip(r[1]),
					lease_time: s.lifetime, source: 'kea', pools: [] });
		}

		for (let l in s.reservations)
			push(leases, { ...l, interface: s.key });

		if (!s.autocollect)
			ctx.approx(`${s.label}: explicit DHCP options are not converted; dnsmasq announces the router as gateway and DNS server.`);
	}

	m.dhcp = dhcp;
	m.static_leases = leases;
}

function option_list(name, values) {
	let v = filter(values ?? [], (x) => is_ipv4(x));

	return length(v) ? [ { name, data: join(', ', v) } ] : [];
}

// Kea DHCPv4 --------------------------------------------------------------

export function emit_kea(ctx) {
	let m = ctx.model;
	let subnets = [];
	let devices = [];
	let listening = {};
	let id = 0;
	let domain = valid_domain(m.system.domain) ? m.system.domain : null;
	let lifetime = m.kea?.lifetime;
	let shared = false;

	ctx.reservation_names = [];

	for (let s in scopes(ctx)) {
		let i = ctx.ifs[s.key];

		if (!s.enabled) {
			ctx.skip(`${s.label}: disabled in the source configuration.`);
			continue;
		}

		let pools = filter(map(s.pools, (p) => check_pool(ctx, s.label, i, p)), (p) => p != null);

		if (!length(pools)) {
			ctx.skip(`${s.label}: no usable pool.`);
			continue;
		}

		let o = s.options ?? {};
		let routers = length(o.routers) ? o.routers : (s.autocollect ? [ iface_ip(i) ] : []);
		let dns = length(o.dns) ? o.dns : (s.autocollect ? [ iface_ip(i) ] : []);
		let opts = [
			...option_list('routers', routers),
			...option_list('domain-name-servers', dns),
			...option_list('ntp-servers', o.ntp),
		];
		let dn = valid_domain(o.domain) ? o.domain : domain;
		let search = filter(o.search ?? [], (x) => valid_domain(x));

		if (dn)
			push(opts, { name: 'domain-name', data: dn });

		if (length(search))
			push(opts, { name: 'domain-search', data: join(', ', search) });

		let net = network_of(i.ipv4.address, i.ipv4.prefix);
		let bcast = net + (0xffffffff - prefix_mask(i.ipv4.prefix));
		let res = [];
		let seen = { mac: {}, ip: {} };

		for (let r in s.reservations) {
			let ip = r.ip ? ip2int(r.ip) : null;

			if (ip == null || ip <= net || ip >= bcast) {
				ctx.skip(`Reservation ${r.mac}${r.ip ? ' -> ' + r.ip : ''}: no address in ${s.cidr}.`);
				continue;
			}

			// Kea does not start with two reservations for one device in a subnet.
			if (seen.mac[r.mac]) {
				ctx.skip(`Reservation ${r.mac} -> ${r.ip}: this device already has ${seen.mac[r.mac]} in ${s.cidr}.`);
				continue;
			}

			// Two devices with one address, such as the wired and the wireless
			// port of a laptop, need the permission below.
			if (seen.ip[r.ip])
				shared = true;

			seen.mac[r.mac] = r.ip;
			seen.ip[r.ip] = true;

			let e = { 'hw-address': r.mac, 'ip-address': r.ip };

			if (valid_hostname(r.hostname)) {
				e.hostname = r.hostname;
				push(ctx.reservation_names, { host: r.hostname, ip: r.ip });
			}

			push(res, e);
		}

		lifetime ??= s.lifetime;
		id++;

		let dev = i.values.device;
		let subnet = {
			id,
			subnet: s.cidr,
			interface: dev,
			pools: map(pools, (p) => ({ pool: `${int2ip(p[0])} - ${int2ip(p[1])}` })),
			'option-data': opts,
			'user-context': { 'owrt-installer': {
				source: `${m.product == 'pfsense' ? 'pfSense' : 'OPNsense'} ${s.origin} on ${s.key}`,
				description: s.descr,
			} },
		};

		if (length(res))
			subnet.reservations = res;

		push(subnets, subnet);

		// Named alone, a device gets one Kea socket per IPv4 address, and
		// the virtual IPs of the source become extra addresses here: each
		// request would be answered once per address. Kea listens on the
		// router's own address of the interface instead.
		if (!listening[dev]) {
			listening[dev] = true;
			push(devices, `${dev}/${i.ipv4.address}`);
		}

		ctx.dhcp_on[s.key] = true;
		ctx.conv(`${s.label} -> Kea subnet ${id} on ${s.key}: ${length(pools)} pool(s), ${length(res)} reservation(s), ${length(opts)} option(s).`);
	}

	if (!length(subnets)) {
		ctx.approx('No DHCP subnet could be converted for Kea; dnsmasq serves DHCP instead.');
		return false;
	}

	let conf = { Dhcp4: {
		// Kea opens no socket on an interface without a link, and OpenWrt has
		// no hotplug event for a cable that is plugged in later. Kea has to
		// keep trying, or DHCP would stay down until its next restart.
		'interfaces-config': { interfaces: devices, 'dhcp-socket-type': 'raw',
			'service-sockets-max-retries': 2147483647, 'service-sockets-retry-wait-time': 5000 },
		'control-socket': { 'socket-type': 'unix', 'socket-name': 'kea4-ctrl-socket' },
		'lease-database': { type: 'memfile', 'lfc-interval': 3600 },
		'valid-lifetime': lifetime ?? 7200,
		'calculate-tee-times': true,
		'subnet4': subnets,
		// dhcpsrv would log a warning for every interface and retry.
		loggers: [
			{ name: 'kea-dhcp4', 'output-options': [ { output: 'syslog' } ], severity: 'INFO' },
			{ name: 'kea-dhcp4.dhcpsrv', 'output-options': [ { output: 'syslog' } ], severity: 'ERROR' },
		],
		'user-context': { 'owrt-installer': { generated: 'pfSense/OPNsense configuration import' } },
	} };

	if (shared) {
		conf.Dhcp4['ip-reservations-unique'] = false;
		ctx.conv('Kea: several devices may share one reserved address, as in the source.');
	}

	push(ctx.ops, { config: 'file', op: 'file', path: '/etc/kea/kea-dhcp4.conf',
		content: sprintf('%.J\n', conf), mode: '0644', subst: true });
	ctx.op('kea', 'section', 'dhcp4', 'service', { disabled: '0' });
	// Kea refuses to start while the interface of a subnet does not exist;
	// at boot it starts before netifd has created bridges and VLANs. It ends
	// only seconds later, often after the last ifup event, so the script has
	// to watch it instead of checking once.
	push(ctx.ops, { config: 'file', op: 'file', path: '/etc/hotplug.d/iface/90-owrt-foreign-kea', mode: '0755',
		content: join('\n', [
			'#!/bin/sh',
			'# Added by the pfSense/OPNsense configuration import. Kea refuses to start',
			'# while the interface of a subnet does not exist yet, and it ends only after',
			'# several seconds. Watch it after network interfaces come up and start it',
			'# again until it keeps running.',
			'[ "$ACTION" = ifup ] || exit 0',
			'(',
			'	exec 9> /var/lock/owrt-foreign-kea.lock',
			'	flock -n 9 || exit 0',
			'	checks=0',
			'	alive=0',
			'	while [ "$checks" -lt 20 ] && [ "$alive" -lt 5 ]; do',
			'		[ "$(uci -q get kea.dhcp4.disabled)" = 0 ] || exit 0',
			'		/etc/init.d/kea enabled || exit 0',
			'		if pidof kea-dhcp4 > /dev/null; then',
			'			alive=$((alive + 1))',
			'		else',
			'			alive=0',
			'			/etc/init.d/kea restart',
			'		fi',
			'		checks=$((checks + 1))',
			'		sleep 3',
			'	done',
			') < /dev/null > /dev/null 2>&1 &',
			'exit 0',
			'',
		]) });

	// dnsmasq hands out no IPv4 leases; odhcpd keeps router advertisements.
	for (let k in ctx.order) {
		if (ctx.is_child(k))
			continue;

		if (ctx.ifs[k].values.ip6assign)
			ctx.op('dhcp', 'section', k, 'dhcp', { interface: k, dhcpv4: 'disabled', ra: 'server', dhcpv6: 'server' });
		else
			ctx.op('dhcp', 'section', k, 'dhcp', { interface: k, ignore: '1' });
	}

	if (!registers_static(m))
		ctx.reservation_names = [];

	if (registers_dynamic(m))
		ctx.approx('Host names of dynamic Kea leases are not added to local DNS (the source registered them); reserved names are.');

	ctx.need('kea');

	if (ctx.luci_kea) {
		ctx.need('kea-luci');
		ctx.conv(ctx.dns_backend == 'dnsmasq'
			? 'luci-app-kea shows that dnsmasq still serves DNS and odhcpd router advertisements; keep both running.'
			: 'luci-app-kea shows that odhcpd still serves router advertisements; keep it running.');
	}

	return true;
}

// Unbound ------------------------------------------------------------------

function local_data(name, ip) {
	let rr = is_ipv4(ip) ? 'A' : 'AAAA';

	return [ `  local-data: "${name}. 300 IN ${rr} ${ip}"`, `  local-data-ptr: "${ip} ${name}"` ];
}

export function emit_dns_backend(ctx) {
	let m = ctx.model;

	if (ctx.dns_backend != 'unbound')
		return;

	let u = m.unbound ?? {};
	let kea = (ctx.dhcp_backend == 'kea');
	// Dynamic lease names come from dnsmasq through dhcp_link; everything
	// else is local data that Unbound answers itself.
	let link = (!kea && registers_dynamic(m)) ? 'dnsmasq' : 'none';
	let used = {};
	let lines = [];
	let main = {
		listen_port: '53',
		validator: u.dnssec ? '1' : '0',
		domain: valid_domain(m.system.domain) ? m.system.domain : 'lan',
		domain_type: 'static',
		dhcp_link: link,
		add_extra_dns: '0',
		add_local_fqdn: '1',
		localservice: '1',
		rebind_protection: '1',
		recursion: 'default',
		iface_wan: length(ctx.uplinks) ? ctx.uplinks : null,
		iface_trig: filter(ctx.order, (k) => !ctx.is_child(k)),
	};

	ctx.op('unbound', 'first', 'unbound', main);

	// pfBlockerNG adds its own include line; see blocklists.uc.
	if (u.custom && !match(trim(u.custom), /^server:[ \t]*include:[^\n]*pfb_dnsbl[^\n]*$/))
		ctx.skip('The custom options of the DNS resolver (Unbound) are not converted; OpenWrt reads such options from /etc/unbound/unbound_srv.conf and unbound_ext.conf.');

	let servers = filter(m.system.dns, (s) => is_ipv4(s) || is_ipv6(s));

	if (u.forwarding && length(servers)) {
		ctx.op('unbound', 'section', 'fwd_upstream', 'zone', {
			enabled: '1', zone_type: 'forward_zone', zone_name: [ '.' ], server: servers, fallback: '1',
			tls_upstream: u.forward_tls ? '1' : null,
		});
		ctx.conv(`Unbound forwards to ${join(', ', servers)} as in the source${u.forward_tls ? ' over TLS' : ''}.`);

		if (u.forward_tls)
			ctx.approx('DNS over TLS to the upstream servers does not verify their certificate names; add tls_index in the Unbound zone settings.');
	}
	else {
		ctx.conv(`Unbound resolves recursively as in the source${length(servers) ? '; the configured DNS servers ' + join(', ', servers) + ' are not used for resolution' : ''}.`);
	}

	for (let d in m.dns_domains) {
		if (!valid_domain(d.domain) || !(is_ipv4(d.server) || is_ipv6(d.server)))
			continue;

		let sid = unique_ident(`fwd_${replace(d.domain, /[^A-Za-z0-9]/g, '_')}`, 31, used, 'fwd_zone');
		let z = {
			enabled: '1', zone_type: 'forward_zone', zone_name: [ `${d.domain}.` ], server: [ d.server ], fallback: '0',
		};

		if (d.tls) {
			z.tls_upstream = '1';
			z.tls_port = int_in(d.port, 1, 65535) ? `${int(d.port)}` : '853';

			if (valid_domain(d.tls_name))
				z.tls_index = d.tls_name;
		}
		else if (int_in(d.port, 1, 65535) && int(d.port) != 53) {
			z.port = `${int(d.port)}`;
		}

		ctx.op('unbound', 'section', sid, 'zone', z);
		ctx.conv(`DNS domain override ${d.domain} -> Unbound forward zone to ${d.server}${d.tls ? ' over TLS' + (z.tls_index ? ' (' + z.tls_index + ')' : '') : ''}.`);
	}

	for (let h in m.dns_hosts) {
		let name = h.domain ? `${h.host}.${h.domain}` : h.host;

		if (valid_domain(name) && (is_ipv4(h.ip) || is_ipv6(h.ip)))
			push(lines, ...local_data(name, h.ip));
	}

	let names = kea ? (ctx.reservation_names ?? []) :
		(registers_static(m) ? filter(map(m.static_leases, (l) => ({ host: l.hostname, ip: l.ip })),
			(x) => valid_hostname(x.host) && is_ipv4(x.ip)) : []);

	for (let r in names)
		push(lines, ...local_data(valid_domain(m.system.domain) ? `${r.host}.${m.system.domain}` : r.host, r.ip));

	if (length(lines)) {
		push(ctx.ops, { config: 'file', op: 'file', path: '/etc/unbound/unbound_srv.conf', mode: '0644',
			content: '# Added by the pfSense/OPNsense configuration import (inside server:).\n' + join('\n', lines) + '\n' });
		ctx.conv(`Unbound local data: ${length(lines) / 2} host record(s).`);
	}

	if (kea) {
		push(ctx.ops, { config: 'service', op: 'service', name: 'dnsmasq', action: 'disable' });
		ctx.conv('dnsmasq is disabled: Kea serves DHCP, Unbound DNS, and odhcpd router advertisements.');
	}
	else if (link == 'dnsmasq') {
		ctx.conv('dnsmasq serves DHCP and answers Unbound for the names of DHCP clients (port 1053).');
	}
	else {
		ctx.conv('dnsmasq serves DHCP only; Unbound answers DNS.');
	}

	if (registers_dynamic(m) && kea)
		ctx.approx('Host names of dynamic DHCP leases do not reach Unbound (Kea has no lease-to-DNS hook in this release).');

	ctx.need('unbound');
}

// dnsmasq settings that depend on the DNS backend.
export function dnsmasq_dns_role(ctx) {
	if (ctx.dns_backend != 'unbound')
		return { full: true };

	let link = (ctx.dhcp_backend != 'kea' && registers_dynamic(ctx.model));

	return { full: false, port: link ? '1053' : '0' };
}
