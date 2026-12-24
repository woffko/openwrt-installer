// First-boot applier for an imported pfSense/OPNsense configuration.
//
// Installed by the OpenWrt x86 installer as
// /etc/owrt-installer/foreign/apply.uc and run once from
// /etc/uci-defaults/97-owrt-foreign-import:
//
//   ucode -S -- apply.uc PLAN [--confdir DIR] [--savedir DIR]
//                             [--sysfs DIR] [--state DIR] [--root DIR]
//
// The plan is a data file produced by the installer. Every interface port is
// identified by MAC address and resolved to the current Linux device name
// here, because names seen by the live installer may differ.
//
// If any mapped port is missing, nothing is changed: the default OpenWrt
// network (LAN 192.168.1.1 on the first port) stays active and the reason is
// recorded in STATE/failed. UCI changes are committed only after every
// operation succeeded. Files (VPN certificates, SSH keys, Kea and Unbound
// configuration), user accounts, and service switches are handled after the
// commit; a failure there is logged in STATE/warnings and does not undo the
// network configuration.
//
// Imported user accounts never get a password: the shadow entry is "*" so
// key-based SSH works and the owner sets a password with passwd.

'use strict';

import { readfile, writefile, lsdir, stat, unlink, mkdir, chmod, chown } from 'fs';
import { cursor } from 'uci';

const PLACEHOLDER = /\$\{port:([A-Za-z0-9_.]+)\}/g;
const IGNORED = /^(lo|br-|docker|veth|tun|tap|wg|ppp|ifb|gre|erspan|ip6tnl|sit|bond)/;
const CONFIGS = [ 'network', 'dhcp', 'firewall', 'system', 'ddns', 'upnpd', 'openvpn', 'dropbear', 'rpcd', 'kea', 'unbound',
	'mwan3', 'ipsec', 'sqm', 'snmpd', 'lldpd', 'etherwake', 'adblock', 'banip', 'haproxy-advanced', 'uhttpd' ];
const FILE_PATHS = [
	/^\/etc\/openvpn\/(server|client)[0-9]+\/(ca\.crt|server\.crt|server\.key|client\.crt|client\.key|tls\.key|auth\.txt)$/,
	/^\/etc\/dropbear\/authorized_keys$/,
	/^\/etc\/kea\/kea-dhcp[46]\.conf$/,
	/^\/etc\/unbound\/unbound_srv\.conf$/,
	/^\/etc\/avahi\/avahi-daemon\.conf$/,
	/^\/etc\/hotplug\.d\/iface\/90-owrt-foreign-(kea|blocklists)$/,
	/^\/etc\/crontabs\/root$/,
	/^\/etc\/haproxy-advanced\/certs\/[A-Za-z0-9_]+\.pem$/,
	/^\/etc\/adblock\/adblock\.(allowlist|blocklist)$/,
	/^\/etc\/banip\/banip\.(allowlist|blocklist)$/,
];
// Services that a plan may enable or disable.
const SERVICES = [ 'dnsmasq', 'odhcpd', 'kea', 'unbound', 'swanctl', 'haproxy' ];
const USER_NAME = /^[a-z_][a-z0-9_-]{0,30}$/;
// Files that may be executable: generated hotplug scripts only.
const EXEC_PATHS = [ /^\/etc\/hotplug\.d\/iface\/90-owrt-foreign-[a-z]+$/ ];

function log(msg) {
	print(`owrt-foreign-import: ${msg}\n`);
}

function usage() {
	warn('usage: apply.uc PLAN [--confdir DIR] [--savedir DIR] [--sysfs DIR] [--state DIR] [--root DIR]\n');
	exit(2);
}

let opts = { confdir: null, savedir: null, sysfs: '/sys/class/net', state: null, root: '/' };
let plan_path = null;

