// Firewall translation: aliases, filter rules, port forwards, outbound NAT,
// and 1:1 NAT from pfSense/OPNsense into fw4 zones, ipsets, rules,
// redirects, and nat sections.
//
// pfSense/OPNsense evaluate rules per ingress interface, first match wins,
// with an implicit block. fw4 evaluates rules per source zone in UCI order
// before the zone policy. Each source rule therefore becomes, in order:
//   - a forward rule (src zone -> dest zone or '*') for traffic through the
//     router, and
//   - an input rule when the destination can be the router itself ("This
//     Firewall", "any", an interface address, or a network that contains a
//     router address).

'use strict';

import { at, all, kids, txt, flag } from './xml.uc';
import {
	is_ipv4, is_ipv6, is_cidr4, is_cidr6, in_subnet, nonempty, words, san_name,
	norm_port, port_ok, network_of, prefix_mask, int2ip
} from './util.uc';

// Reading ----------------------------------------------------------------

// Aliases may start with a digit, but not consist of digits only.
const ALIAS_NAME = /^[A-Za-z0-9_]*[A-Za-z_][A-Za-z0-9_]*$/;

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

// OPNsense MVC rules store "source_net" etc. as one value.
function mvc_endpoint(net, port, not) {
	net = nonempty(net) ?? 'any';

	if (net == 'any')
		return { any: true, port: nonempty(port), not: not == '1' };

	if (is_ipv4(net) || is_ipv6(net) || is_cidr4(net) || is_cidr6(net) || match(net, ALIAS_NAME) && !match(net, /^(wan|lan|opt[0-9]+)(ip)?$/) && net != '(self)')
		return { address: net, port: nonempty(port), not: not == '1' };

	return { network: net, port: nonempty(port), not: not == '1' };
}

function read_aliases(root, model) {
	for (let a in all(root, 'aliases/alias')) {
		let name = txt(a, 'name');

		if (!match(name ?? '', ALIAS_NAME) || length(name) > 32)
			continue;

		model.aliases[name] = {
			name, type: txt(a, 'type') ?? 'host', descr: txt(a, 'descr') ?? '',
			entries: words(txt(a, 'address')), enabled: true,
		};
	}

	for (let a in all(root, 'OPNsense/Firewall/Alias/aliases/alias')) {
		let name = txt(a, 'name');

		if (!match(name ?? '', ALIAS_NAME) || length(name) > 32)
			continue;

		model.aliases[name] = {
			name, type: txt(a, 'type') ?? 'host', descr: txt(a, 'description') ?? '',
			entries: words(txt(a, 'content')), enabled: !(at(a, 'enabled') && !flag(a, 'enabled')),
		};
	}
}

function read_filter(root, model) {
	for (let r in all(root, 'filter/rule')) {
		let floating = flag(r, 'floating');

		push(model.filter_rules, {
			interfaces: words(txt(r, 'interface')),
			action: txt(r, 'type') ?? 'pass',
			family: txt(r, 'ipprotocol') ?? 'inet',
			protocol: txt(r, 'protocol') ?? 'any',
			icmptypes: words(txt(r, 'icmptype')),
			source: endpoint(at(r, 'source')),
			destination: endpoint(at(r, 'destination')),
			descr: txt(r, 'descr') ?? '',
			enabled: !flag(r, 'disabled'),
			floating,
			direction: floating ? (txt(r, 'direction') ?? 'any') : 'in',
			quick: floating ? flag(r, 'quick') : true,
			log: flag(r, 'log'),
			gateway: nonempty(txt(r, 'gateway')),
			sched: nonempty(txt(r, 'sched')),
			associated_nat: nonempty(txt(r, 'associated-rule-id')) != null,
		});
	}

	let mvc = all(root, 'OPNsense/Firewall/Filter/rules/rule');

	mvc = sort([ ...mvc ], (a, b) => int(txt(a, 'sequence') ?? 0) - int(txt(b, 'sequence') ?? 0));

	for (let r in mvc) {
		push(model.filter_rules, {
			interfaces: words(txt(r, 'interface')),
			action: txt(r, 'action') ?? 'pass',
			family: txt(r, 'ipprotocol') ?? 'inet',
			protocol: lc(txt(r, 'protocol') ?? 'any'),
			icmptypes: words(txt(r, 'icmptype')),
			source: mvc_endpoint(txt(r, 'source_net'), txt(r, 'source_port'), txt(r, 'source_not')),
			destination: mvc_endpoint(txt(r, 'destination_net'), txt(r, 'destination_port'), txt(r, 'destination_not')),
			descr: txt(r, 'description') ?? '',
			enabled: flag(r, 'enabled'),
			floating: length(words(txt(r, 'interface'))) != 1,
			direction: txt(r, 'direction') ?? 'in',
			quick: !(at(r, 'quick') && !flag(r, 'quick')),
			log: flag(r, 'log'),
			gateway: nonempty(txt(r, 'gateway')),
			sched: nonempty(txt(r, 'sched')),
			associated_nat: false,
		});
	}
}

