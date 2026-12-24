// Services translation: Dynamic DNS, UPnP/NAT-PMP, SSH, user accounts and
// keys, and the installed package inventory.
//
// Passwords of user accounts are never imported. Imported accounts get no
// usable password; the owner sets one after the first boot.

'use strict';

import { at, all, kids, txt, raw, flag } from './xml.uc';
import { nonempty, words, b64_or_plain, valid_domain, valid_hostname, has_control, san_name } from './util.uc';

// pfSense dyndns type / OPNsense ddclient service -> ddns-scripts service.
const DDNS = {
	cloudflare: { service: 'cloudflare.com-v4', feature: 'ddns-cloudflare', zone_syntax: true },
	'cloudflare-v6': { service: 'cloudflare.com-v4', feature: 'ddns-cloudflare', zone_syntax: true, ipv6: true },
	dyndns: { service: 'dyndns.org' }, 'dyndns-static': { service: 'dyndns.org' },
	'dyndns-custom': { service: 'dyndns.org' }, dyndns2: { service: 'dyndns.org' },
	noip: { service: 'no-ip.com' }, 'noip-free': { service: 'no-ip.com' }, 'noip-v6': { service: 'no-ip.com', ipv6: true },
	duckdns: { service: 'duckdns.org' },
	'he-net': { service: 'he.net' }, 'he-net-v6': { service: 'he.net', ipv6: true },
	dnsomatic: { service: 'dnsomatic.com' }, 'dns-o-matic': { service: 'dnsomatic.com' },
	namecheap: { service: 'namecheap.com' },
	ovh: { service: 'ovh.com' }, 'ovh-dynhost': { service: 'ovh.com' },
	dynu: { service: 'dynu.com' }, 'dynu-v6': { service: 'dynu.com', ipv6: true },
	desec: { service: 'desec.io' }, 'desec-v4': { service: 'desec.io' }, 'desec-v6': { service: 'desec.io', ipv6: true },
	spdyn: { service: 'spdyn.de' }, 'spdyn-v6': { service: 'spdyn.de', ipv6: true },
	strato: { service: 'strato.com' },
	loopia: { service: 'loopia.se' },
	zoneedit: { service: 'zoneedit.com' },
	easydns: { service: 'easydns.com' }, 'easydns-v6': { service: 'easydns.com', ipv6: true },
	opendns: { service: 'opendns.com' },
	dynv6: { service: 'dynv6.com' }, 'dynv6-v6': { service: 'dynv6.com', ipv6: true },
	inwx: { service: 'inwx.de' },
	'all-inkl': { service: 'all-inkl.com' }, allinkl: { service: 'all-inkl.com' },
};

const SSH_KEY = /^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com) [A-Za-z0-9+\/]+={0,3}( [ -~]*)?$/;

function ssh_keys(b64) {
	let text = b64_or_plain(b64 ?? '');

	return filter(map(split(text ?? '', /\r?\n/), (l) => trim(l)), (l) => match(l, SSH_KEY) && !has_control(l));
}

function read_ddns(root, model) {
	for (let d in all(root, 'dyndnses/dyndns')) {
		let host = nonempty(txt(d, 'host'));
		let domain = nonempty(txt(d, 'domainname'));
		let fqdn = host;

		if (domain)
			fqdn = (host == null || host == '@') ? domain : `${host}.${domain}`;

		push(model.ddns, {
			service: txt(d, 'type'), hostnames: fqdn ? [ fqdn ] : [], zone: domain,
			username: raw(d, 'username') ?? '', password: b64_or_plain(raw(d, 'password') ?? ''),
			interface: txt(d, 'interface'), enabled: flag(d, 'enable'), descr: txt(d, 'descr') ?? '',
		});
	}

	for (let a in all(root, 'OPNsense/DynDNS/accounts/account'))
		push(model.ddns, {
			service: txt(a, 'service'), hostnames: words(txt(a, 'hostnames')), zone: nonempty(txt(a, 'zone')),
			username: raw(a, 'username') ?? '', password: raw(a, 'password') ?? '',
			interface: txt(a, 'interface'), enabled: flag(a, 'enabled'), descr: txt(a, 'description') ?? '',
		});

	if (length(model.ddns))
		model.features.ddns = true;
}

// Package settings pages store checked boxes as "on" (pfSense) or "1"
// (OPNsense) and unchecked ones as empty elements.
function checked(n, path) {
	return lc(trim(txt(n, path) ?? '')) in [ 'on', 'yes', '1', 'true', 'enabled' ];
}