for (let i = 0; i < length(ARGV); i++) {
	let a = ARGV[i];

	if (a in [ '--confdir', '--savedir', '--sysfs', '--state', '--root' ])
		opts[substr(a, 2)] = ARGV[++i] ?? usage();
	else if (plan_path == null)
		plan_path = a;
	else
		usage();
}

if (plan_path == null)
	usage();

opts.state ??= replace(plan_path, /\/[^\/]*$/, '') || '.';

function mark(name, text) {
	writefile(`${opts.state}/${name}`, text);
}

function fail(reason) {
	log(`not applied: ${reason}`);
	log('the default OpenWrt network configuration remains active (LAN 192.168.1.1)');
	mark('failed', `${reason}\n`);
	exit(0);
}

let plan = json(readfile(plan_path) ?? 'null');

if (plan?.format != 'owrt-foreign-plan' || plan?.version != 1 || type(plan?.ops) != 'array')
	fail('unsupported or unreadable plan');

// Resolve ports by MAC address ------------------------------------------

let devices = {};

for (let name in lsdir(opts.sysfs) ?? []) {
	if (match(name, IGNORED) || !match(name, /^[A-Za-z0-9_.-]{1,15}$/))
		continue;

	let mac = lc(trim(readfile(`${opts.sysfs}/${name}/address`) ?? ''));

	if (match(mac, /^([0-9a-f]{2}:){5}[0-9a-f]{2}$/) && mac != '00:00:00:00:00:00')
		devices[mac] ??= name;
}

let resolved = {};
let lines = [];

for (let port, p in plan.ports ?? {}) {
	let dev = devices[lc(p.mac ?? '')];

	if (!dev)
		fail(`port ${port} (${p.mac}) was not found on this system`);

	resolved[port] = dev;
	push(lines, `${port} ${p.mac} ${dev}${dev != p.ifname ? ' (installer saw ' + p.ifname + ')' : ''}`);
}

function subst(v) {
	if (type(v) == 'string') {
		let missing = null;
		let out = replace(v, PLACEHOLDER, (m, port) => {
			if (!resolved[port])
				missing = port;

			return resolved[port] ?? '';
		});

		if (missing)
			fail(`plan references unmapped port ${missing}`);

		return out;
	}

	if (type(v) == 'array')
		return map(v, subst);

	return v;
}

// Apply operations ------------------------------------------------------

let c = cursor(opts.confdir, opts.savedir);
let touched = {};
let deferred = [];
let warnings = [];

function rp(path) {
	return (opts.root == '/' ? '' : opts.root) + path;
}

function mkdirp(path, mode) {
	let cur = '';

	for (let part in split(path, '/')) {
		if (part == '')
			continue;

		cur += '/' + part;

		if (!stat(cur))
			mkdir(cur, mode ?? 0755);
	}
}

// Packages installed by the installer may not have created their default
// configuration (or a plan may target a service that is not installed);
// UCI needs the file to exist.
function load_config(config) {
	let dir = opts.confdir ?? rp('/etc/config');

	if (!stat(`${dir}/${config}`))
		writefile(`${dir}/${config}`, '');

	c.load(config);
}

function set_values(config, sid, values) {
	for (let k, v in values ?? {}) {
		if (!match(k, /^[A-Za-z0-9_]+$/))
			die(`invalid option name ${k}`);

		if (v == null || (type(v) == 'array' && !length(v)))
			c.delete(config, sid, k);
		else
			c.set(config, sid, k, subst(type(v) == 'array' ? map(v, (x) => `${x}`) : `${v}`));
	}
}

function first_of(config, type_name) {
	let sid = null;

	c.foreach(config, type_name, (s) => {
		sid = s['.name'];
		return false;
	});

	return sid;
}