function read_nat(root, model) {
	for (let r in all(root, 'nat/rule')) {
		push(model.port_forwards, {
			interface: txt(r, 'interface'),
			family: txt(r, 'ipprotocol') == 'inet6' ? 6 : 4,
			protocol: txt(r, 'protocol') ?? 'tcp',
			source: endpoint(at(r, 'source')),
			destination: endpoint(at(r, 'destination')),
			target: txt(r, 'target'),
			target_port: nonempty(txt(r, 'local-port')),
			descr: txt(r, 'descr') ?? '',
			enabled: !flag(r, 'disabled') && !flag(r, 'nordr'),
			reflection: nonempty(txt(r, 'natreflection')),
		});
	}

	// Both products disable NAT reflection unless enabled globally or per rule.
	model.nat_reflection = {
		forwards: txt(root, 'system/enablenatreflectionpurenat') == 'yes' || flag(root, 'system/enablenatreflectionhelper'),
		onetoone: txt(root, 'system/enablebinatreflection') == 'yes',
	};

	let outbound = at(root, 'nat/outbound');
	let rules = [];

	for (let r in kids(outbound, 'rule'))
		push(rules, {
			interface: txt(r, 'interface'),
			family: txt(r, 'ipprotocol') ?? 'inet',
			protocol: txt(r, 'protocol') ?? 'any',
			source: nonempty(txt(r, 'source/network')) ?? (at(r, 'source/any') ? 'any' : nonempty(txt(r, 'source/address'))),
			source_port: nonempty(txt(r, 'sourceport')),
			destination: endpoint(at(r, 'destination')),
			target: nonempty(txt(r, 'target')),
			target_subnet: nonempty(txt(r, 'target_subnet')),
			nonat: flag(r, 'nonat'),
			static_port: flag(r, 'staticnatport'),
			descr: txt(r, 'descr') ?? '',
			enabled: !flag(r, 'disabled'),
		});

	for (let r in all(root, 'OPNsense/Firewall/Filter/snatrules/rule'))
		push(rules, {
			interface: txt(r, 'interface'),
			family: txt(r, 'ipprotocol') ?? 'inet',
			protocol: lc(txt(r, 'protocol') ?? 'any'),
			source: nonempty(txt(r, 'source_net')) ?? 'any',
			source_port: nonempty(txt(r, 'source_port')),
			destination: mvc_endpoint(txt(r, 'destination_net'), txt(r, 'destination_port'), txt(r, 'destination_not')),
			target: nonempty(txt(r, 'target')),
			target_subnet: null,
			nonat: flag(r, 'nonat'),
			static_port: flag(r, 'staticnatport'),
			descr: txt(r, 'description') ?? '',
			enabled: flag(r, 'enabled'),
		});

	model.outbound_nat = { mode: txt(outbound, 'mode') ?? 'automatic', rules };

	for (let r in all(root, 'nat/onetoone'))
		push(model.onetoone, {
			interface: txt(r, 'interface'),
			external: txt(r, 'external'),
			internal: nonempty(txt(r, 'source/address')) ?? nonempty(txt(r, 'source/network')),
			destination: endpoint(at(r, 'destination')),
			descr: txt(r, 'descr') ?? '',
			enabled: !flag(r, 'disabled'),
			reflection: nonempty(txt(r, 'natreflection')),
		});

	for (let r in all(root, 'OPNsense/Firewall/Filter/onetoone/rule'))
		push(model.onetoone, {
			interface: txt(r, 'interface'),
			external: txt(r, 'external'),
			internal: nonempty(txt(r, 'source_net')),
			destination: mvc_endpoint(txt(r, 'destination_net'), null, txt(r, 'destination_not')),
			descr: txt(r, 'description') ?? '',
			enabled: flag(r, 'enabled'),
			reflection: nonempty(txt(r, 'natreflection')),
		});
}

export function read(root, model) {
	read_aliases(root, model);
	read_filter(root, model);
	read_nat(root, model);

	model.anti_lockout = !at(root, 'system/webgui/noantilockout');
	model.ifgroups = {};

	for (let g in all(root, 'ifgroups/ifgroupentry')) {
		let name = txt(g, 'ifname');

		if (name)
			model.ifgroups[name] = words(txt(g, 'members'));
	}
};

// Translation ------------------------------------------------------------

const PROTOS = {
	any: null, tcp: [ 'tcp' ], udp: [ 'udp' ], 'tcp/udp': [ 'tcp', 'udp' ], icmp: [ 'icmp' ],
	'ipv6-icmp': [ 'ipv6-icmp' ], icmp6: [ 'ipv6-icmp' ], ipv6: null, esp: [ 'esp' ], ah: [ 'ah' ], gre: [ 'gre' ], igmp: [ 'igmp' ], ospf: [ 'ospf' ],
	pim: [ 'pim' ], sctp: [ 'sctp' ], carp: [ 'vrrp' ],
};

const FAMILY = { inet: 'ipv4', inet6: 'ipv6', inet46: null };

const ACTIONS = { pass: 'ACCEPT', block: 'DROP', reject: 'REJECT' };