function read_upnp(root, model) {
	let u = at(root, 'installedpackages/miniupnpd/config');

	if (!u)
		return;

	let perms = [];

	// OPNsense: permuser1..8; pfSense 2.7: repeated <row><permuser>.
	for (let i = 1; i <= 8; i++) {
		let p = nonempty(txt(u, `permuser${i}`));

		if (p)
			push(perms, p);
	}

	for (let r in kids(u, 'row')) {
		let p = nonempty(txt(r, 'permuser'));

		if (p)
			push(perms, p);
	}

	model.upnp = {
		enabled: checked(u, 'enable'),
		upnp: checked(u, 'enable_upnp'),
		natpmp: checked(u, 'enable_natpmp'),
		ext_iface: nonempty(txt(u, 'ext_iface')) ?? 'wan',
		internal: words(txt(u, 'iface_array')),
		download: nonempty(txt(u, 'download')),
		upload: nonempty(txt(u, 'upload')),
		deny_default: checked(u, 'permdefault'),
		perms,
	};

	model.features.upnp = true;
}

function read_users(root, model) {
	let admin_gids = {};
	let admin_uids = {};

	for (let g in all(root, 'system/group')) {
		let privs = map(kids(g, 'priv'), (p) => trim(p.text));

		if (txt(g, 'name') == 'admins' || 'page-all' in privs)
			for (let m in kids(g, 'member'))
				for (let uid in words(m.text))
					admin_uids[uid] = true;
	}

	for (let u in all(root, 'system/user')) {
		let name = txt(u, 'name');
		let uid = txt(u, 'uid') ?? '';
		let privs = map(kids(u, 'priv'), (p) => trim(p.text ?? ''));

		push(model.users, {
			name, uid,
			descr: txt(u, 'descr') ?? '',
			disabled: flag(u, 'disabled'),
			system: uid == '0',
			admin: uid == '0' || admin_uids[uid] || txt(u, 'groupname') == 'admins' || 'page-all' in privs,
			shell: 'user-shell-access' in privs,
			keys: ssh_keys(txt(u, 'authorizedkeys')),
		});
	}

	let s = at(root, 'system/ssh');

	// pfSense: <sshdkeyonly> enables key-only login. OPNsense allows
	// passwords only when <passwordauth> is set.
	model.ssh = {
		enabled: flag(s, 'enable') || flag(s, 'enabled'),
		port: match(txt(s, 'port') ?? '', /^[0-9]{1,5}$/) ? txt(s, 'port') : null,
		key_only: model.product == 'opnsense' ? !flag(s, 'passwordauth') : flag(s, 'sshdkeyonly'),
	};
}

function read_packages(root, model) {
	for (let p in all(root, 'installedpackages/package')) {
		let name = nonempty(txt(p, 'name'));

		if (name && !(name in model.packages))
			push(model.packages, name);
	}

	for (let name in words(txt(root, 'system/firmware/plugins')))
		if (!(name in model.packages))
			push(model.packages, name);

	// Core features that are configured but are not packages.
	if (length(all(root, 'ipsec/phase1')) || length(all(root, 'OPNsense/Swanctl/Connections/Connection')))
		model.features.ipsec = true;

	if (flag(root, 'snmpd/enable') || flag(root, 'OPNsense/snmpd/general/enabled'))
		model.features.snmp = true;

	if (length(all(root, 'shaper/queue')) || length(all(root, 'dnshaper/queue')) ||
	    length(all(root, 'OPNsense/TrafficShaper/pipes/pipe')))
		model.features.shaper = true;

	if (length(all(root, 'gateways/gateway_group')))
		model.features['gateway-groups'] = true;

	if (length(filter(all(root, 'virtualip/vip'), (v) => txt(v, 'mode') == 'carp')))
		model.features.carp = true;

	if (length(all(root, 'OPNsense/Kea/dhcp4/subnets/subnet4')) || txt(root, 'dhcpbackend') == 'kea')
		model.features.kea = true;

	if (length(all(root, 'wol/wolentry')))
		model.features.wol = true;

	if (length(all(root, 'captiveportal/*')))
		model.features.captiveportal = true;

	if (length(model.devices ? filter(values(model.devices), (d) => d.type == 'lagg') : []))
		model.features.lagg = true;
}

export function read(root, model) {
	read_ddns(root, model);
	read_upnp(root, model);
	read_users(root, model);
	read_packages(root, model);
};

// Translation ------------------------------------------------------------