try {
	for (let o in plan.ops) {
		let config = o.config;

		if (config == 'file' || config == 'user' || config == 'service') {
			push(deferred, o);

			if (o.op == 'user' && o.luci && match(o.name ?? '', USER_NAME)) {
				if (!touched.rpcd) {
					load_config('rpcd');
					touched.rpcd = true;
				}

				let sid = c.add('rpcd', 'login');

				c.set('rpcd', sid, 'username', o.name);
				c.set('rpcd', sid, 'password', `\$p\$${o.name}`);
				c.set('rpcd', sid, 'read', [ '*' ]);
				c.set('rpcd', sid, 'write', [ '*' ]);
			}

			continue;
		}

		if (!(config in CONFIGS))
			die(`unsupported config ${config}`);

		if (!touched[config]) {
			load_config(config);
			touched[config] = true;
		}

		if (o.op == 'clear') {
			let doomed = [];

			c.foreach(config, null, (s) => {
				if ((s['.type'] in o.types) && !(s['.name'] in (o.keep ?? [])))
					push(doomed, s['.name']);
			});

			for (let sid in doomed)
				c.delete(config, sid);
		}
		else if (o.op == 'section') {
			if (!match(o.name ?? '', /^[A-Za-z0-9_]+$/))
				die(`invalid section name ${o.name}`);

			c.delete(config, o.name);
			c.set(config, o.name, o.type);
			set_values(config, o.name, o.values);
		}
		else if (o.op == 'add') {
			let sid = c.add(config, o.type);

			set_values(config, sid, o.values);
		}
		else if (o.op == 'first') {
			let sid = first_of(config, o.type) ?? c.add(config, o.type);

			set_values(config, sid, o.values);
		}
		else {
			die(`unsupported operation ${o.op}`);
		}
	}

	for (let config in keys(touched))
		c.commit(config);
}
catch (e) {
	for (let config in keys(touched))
		c.revert(config);

	fail(`could not apply the plan: ${e.message}`);
}

// Files and accounts ----------------------------------------------------

function write_file(f) {
	if (!length(filter(FILE_PATHS, (re) => match(f.path ?? '', re))))
		die(`file ${f.path} is not allowed`);

	if (type(f.content) != 'string')
		die(`file ${f.path} has no content`);

	let path = rp(f.path);
	// Device placeholders in configuration files (Kea "interface").
	let content = f.subst ? subst(f.content) : f.content;

	mkdirp(replace(path, /\/[^\/]*$/, ''), 0700);

	if (f.append) {
		let old = readfile(path) ?? '';
		let have = {};

		for (let l in split(old, '\n'))
			have[l] = true;

		let add = filter(split(content, '\n'), (l) => l != '' && !have[l]);

		content = old + ((old != '' && substr(old, -1) != '\n') ? '\n' : '') +
			(length(add) ? join('\n', add) + '\n' : '');
	}

	if (writefile(path, content) == null)
		die(`could not write ${f.path}`);

	if (f.mode == '0755' && length(filter(EXEC_PATHS, (re) => match(f.path, re))))
		chmod(path, 0755);
	else
		chmod(path, f.mode == '0644' ? 0644 : 0600);
}

function switch_service(o) {
	if (!(o.name in SERVICES) || !(o.action in [ 'enable', 'disable' ]))
		die(`service ${o.name} ${o.action} is not allowed`);

	// Outside a live system (tests, --root) only record the switch.
	if (opts.root == '/') {
		let rc = system([ `/etc/init.d/${o.name}`, o.action ]);

		if (rc != 0)
			die(`/etc/init.d/${o.name} ${o.action} failed`);
	}

	log(`service ${o.name}: ${o.action}d`);
}

function line_add(text, line) {
	return text + ((text != '' && substr(text, -1) != '\n') ? '\n' : '') + line + '\n';
}