const ICMP_TYPES = {
	echoreq: 'echo-request', echorep: 'echo-reply', unreach: 'destination-unreachable',
	squench: 'source-quench', redir: 'redirect', routeradv: 'router-advertisement',
	routersol: 'router-solicitation', timex: 'time-exceeded', paramprob: 'parameter-problem',
	timereq: 'timestamp-request', timerep: 'timestamp-reply', maskreq: 'address-mask-request',
	maskrep: 'address-mask-reply', toobig: 'packet-too-big', neighbrsol: 'neighbour-solicitation',
	neighbradv: 'neighbour-advertisement',
};

const PRIVATE4 = [ '10.0.0.0/8', '127.0.0.0/8', '172.16.0.0/12', '192.168.0.0/16' ];
const PRIVATE6 = [ 'fc00::/7' ];

// Expand an alias recursively into address entries or ports.
export function expand_alias(ctx, name, want, seen) {
	seen ??= {};

	let a = ctx.model.aliases[name];

	if (!a || seen[name] || !a.enabled)
		return null;

	seen[name] = true;

	if (want == 'port' && a.type != 'port')
		return null;

	if (want == 'addr' && !(a.type == 'host' || a.type == 'network' || a.type == 'networkgroup'))
		return null;

	let out = [];

	for (let e in a.entries) {
		if (ctx.model.aliases[e]) {
			let sub = expand_alias(ctx, e, want, seen);

			if (sub == null)
				return null;

			push(out, ...sub);
		}
		else if (want == 'port') {
			let p = norm_port(e);

			if (!p)
				return null;

			push(out, p);
		}
		else if (is_ipv4(e) || is_cidr4(e) || is_ipv6(e) || is_cidr6(e)) {
			push(out, e);
		}
		else {
			ctx.unresolved_alias_entries[`${name}:${e}`] = true;
		}
	}

	return out;
};

function ports_of(ctx, p) {
	if (p == null)
		return { ok: true, ports: null };

	let n = norm_port(p);

	if (n)
		return { ok: true, ports: [ n ] };

	let a = expand_alias(ctx, p, 'port');

	return a ? { ok: true, ports: a, alias: p } : { ok: false };
}

function iface_net(ctx, key) {
	let i = ctx.ifs[key];

	if (!i || i.ipv4?.mode != 'static')
		return null;

	return `${int2ip(network_of(i.ipv4.address, i.ipv4.prefix))}/${i.ipv4.prefix}`;
}

function router_addrs(ctx) {
	let out = [];

	for (let k in ctx.order)
		if (ctx.ifs[k].ipv4?.mode == 'static')
			push(out, ctx.ifs[k].ipv4.address);

	return out;
}

// Resolve an endpoint to fw4 terms. Result:
//   { ok, self, any, zone, ips: [], ipset, router: [addresses], approx }
function resolve(ctx, e, is_dest, family) {
	if (e.any)
		return { ok: true, any: true, self: is_dest };

	let net = e.network;
	let addr = e.address;

	if (net == '(self)')
		return { ok: true, self: true, only_self: true };

	if (net && match(net, /^(wan|lan|opt[0-9]+)ip$/)) {
		let key = substr(net, 0, length(net) - 2);
		let i = ctx.ifs[key];

		if (!i)
			return { ok: false, reason: `interface ${key} was not converted` };

		if (i.ipv4?.mode == 'static')
			return { ok: true, self: true, only_self: true, ips: [ i.ipv4.address ] };

		return { ok: true, self: true, only_self: true, approx: `${key} address is dynamic` };
	}

	// pfSense keeps literal networks in <network> for some rule types.
	if (net && (is_ipv4(net) || is_cidr4(net) || is_ipv6(net) || is_cidr6(net)))
		return resolve(ctx, { address: net, port: e.port, not: e.not }, is_dest, family);

	if (net && ctx.ifs[net]) {
		let cidr = iface_net(ctx, net);
		let zone = ctx.zone_of[net] ?? net;

		// IPv6 prefixes are delegated at run time; the zone stands for them.
		if (family == 'inet6' || family == 'inet46')
			return { ok: true, zone, router: [], v6zone: true };

		if (cidr)
			return { ok: true, zone, ips: [ cidr ], router: [ ctx.ifs[net].ipv4.address ] };

		return { ok: true, zone, approx: `${net} network is dynamic` };
	}

	if (net && ctx.zone_of[net])
		return { ok: true, zone: ctx.zone_of[net], router: [] };

	if (net)
		return { ok: false, reason: `network "${net}" is not supported` };

	if (addr && (is_ipv4(addr) || is_cidr4(addr) || is_ipv6(addr) || is_cidr6(addr))) {
		let router = filter(router_addrs(ctx), (r) => r == addr ||
			(is_cidr4(addr) && in_subnet(r, split(addr, '/')[0], split(addr, '/')[1])));

		return { ok: true, ips: [ addr ], router };
	}

	if (addr && ctx.model.aliases[addr]) {
		let list = expand_alias(ctx, addr, 'addr');

		if (list == null)
			return { ok: false, reason: `alias ${addr} is of an unsupported type` };

		let router = filter(router_addrs(ctx), (r) => length(filter(list, (x) => x == r ||
			(is_cidr4(x) && in_subnet(r, split(x, '/')[0], split(x, '/')[1])))) > 0);

		return { ok: true, ips: list, ipset: ctx.ipsets[addr], router };
	}

	return { ok: false, reason: `address "${addr}" is not supported` };
}