function emit_ddns(ctx) {
	let n = 0;

	for (let d in ctx.model.ddns) {
		let label = `Dynamic DNS "${san_name(d.descr) || d.service}" (${d.service})`;
		let svc = DDNS[d.service];

		if (!d.enabled) {
			ctx.skip(`${label}: disabled in the source configuration.`);
			continue;
		}

		if (!svc) {
			ctx.skip(`${label}: the provider is not supported by ddns-scripts conversion.`);
			continue;
		}

		let iface = ctx.zone_of[d.interface] ? d.interface : null;

		if (!iface) {
			ctx.skip(`${label}: interface ${d.interface} was not converted.`);
			continue;
		}

		if (has_control(d.username) || has_control(d.password)) {
			ctx.skip(`${label}: credentials contain control characters.`);
			continue;
		}

		for (let host in d.hostnames) {
			if (!valid_domain(host)) {
				ctx.skip(`${label}: host name "${host}" is invalid.`);
				continue;
			}

			let domain = host;

			if (svc.zone_syntax && d.zone && length(host) > length(d.zone) &&
			    substr(host, -length(d.zone) - 1) == `.${d.zone}`)
				domain = `${substr(host, 0, length(host) - length(d.zone) - 1)}@${d.zone}`;
			else if (svc.zone_syntax && d.zone && host == d.zone)
				domain = `@${d.zone}`;

			let vals = {
				enabled: '1', service_name: svc.service, lookup_host: host, domain,
				username: (svc.zone_syntax && d.username == '') ? 'Bearer' : d.username,
				password: d.password, interface: iface, ip_source: 'network', ip_network: iface,
				use_https: '1', cacert: '/etc/ssl/certs', use_ipv6: svc.ipv6 ? '1' : '0',
			};

			ctx.op('ddns', 'section', `imported_${n++}`, 'service', vals);
			ctx.need('ddns');

			if (svc.feature)
				ctx.need(svc.feature);

			ctx.conv(`${label}: ${host} -> ddns-scripts ${svc.service} on ${iface}.`);
		}
	}

	if (n)
		ctx.approx('Dynamic DNS credentials were transferred; review them in LuCI (Services > Dynamic DNS).');
}

function emit_upnp(ctx) {
	let u = ctx.model.upnp;

	if (!u)
		return;

	if (!u.enabled) {
		ctx.skip('UPnP/NAT-PMP: disabled in the source configuration.');
		return;
	}

	let internal = filter(u.internal, (k) => ctx.zone_of[k] && !ctx.ifs[k]?.wanlike);

	if (!ctx.zone_of[u.ext_iface] || !length(internal)) {
		ctx.skip('UPnP/NAT-PMP: the external or internal interfaces were not converted.');
		return;
	}

	let vals = {
		enabled: '1', enable_upnp: u.upnp ? '1' : '0', enable_natpmp: u.natpmp ? '1' : '0',
		external_iface: u.ext_iface, internal_iface: join(' ', internal),
	};

	if (match(u.download ?? '', /^[0-9]+$/) && match(u.upload ?? '', /^[0-9]+$/)) {
		vals.download = `${int(int(u.download) / 8) || 1}`;
		vals.upload = `${int(int(u.upload) / 8) || 1}`;
	}

	ctx.op('upnpd', 'first', 'upnpd', vals);

	let perms = [];

	for (let p in u.perms) {
		let f = split(trim(p), /[ \t]+/);

		if (length(f) >= 4 && f[0] in [ 'allow', 'deny' ] && match(f[1], /^[0-9]+(-[0-9]+)?$/) &&
		    match(f[2], /^[0-9.]+(\/[0-9]{1,2})?$/) && match(f[3], /^[0-9]+(-[0-9]+)?$/))
			push(perms, { action: f[0], ext_ports: f[1], int_addr: f[2], int_ports: f[3], comment: 'imported' });
		else
			ctx.skip(`UPnP permission "${san_name(p)}" could not be parsed.`);
	}

	if (length(perms) || u.deny_default) {
		ctx.op('upnpd', 'clear', [ 'perm_rule' ]);

		for (let p in perms)
			ctx.op('upnpd', 'add', 'perm_rule', p);

		ctx.op('upnpd', 'add', 'perm_rule', {
			action: u.deny_default ? 'deny' : 'allow', ext_ports: '0-65535', int_addr: '0.0.0.0/0',
			int_ports: '0-65535', comment: 'Default',
		});
	}

	ctx.need('upnp');
	ctx.conv(`UPnP/NAT-PMP -> miniupnpd on ${u.ext_iface} for ${join(', ', internal)}${length(perms) ? ' with ' + length(perms) + ' permission rule(s)' : ''}.`);
}

