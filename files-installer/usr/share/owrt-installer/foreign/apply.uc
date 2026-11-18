// First-boot applier for an imported pfSense/OPNsense configuration.
//
// Installed by the OpenWrt x86 installer as
// /etc/owrt-installer/foreign/apply.uc and run once from
// /etc/uci-defaults/97-owrt-foreign-import:
//
//   ucode -S -- apply.uc PLAN [--confdir DIR] [--savedir DIR]
//                             [--sysfs DIR] [--state DIR]
//
// The plan is a data file produced by the installer. Every interface port is
// identified by MAC address and resolved to the current Linux device name
// here, because names seen by the live installer may differ.
//
// If any mapped port is missing, nothing is changed: the default OpenWrt
// network (LAN 192.168.1.1 on the first port) stays active and the reason is
// recorded in STATE/failed. UCI changes are committed only after every
// operation succeeded.

'use strict';

import { readfile, writefile, lsdir, stat, unlink } from 'fs';
import { cursor } from 'uci';

const PLACEHOLDER = /\$\{port:([A-Za-z0-9_.]+)\}/g;
const IGNORED = /^(lo|br-|docker|veth|tun|tap|wg|ppp|ifb|gre|erspan|ip6tnl|sit|bond)/;

function log(msg) {
	print(`owrt-foreign-import: ${msg}\n`);
}

function usage() {
	warn('usage: apply.uc PLAN [--confdir DIR] [--savedir DIR] [--sysfs DIR] [--state DIR]\n');
	exit(2);
}

let opts = { confdir: null, savedir: null, sysfs: '/sys/class/net', state: null };
let plan_path = null;

for (let i = 0; i < length(ARGV); i++) {
	let a = ARGV[i];

	if (a in [ '--confdir', '--savedir', '--sysfs', '--state' ])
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

function set_values(config, sid, values) {
	for (let k, v in values ?? {}) {
		if (!match(k, /^[A-Za-z0-9_]+$/))
			die(`invalid option name ${k}`);

		if (v == null)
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

		if (!(config in [ 'network', 'dhcp', 'firewall', 'system' ]))
			die(`unsupported config ${config}`);

		if (!touched[config]) {
			c.load(config);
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

if (stat(`${opts.state}/failed`))
	unlink(`${opts.state}/failed`);

mark('applied', join('\n', lines) + '\n');

for (let l in lines)
	log(`port ${l}`);

log(`applied ${length(plan.ops)} operations from ${plan.source?.product ?? 'unknown'} configuration`);