function rule_name(r) {
	return san_name(r.descr) || 'imported rule';
}

function all_zones(ctx) {
	return [ ...filter(ctx.order, (k) => !ctx.is_child(k)), ...map(ctx.extra_zones, (z) => z.name),
		...(ctx.ipsec_zone ? [ 'ipsec' ] : []) ];
}

function zone_for_iface(ctx, key) {
	if (ctx.zone_of[key])
		return [ ctx.zone_of[key] ];

	// Interface groups such as "WireGuard" or "openvpn".
	let g = ctx.groups[lc(key)];

	return (g && length(g)) ? g : null;
}

// "Not the LAN network": the zone cannot be negated, its IPv4 subnet can.
function negated_net(ctx, e, res, family) {
	let cidr = (e.not && res.zone && ctx.ifs[e.network] && family != 'inet6') ? iface_net(ctx, e.network) : null;

	return cidr ? { ok: true, ips: [ cidr ] } : res;
}

function emit_rule(ctx, r, index) {
	let label = `Rule "${rule_name(r)}" on ${join(',', r.interfaces)}`;

	let blocks = r.action != 'pass';
	let skip_rule = (reason) => {
		if (blocks && r.enabled)
			ctx.lost_blocks++;

		ctx.skip(`${label}${blocks ? ' (blocks traffic)' : ''}: ${reason}.`);
		return 'skipped';
	};

	if (r.associated_nat)
		return 'associated';

	// pfBlockerNG writes these rules itself; banIP takes their place.
	if (blocks && ctx.ip_blocklists && (match(r.source.address ?? '', /^pfB_/) || match(r.destination.address ?? '', /^pfB_/)))
		return 'blocklist';

	if (r.floating && !r.quick)
		return skip_rule('non-quick floating rules are not converted');

	if (r.floating && r.direction == 'out')
		return skip_rule('outbound floating rules are not converted');

	let target = ACTIONS[r.action];

	if (!target)
		return skip_rule(`action "${r.action}" is not supported`);

	if (!exists(PROTOS, r.protocol))
		return skip_rule(`protocol "${r.protocol}" is not supported`);

	let zones = [];

	for (let i in r.interfaces) {
		let z = zone_for_iface(ctx, i);

		if (!z)
			return skip_rule(`interface ${i} was not converted`);

		for (let x in z)
			if (!(x in zones))
				push(zones, x);
	}

	if (!length(r.interfaces))
		zones = all_zones(ctx);

	let src = resolve(ctx, r.source, false, r.family);
	let dst = resolve(ctx, r.destination, true, r.family);

	for (let res in [ src, dst ])
		if (!res.ok)
			return skip_rule(res.reason);

	src = negated_net(ctx, r.source, src, r.family);
	dst = negated_net(ctx, r.destination, dst, r.family);

	let sp = ports_of(ctx, r.source.port);
	let dp = ports_of(ctx, r.destination.port);

	if (!sp.ok || !dp.ok)
		return skip_rule('port alias could not be expanded');

	let notes = [];

	// Policy routing is converted to mwan3 rules (mwan.uc); the fw4 rule
	// keeps the filtering part.
	if (r.gateway && target == 'ACCEPT' && !dst.only_self) {
		ctx.pbr ??= [];
		push(ctx.pbr, {
			name: rule_name(r), gateway: r.gateway, family: FAMILY[r.family] ?? 'any',
			src_ifaces: zones, protos: PROTOS[r.protocol],
			src_ip: src.ips, dest_ip: dst.zone ? null : dst.ips,
			src_port: sp.ports, dest_port: dp.ports,
			negated: r.source.not || r.destination.not,
		});
	}
	else if (r.gateway) {
		push(notes, `gateway ${r.gateway} is ignored on this rule`);
	}

	if (r.sched)
		push(notes, `schedule ${r.sched} is ignored`);

	if (r.floating)
		push(notes, 'floating rule applied per interface');

	for (let res in [ src, dst ])
		if (res.approx)
			push(notes, res.approx);

	// A source network on another interface than the rule's own needs the
	// address list; on the rule's own interface the zone already matches.
	if (src.v6zone && !(r.source.network in r.interfaces) && r.family != 'inet46')
		push(notes, `IPv6 source network ${r.source.network} is approximated by its zone`);

	// A negated list needs an address set, and a rule can use one set.
	if ((r.source.not && (src.any || src.zone || (length(src.ips ?? []) > 1 && (!src.ipset || dst.ipset)))) ||
	    (r.destination.not && (dst.any || dst.zone || (length(dst.ips ?? []) > 1 && !dst.ipset))))
		return skip_rule('negated lists or networks are not supported');

	let base = {
		name: rule_name(r),
		target,
		family: FAMILY[r.family],
	};

	// "Not these IPv4 addresses" also matches all IPv6 traffic at the source.
	// fw4 rules with IPv4 addresses match IPv4 only.
	if (r.family == 'inet46' && ((r.source.not && src.ips) || (r.destination.not && dst.ips))) {
		base.family = 'ipv4';
		push(notes, 'only the IPv4 part is converted');
	}

	if (!r.enabled)
		base.enabled = '0';

	if (r.log)
		base.log = '1';

	let protos = PROTOS[r.protocol];

	if (protos)
		base.proto = protos;
	else
		base.proto = 'all';

	if ((r.protocol == 'icmp' || r.protocol == 'ipv6-icmp') && length(r.icmptypes) && !('any' in r.icmptypes)) {
		let types = map(r.icmptypes, (t) => ICMP_TYPES[t]);

		if (null in types)
			return skip_rule(`ICMP type ${join(',', r.icmptypes)} is not supported`);

		base.icmp_type = types;
	}

	if (sp.ports)
		base.src_port = join(' ', sp.ports);

	if (dp.ports)
		base.dest_port = join(' ', dp.ports);

	if (src.ips) {
		base.src_ip = map(src.ips, (x) => r.source.not ? `!${x}` : x);

		if (src.ipset && !dst.ipset) {
			delete base.src_ip;
			base.ipset = `${r.source.not ? '!' : ''}${src.ipset} src`;
		}
	}

	let count = 0;

	for (let zone in zones) {
		// Through the router.
		if (!dst.only_self || r.destination.not) {
			let fwd = { ...base, src: zone, dest: dst.zone ?? '*' };

			if (dst.ips && !dst.zone) {
				fwd.dest_ip = map(dst.ips, (x) => r.destination.not ? `!${x}` : x);

				if (dst.ipset) {
					delete fwd.dest_ip;
					fwd.ipset = `${r.destination.not ? '!' : ''}${dst.ipset} dest`;
				}
			}

			ctx.op('firewall', 'add', 'rule', fwd);
			count++;
		}

		// To the router itself. "Not X" includes the addresses of the router
		// outside of X, but "not this firewall" has none.
		if (r.destination.not ? length(dst.ips ?? []) > 0 : (dst.self || length(dst.router ?? []) > 0)) {
			let inp = { ...base, src: zone };

			if (r.destination.not && dst.ipset)
				inp.ipset = `!${dst.ipset} dest`;
			else if (r.destination.not)
				inp.dest_ip = map(dst.ips, (x) => `!${x}`);
			else if (dst.only_self && dst.ips)
				inp.dest_ip = dst.ips;
			else if (!dst.any && dst.router)
				inp.dest_ip = dst.router;

			ctx.op('firewall', 'add', 'rule', inp);
			count++;
		}
	}

	if (length(notes))
		ctx.approx(`${label}: ${join('; ', notes)}.`);
	else
		ctx.conv(`${label} -> ${count} fw4 rule(s)${r.enabled ? '' : ' (disabled)'}.`);

	return 'converted';
}