function emit_users(ctx) {
	let root_keys = [];

	for (let u in ctx.model.users) {
		if (!valid_hostname(u.name) || length(u.name) > 31 || !match(u.name, /^[a-z_][a-z0-9_-]*$/)) {
			ctx.skip(`User "${san_name(u.name)}": the name is not valid on OpenWrt.`);
			continue;
		}

		if (u.system) {
			push(root_keys, ...u.keys);

			if (length(u.keys))
				ctx.conv(`User ${u.name} (administrator): ${length(u.keys)} SSH key(s) -> root.`);

			continue;
		}

		if (u.disabled) {
			ctx.skip(`User ${u.name}: disabled in the source configuration.`);
			continue;
		}

		if (!u.admin && !u.shell) {
			ctx.skip(`User ${u.name}: has no administrative or shell privileges; OpenWrt has no equivalent web-only role.`);
			continue;
		}

		if (u.name in [ 'root', 'daemon', 'ftp', 'network', 'nobody', 'dnsmasq', 'ntp', 'logd', 'ubus', 'admin' ]) {
			ctx.skip(`User ${u.name}: the name is reserved on OpenWrt.`);
			continue;
		}

		push(ctx.ops, {
			config: 'user', op: 'user', name: u.name, uid: match(u.uid, /^[0-9]{4,5}$/) ? int(u.uid) : null,
			gecos: san_name(u.descr), keys: u.keys, luci: !!u.admin,
		});

		ctx.conv(`User ${u.name}${u.admin ? ' (administrator, LuCI access)' : ' (shell access)'}${length(u.keys) ? ' with ' + length(u.keys) + ' SSH key(s)' : ''}; no password is set.`);
		push(ctx.passwordless, u.name);
	}

	if (length(root_keys))
		push(ctx.ops, { config: 'file', op: 'file', path: '/etc/dropbear/authorized_keys',
			content: join('\n', root_keys) + '\n', mode: '0600', append: true });

	let ssh = ctx.model.ssh;
	let dropbear = {};

	if (ssh?.port && ssh.port != '22') {
		dropbear.Port = ssh.port;
		ctx.conv(`SSH port ${ssh.port}.`);
	}

	if (ssh?.key_only) {
		if (length(root_keys)) {
			dropbear.PasswordAuth = 'off';
			dropbear.RootPasswordAuth = 'off';
			ctx.conv('SSH password authentication is disabled (key-only, as in the source).');
		}
		else {
			ctx.approx('SSH was key-only in the source, but no administrator key was imported; password login stays enabled.');
		}
	}

	if (ssh && !ssh.enabled)
		ctx.approx('SSH was disabled in the source; OpenWrt keeps SSH enabled and the imported firewall rules control access.');

	if (length(keys(dropbear)))
		ctx.op('dropbear', 'first', 'dropbear', dropbear);
}

function emit_packages(ctx) {
	let cat = ctx.catalog;

	if (!cat)
		return;

	let product = ctx.model.product;
	let pmap = cat[product] ?? {};
	let seen = {};

	for (let name in ctx.model.packages) {
		let e = pmap[name];

		if (!e) {
			push(ctx.packages_report, { name, status: 'none', note: 'not in the package catalog' });
			continue;
		}

		let status = e.status;

		// A converted package whose settings produced nothing is only installed if needed.
		if (status == 'converted' && e.feature && !ctx.needed[e.feature] &&
		    !length(filter(cat.features?.[e.feature]?.parts ?? [], (f) => ctx.needed[f])))
			status = 'unused';

		if (status == 'package' && e.feature)
			ctx.recommend(e.feature);
		else if (status == 'installed' && e.feature && ctx.declined(e.feature))
			status = 'declined';
		else if (status == 'installed' && e.feature)
			ctx.need(e.feature);

		if (e.feature)
			seen[e.feature] = true;

		push(ctx.packages_report, { name, status, feature: e.feature, note: status == 'declined' ? null : e.note });
	}

	for (let f, on in ctx.model.features) {
		let e = cat.core?.[f];

		if (!on || !e || (e.feature && seen[e.feature]))
			continue;

		let status = e.status;

		if (status == 'converted' && e.feature && !ctx.needed[e.feature] &&
		    !length(filter(cat.features?.[e.feature]?.parts ?? [], (f) => ctx.needed[f])))
			status = 'unused';

		if (status == 'package' && e.feature)
			ctx.recommend(e.feature);
		else if (status == 'installed' && e.feature && ctx.declined(e.feature))
			status = 'declined';
		else if (status == 'installed' && e.feature)
			ctx.need(e.feature);

		push(ctx.packages_report, { name: e.label ?? f, status, feature: e.feature, note: status == 'declined' ? null : e.note, core: true });
	}
}

export function emit(ctx) {
	emit_ddns(ctx);
	emit_upnp(ctx);
	emit_users(ctx);
};

export function emit_late(ctx) {
	emit_packages(ctx);
};