function add_user(u) {
	if (!match(u.name ?? '', USER_NAME))
		die(`invalid user name ${u.name}`);

	let passwd = readfile(rp('/etc/passwd')) ?? '';
	let shadow = readfile(rp('/etc/shadow')) ?? '';
	let group = readfile(rp('/etc/group')) ?? '';
	let used = {};

	for (let l in split(passwd, '\n')) {
		let f = split(l, ':');

		if (f[0] == u.name) {
			push(warnings, `user ${u.name} already exists; left unchanged`);
			return;
		}

		if (length(f) > 2)
			used[f[2]] = true;
	}

	let uid = (type(u.uid) == 'int' && u.uid >= 1000 && u.uid < 60000 && !used[`${u.uid}`]) ? u.uid : null;

	for (let n = 1000; uid == null && n < 60000; n++)
		if (!used[`${n}`])
			uid = n;

	let gid = 100;
	let m = match(group, /(^|\n)users:[^:]*:([0-9]+):/);

	if (m)
		gid = int(m[2]);
	else
		group = line_add(group, 'users:x:100:');

	let gecos = replace(u.gecos ?? '', /[:\r\n]/g, '');
	let home = `/home/${u.name}`;

	writefile(rp('/etc/group'), group);
	writefile(rp('/etc/passwd'), line_add(passwd, `${u.name}:x:${uid}:${gid}:${gecos}:${home}:/bin/ash`));
	writefile(rp('/etc/shadow'), line_add(shadow, `${u.name}:*:${int(time() / 86400)}:0:99999:7:::`));
	chmod(rp('/etc/shadow'), 0600);

	mkdirp(rp('/home'), 0755);
	mkdir(rp(home), 0700);
	chown(rp(home), uid, gid);

	let keys = filter(u.keys ?? [], (k) => type(k) == 'string' && !match(k, /[[:cntrl:]]/));

	if (length(keys)) {
		mkdir(rp(`${home}/.ssh`), 0700);
		writefile(rp(`${home}/.ssh/authorized_keys`), join('\n', keys) + '\n');
		chmod(rp(`${home}/.ssh/authorized_keys`), 0600);
		chown(rp(`${home}/.ssh`), uid, gid);
		chown(rp(`${home}/.ssh/authorized_keys`), uid, gid);
	}

	log(`created user ${u.name} (uid ${uid}) without a password; set one with passwd ${u.name}`);
}

// sysupgrade keeps /etc/config and the configuration files of installed
// packages. Name the other files of the import, so that they survive too.
// The source configuration stays out of backups: it holds password hashes.
let keep = map([ 'applied', 'mapping.txt', 'packages-installed.txt', 'packages-pending.txt', 'report.txt' ],
	(f) => `/etc/owrt-installer/foreign/${f}`);

function keep_on_upgrade() {
	let text = readfile(rp('/etc/sysupgrade.conf')) ?? '';
	let known = split(text, '\n');

	for (let path in keep)
		if (!(path in known))
			text = line_add(text, path);

	if (writefile(rp('/etc/sysupgrade.conf'), text) == null)
		push(warnings, 'could not write /etc/sysupgrade.conf; sysupgrade will not keep every imported file');
}

for (let o in deferred) {
	try {
		if (o.op == 'file') {
			write_file(o);

			if (o.mode == '0755')
				push(keep, o.path);
			else if (match(o.path, /^\/etc\/haproxy-advanced\/certs\//) && !('/etc/haproxy-advanced/certs' in keep))
				push(keep, '/etc/haproxy-advanced/certs');
		}
		else if (o.op == 'user') {
			add_user(o);
			push(keep, `/home/${o.name}/.ssh`);
		}
		else if (o.op == 'service')
			switch_service(o);
	}
	catch (e) {
		push(warnings, `${o.op} ${o.path ?? o.name}: ${e.message}`);
	}
}

keep_on_upgrade();

for (let w in warnings)
	log(`warning: ${w}`);

if (length(warnings))
	mark('warnings', join('\n', warnings) + '\n');

if (stat(`${opts.state}/failed`))
	unlink(`${opts.state}/failed`);

mark('applied', join('\n', lines) + '\n');

for (let l in lines)
	log(`port ${l}`);

log(`applied ${length(plan.ops)} operations from ${plan.source?.product ?? 'unknown'} configuration`);