function emit_ipsets(ctx) {
	for (let name, a in ctx.model.aliases) {
		if (!a.enabled)
			continue;

		if (!(a.type == 'host' || a.type == 'network' || a.type == 'networkgroup')) {
			if (a.type != 'port' && !(ctx.ip_blocklists && match(name, /^pfB_/)))
				ctx.skip(`Alias ${name} (${a.type}): dynamic alias types are not converted.`);

			continue;
		}

		let entries = expand_alias(ctx, name, 'addr');

		if (entries == null || !length(entries)) {
			ctx.skip(`Alias ${name}: no static addresses to convert.`);
			continue;
		}

		let v4 = filter(entries, (e) => is_ipv4(e) || is_cidr4(e));
		let v6 = filter(entries, (e) => is_ipv6(e) || is_cidr6(e));

		if (length(v4) && !length(v6)) {
			// nftables set names must not start with a digit.
			let set = match(name, /^[0-9]/) ? `a_${name}` : name;

			ctx.op('firewall', 'add', 'ipset', { name: set, comment: san_name(a.descr), family: 'ipv4', match: [ 'net' ], entry: v4 });
			ctx.ipsets[name] = set;
			ctx.conv(`Alias ${name} -> fw4 ipset (${length(v4)} entries).`);
		}
		else {
			ctx.approx(`Alias ${name}: mixed or IPv6 entries are expanded inline in rules.`);
		}
	}

	for (let k in keys(ctx.unresolved_alias_entries))
		ctx.skip(`Alias entry ${k}: host names cannot be resolved at installation and are ignored.`);
}

function emit_outbound(ctx) {
	let mode = ctx.model.outbound_nat.mode;
	let rules = ctx.model.outbound_nat.rules ?? [];

	for (let r in rules) {
		let label = `Outbound NAT "${san_name(r.descr) || 'unnamed'}" on ${r.interface}`;

		if (mode == 'automatic' || mode == 'disabled') {
			ctx.skip(`${label}: manual rules are inactive in ${mode} mode.`);
			continue;
		}

		let zone = ctx.zone_of[r.interface];

		if (!zone) {
			ctx.skip(`${label}: interface was not converted.`);
			continue;
		}

		let srcres = r.source == 'any' || r.source == null ? { ok: true } :
			resolve(ctx, (is_ipv4(r.source) || is_cidr4(r.source) || ctx.model.aliases[r.source]) ?
				{ address: r.source } : { network: r.source }, false, 'inet');
		let dstres = resolve(ctx, r.destination, false, 'inet');

		if (!srcres.ok || !dstres.ok) {
			ctx.skip(`${label}: ${srcres.reason ?? dstres.reason}.`);
			continue;
		}

		// The sections are for IPv4; an alias can hold addresses of both families.
		for (let res in [ srcres, dstres ])
			if (res.ips)
				res.ips = filter(res.ips, (x) => is_ipv4(x) || is_cidr4(x));

		if ((srcres.ips && !length(srcres.ips)) || (dstres.ips && !length(dstres.ips))) {
			ctx.skip(`${label}: it has no IPv4 address; outbound NAT for IPv6 is not converted.`);
			continue;
		}

		if (r.destination.not && length(dstres.ips ?? []) != 1) {
			ctx.skip(`${label}: negated lists or dynamic networks are not supported.`);
			continue;
		}

		let vals = { name: san_name(r.descr) || 'outbound nat', src: zone, family: 'ipv4' };

		if (!r.enabled)
			vals.enabled = '0';

		let protos = PROTOS[r.protocol];

		vals.proto = protos ?? 'all';

		if (srcres.ips)
			vals.src_ip = srcres.ips;

		if (dstres.ips)
			vals.dest_ip = map(dstres.ips, (x) => r.destination.not ? `!${x}` : x);

		let sp = ports_of(ctx, r.source_port);
		let dp = ports_of(ctx, r.destination.port);

		if (sp.ports)
			vals.src_port = join(' ', sp.ports);

		if (dp.ports)
			vals.dest_port = join(' ', dp.ports);

		let note = null;

		if (r.nonat) {
			vals.target = 'ACCEPT';
		}
		else if (r.target == null || r.target == '' || match(r.target, /^(wan|lan|opt[0-9]+)ip$/)) {
			vals.target = 'MASQUERADE';
		}
		else if (is_ipv4(r.target)) {
			vals.target = 'SNAT';
			vals.snat_ip = r.target;
			note = `the address ${r.target} must be configured on ${r.interface}`;
		}
		else {
			ctx.skip(`${label}: translation target "${r.target}" is not supported.`);
			continue;
		}

		if (r.static_port)
			note = (note ? note + '; ' : '') + 'static port is the Linux default when no conflict exists';

		// fw4 nat sections take one source and one destination address each.
		for (let s in (vals.src_ip ?? [ null ]))
			for (let d in (vals.dest_ip ?? [ null ]))
				ctx.op('firewall', 'add', 'nat', { ...vals, src_ip: s, dest_ip: d });

		if (note)
			ctx.approx(`${label}: ${note}.`);
		else
			ctx.conv(`${label} -> fw4 nat ${vals.target}.`);
	}
}

function emit_onetoone(ctx) {
	for (let r in ctx.model.onetoone) {
		let label = `1:1 NAT "${san_name(r.descr) || 'unnamed'}" ${r.external} <-> ${r.internal}`;

		if (!r.enabled) {
			ctx.skip(`${label}: disabled in the source configuration.`);
			continue;
		}

		let zone = ctx.zone_of[r.interface];

		if (!zone || !is_ipv4(r.external) || !(is_ipv4(r.internal) || is_cidr4(r.internal))) {
			ctx.skip(`${label}: only single IPv4 addresses on converted interfaces are supported.`);
			continue;
		}

		let internal = split(r.internal, '/')[0];
		let dest = null;

		for (let k in ctx.order)
			if (ctx.ifs[k].ipv4?.mode == 'static' && in_subnet(internal, ctx.ifs[k].ipv4.address, ctx.ifs[k].ipv4.prefix))
				dest = ctx.zone_of[k];

		let reflect = r.reflection ? (r.reflection == 'enable') : ctx.model.nat_reflection?.onetoone;

		ctx.op('firewall', 'add', 'redirect', {
			name: `${san_name(r.descr) || '1to1'} (in)`, src: zone, src_dip: r.external, dest,
			dest_ip: internal, proto: 'all', target: 'DNAT', family: 'ipv4', reflection: reflect ? '1' : '0',
		});
		ctx.op('firewall', 'add', 'nat', {
			name: `${san_name(r.descr) || '1to1'} (out)`, src: zone, src_ip: internal,
			snat_ip: r.external, proto: 'all', target: 'SNAT', family: 'ipv4',
		});
		if (ctx.vip_addrs?.[r.external])
			ctx.conv(`${label}: converted to DNAT and SNAT on the converted virtual IP ${r.external}.`);
		else
			ctx.approx(`${label}: converted to DNAT and SNAT; ${r.external} must be routed to or configured on ${r.interface}.`);
	}
}

function emit_port_forwards(ctx) {
	for (let pf in ctx.model.port_forwards) {
		let label = `Port forward "${pf.descr || 'unnamed'}" ${pf.interface} ${pf.protocol}/${pf.destination.port ?? 'any'} -> ${pf.target}${(pf.target_port ?? pf.destination.port) ? ':' + (pf.target_port ?? pf.destination.port) : ''}`;

		if (!pf.enabled) {
			ctx.skip(`${label}: disabled in the source configuration.`);
			continue;
		}

		let zone = ctx.zone_of[pf.interface];

		if (!zone) {
			ctx.skip(`${label}: interface was not converted.`);
			continue;
		}

		if (pf.family != 4) {
			ctx.skip(`${label}: IPv6 port forwards are not converted.`);
			continue;
		}

		let protos = { tcp: [ 'tcp' ], udp: [ 'udp' ], 'tcp/udp': [ 'tcp', 'udp' ] }[pf.protocol];

		// Every protocol to one address: a redirect without ports.
		let whole = pf.protocol == 'any' && is_ipv4(pf.destination.address ?? '') && !pf.destination.not;

		if (!protos && !whole) {
			ctx.skip(`${label}: protocol ${pf.protocol} is not supported.`);
			continue;
		}

		let dp = whole ? { ok: true, ports: [] } : ports_of(ctx, pf.destination.port);
		let tp = whole ? { ok: true } : ports_of(ctx, pf.target_port);

		if (!whole && (!dp.ok || !tp.ok || !dp.ports || length(dp.ports) != 1 || (tp.ports && length(tp.ports) != 1))) {
			ctx.skip(`${label}: only a single port or port range is supported.`);
			continue;
		}

		let tgt = pf.target;

		if (ctx.model.aliases[tgt]) {
			let list = expand_alias(ctx, tgt, 'addr');

			tgt = (list && length(list) == 1 && is_ipv4(list[0])) ? list[0] : null;
		}

		if (!is_ipv4(tgt)) {
			ctx.skip(`${label}: target must resolve to one IPv4 address.`);
			continue;
		}

		let vals = {
			name: san_name(pf.descr || `forward-${dp.ports[0] ?? 'all'}`),
			src: zone, proto: protos ?? 'all', src_dport: dp.ports[0], dest_ip: tgt,
			dest_port: tp.ports ? tp.ports[0] : dp.ports[0], target: 'DNAT', family: 'ipv4',
		};

		let reflect = (pf.reflection && pf.reflection != 'default') ?
			(pf.reflection == 'enable' || pf.reflection == 'purenat') : ctx.model.nat_reflection?.forwards;

		vals.reflection = reflect ? '1' : '0';

		for (let k in ctx.order)
			if (ctx.ifs[k].ipv4?.mode == 'static' && in_subnet(tgt, ctx.ifs[k].ipv4.address, ctx.ifs[k].ipv4.prefix))
				vals.dest = ctx.zone_of[k];

		let approximate = false;

		if (!pf.source.any) {
			let s = resolve(ctx, pf.source, false, 'inet');

			if (!s.ok || !s.ips) {
				ctx.skip(`${label}: source restriction is not supported.`);
				continue;
			}

			vals.src_ip = s.ips;
		}

		if (pf.destination.not) {
			// Typical for DNS redirection: "every server except the router".
			let own = match(pf.destination.network ?? '', /^(wan|lan|opt[0-9]+)ip$/);
			let addr = own ? ctx.ifs[own[1]]?.ipv4?.address : pf.destination.address;

			if (is_ipv4(addr ?? ''))
				vals.src_dip = `!${addr}`;
			else if (!pf.destination.network || pf.destination.network != '(self)') {
				ctx.skip(`${label}: a negated destination other than one address is not supported.`);
				continue;
			}
			else
				approximate = true;
		}
		else if (pf.destination.address && is_ipv4(pf.destination.address))
			vals.src_dip = pf.destination.address;
		else if (!(pf.destination.any || match(pf.destination.network ?? '', /^(wan|lan|opt[0-9]+)ip$/)))
			approximate = true;

		ctx.op('firewall', 'add', 'redirect', vals);

		if (approximate)
			ctx.approx(`${label}: destination simplified to the interface address.`);
		else
			ctx.conv(`${label}.`);
	}
}

// ctx: { model, ifs, order, zone_of, groups, op, conv, approx, skip,
//        dhcp_on, uplinks, extra_zones, anti_lockout }
export function emit(ctx) {
	ctx.ipsets = {};
	ctx.unresolved_alias_entries ??= {};

	let mode = ctx.model.outbound_nat.mode;
	let masq = (mode == 'automatic' || mode == 'hybrid');

	// Decrypted IPsec traffic is matched by its source subnets; this zone
	// comes first so that it wins over the zone of the receiving interface.
	if (ctx.ipsec_zone)
		ctx.op('firewall', 'add', 'zone', {
			name: 'ipsec', subnet: ctx.ipsec_zone.subnets, input: 'REJECT', output: 'ACCEPT', forward: 'REJECT',
		});

	// The source products drop unmatched traffic; internal zones reject it
	// so that clients fail fast.
	for (let k in ctx.order) {
		let i = ctx.ifs[k];

		if (ctx.is_child(k))
			continue;

		let policy = i.wanlike ? 'DROP' : 'REJECT';
		let z = { name: k, network: [ k ], input: policy, output: 'ACCEPT', forward: policy };

		if (i.v6name)
			push(z.network, i.v6name);

		for (let a in i.aliases ?? [])
			push(z.network, a);

		if (i.wanlike && masq) {
			z.masq = '1';
			z.mtu_fix = '1';
		}

		ctx.op('firewall', 'add', 'zone', z);
	}

	for (let z in ctx.extra_zones ?? [])
		ctx.op('firewall', 'add', 'zone', { name: z.name, network: z.networks, input: 'REJECT', output: 'ACCEPT', forward: 'REJECT' });

	if (masq)
		ctx.conv(`${mode == 'hybrid' ? 'Hybrid' : 'Automatic'} outbound NAT -> masquerading on uplink zones.`);
	else
		ctx.conv(`Outbound NAT mode ${mode}: no automatic masquerading.`);

	ctx.conv('Default deny: unmatched traffic is dropped on uplinks and rejected on internal zones.');

	// Implicit rules of pfSense/OPNsense.
	if (ctx.anti_lockout && (ctx.zone_of.lan || ctx.zone_of.wan)) {
		let z = ctx.zone_of.lan ?? ctx.zone_of.wan;

		ctx.op('firewall', 'add', 'rule', {
			name: 'Anti-lockout', src: z, proto: 'tcp', target: 'ACCEPT',
			dest_port: join(' ', uniq(sort([ int(ctx.model.ssh?.port ?? 22), ...ctx.web_ports ], (a, b) => a - b))),
		});
		ctx.conv(`Anti-lockout rule: SSH and web access to the router from ${z}.`);
	}

	for (let k in ctx.order) {
		let i = ctx.ifs[k];

		if (ctx.is_child(k))
			continue;

		if (i.src?.blockpriv) {
			for (let fam in [ [ 'ipv4', PRIVATE4 ], [ 'ipv6', PRIVATE6 ] ]) {
				ctx.op('firewall', 'add', 'rule', { name: `Block-private-${k}`, src: k, src_ip: fam[1], family: fam[0], proto: 'all', target: 'DROP' });
				ctx.op('firewall', 'add', 'rule', { name: `Block-private-${k}`, src: k, dest: '*', src_ip: fam[1], family: fam[0], proto: 'all', target: 'DROP' });
			}

			ctx.conv(`${k}: private and loopback source networks are blocked.`);
		}

		if (i.src?.blockbogons)
			ctx.skip(`${k}: the bogon network block list is not converted.`);

		if (ctx.dhcp_on[k])
			ctx.op('firewall', 'add', 'rule', {
				name: `Allow-DHCP-${k}`, src: k, proto: 'udp', dest_port: '67-68',
				target: 'ACCEPT', family: 'ipv4',
			});

		if (i.values?.ip6assign)
			ctx.op('firewall', 'add', 'rule', {
				name: `Allow-DHCPv6-server-${k}`, src: k, proto: 'udp', family: 'ipv6',
				target: 'ACCEPT', dest_port: '547',
			});

		if (i.values?.proto == 'dhcp')
			ctx.op('firewall', 'add', 'rule', {
				name: `Allow-DHCP-Renew-${k}`, src: k, proto: 'udp', dest_port: '68',
				target: 'ACCEPT', family: 'ipv4',
			});

		if (i.v6name || (i.values?.proto == 'pppoe' && i.values?.ipv6 == 'auto'))
			ctx.op('firewall', 'add', 'rule', {
				name: `Allow-DHCPv6-${k}`, src: k, proto: 'udp', dest_port: '546',
				target: 'ACCEPT', family: 'ipv6',
			});
	}

	// IPv6 essentials that pfSense/OPNsense allow implicitly (RFC 4890).
	ctx.op('firewall', 'add', 'rule', {
		name: 'Allow-ICMPv6-Input', src: '*', proto: 'ipv6-icmp', family: 'ipv6', target: 'ACCEPT', limit: '1000/sec',
		icmp_type: [ 'destination-unreachable', 'packet-too-big', 'time-exceeded', 'bad-header', 'unknown-header-type',
			'router-solicitation', 'neighbour-solicitation', 'router-advertisement', 'neighbour-advertisement' ],
	});
	ctx.op('firewall', 'add', 'rule', {
		name: 'Allow-ICMPv6-Forward', src: '*', dest: '*', proto: 'ipv6-icmp', family: 'ipv6', target: 'ACCEPT', limit: '1000/sec',
		icmp_type: [ 'destination-unreachable', 'packet-too-big', 'time-exceeded', 'bad-header', 'unknown-header-type' ],
	});
	ctx.op('firewall', 'add', 'rule', {
		name: 'Allow-MLD', src: '*', proto: 'ipv6-icmp', family: 'ipv6', target: 'ACCEPT', src_ip: 'fe80::/10',
		icmp_type: [ '130/0', '131/0', '132/0', '143/0' ],
	});

	emit_ipsets(ctx);

	let counts = { converted: 0, skipped: 0, associated: 0, blocklist: 0 };

	ctx.lost_blocks = 0;

	for (let i = 0; i < length(ctx.model.filter_rules); i++)
		counts[emit_rule(ctx, ctx.model.filter_rules[i], i)]++;

	if (ctx.lost_blocks)
		ctx.skip(`${ctx.lost_blocks} rule(s) that block traffic could not be converted: that traffic may pass now. Check them in the firewall settings before the router is used.`);

	if (counts.blocklist)
		ctx.conv(`${counts.blocklist} rule(s) of pfBlockerNG are replaced by banIP.`);

	if (counts.associated)
		ctx.conv(`${counts.associated} filter rule(s) generated for port forwards are covered by the fw4 redirects.`);

	emit_port_forwards(ctx);
	emit_outbound(ctx);
	emit_onetoone(ctx);
};
