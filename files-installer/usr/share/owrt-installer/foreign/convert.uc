// Installer-side entry point for pfSense/OPNsense configuration import.
//
//   ucode -S convert.uc detect FILE
//       prints "product|config_version|hostname"; exit 3 if unsupported
//   ucode -S convert.uc analyze --config FILE --inventory FILE --out DIR
//       [--map PORT=MAC|IFNAME|none]... [--zoneinfo FILE] [--sha256 HEX]
//       [--source LABEL] [--catalog FILE]
//       writes plan.json, mapping.txt, interfaces.txt, packages.txt,
//       summary.txt, report.txt into DIR (all data files; nothing is
//       executed)
//
// Exit status: 0 success, 2 invalid input, 3 unsupported input.

'use strict';

import { readfile, writefile, stat, mkdir } from 'fs';
import { parse } from './xml.uc';
import { build, physical_ports } from './model.uc';
import { parse_inventory, parse_source_macs, map_ports, family_note } from './nicmap.uc';
import { translate } from './translate.uc';

const MAX_BYTES = 33554432;

function fail(code, msg) {
	warn(`${msg}\n`);
	exit(code);
}

function clean(s) {
	return replace(`${s ?? ''}`, /[\r\n|=\t]/g, ' ');
}

function load_config(path) {
	let st = stat(path);

	if (!st || st.type != 'file')
		fail(2, `Configuration file not found: ${path}`);

	if (st.size > MAX_BYTES)
		fail(2, 'Configuration file exceeds the 32 MiB limit.');

	let text = readfile(path);

	if (text == null)
		fail(2, `Configuration file is unreadable: ${path}`);

	let head = ltrim(substr(text, 0, 512));

	if (substr(head, 0, 26) == '---- BEGIN config.xml ----')
		fail(3, 'This backup is encrypted; the installer decrypts it with its password before conversion.');

	let root;

	try {
		root = parse(text);
	}
	catch (e) {
		fail(2, `Invalid configuration file: ${e.message}`);
	}

	let model;

	try {
		model = build(root);
	}
	catch (e) {
		fail(3, `${e.message}`);
	}

	return model;
}

function load_zoneinfo(path) {
	let text = path ? readfile(path) : null;
	let zones = {};

	for (let m in match(text ?? '', /'([A-Za-z0-9_+\/-]+)': '([^']*)'/g) ?? [])
		zones[m[1]] = m[2];

	return zones;
}

function parse_args(args) {
	let o = { maps: {} };

	for (let i = 0; i < length(args); i++) {
		let a = args[i];

		if (a == '--map') {
			let m = match(args[++i] ?? '', /^([a-z0-9_.]+)=([A-Za-z0-9:_.-]+)$/);

			if (!m)
				fail(2, `Invalid --map value: ${args[i]}`);

			o.maps[m[1]] = m[2];
		}
		else if (a == '--dhcp' || a == '--dns' || a == '--luci-kea' || a == '--unofficial') {
			let v = args[++i] ?? '';
			let ok = { '--dhcp': [ 'kea', 'dnsmasq' ], '--dns': [ 'unbound', 'dnsmasq' ], '--luci-kea': [ 'yes', 'no' ],
				'--unofficial': [ 'yes', 'no' ] }[a];

			if (!(v in ok))
				fail(2, `Invalid ${a} value: ${v}`);

			o[substr(a, 2)] = v;
		}
		else if (a in [ '--config', '--inventory', '--out', '--zoneinfo', '--sha256', '--source', '--catalog',
			'--source-macs' ]) {
			o[substr(a, 2)] = args[++i];
		}
		else {
			fail(2, `Unknown argument: ${a}`);
		}
	}

	return o;
}

function load_catalog(path) {
	path ??= replace(sourcepath(0) ?? '', /[^\/]*$/, '') + 'catalog.json';

	let c = json(readfile(path) ?? 'null');

	if (c?.format != 'owrt-foreign-catalog')
		fail(2, `Package catalog is missing or invalid: ${path}`);

	return c;
}

function cmd_detect(path) {
	let model = load_config(path);

	print(join('|', [ model.product, clean(model.config_version ?? 'unknown'), clean(model.system.hostname ?? 'unknown') ]), '\n');
}

function cmd_analyze(args) {
	let o = parse_args(args);

	if (!o.config || !o.inventory || !o.out)
		fail(2, 'analyze requires --config, --inventory, and --out');

	let model = load_config(o.config);
	let inv_text = readfile(o.inventory);

	if (inv_text == null)
		fail(2, 'Network inventory is unreadable.');

	let nics;

	try {
		nics = parse_inventory(inv_text);
	}
	catch (e) {
		fail(2, e.message);
	}

	let source_macs = null;

	if (o['source-macs'] != null) {
		let text = readfile(o['source-macs']);

		if (text == null)
			fail(2, 'The source MAC list is unreadable.');

		try {
			source_macs = parse_source_macs(text);
		}
		catch (e) {
			fail(2, e.message);
		}
	}

	let ports = physical_ports(model);
	let mapping = map_ports(ports, nics, o.maps, source_macs);
	let catalog = load_catalog(o.catalog);
	let result = translate(model, mapping, {
		zoneinfo: load_zoneinfo(o.zoneinfo), catalog,
		dhcp: o.dhcp, dns: o.dns, luci_kea: o['luci-kea'] == null ? null : (o['luci-kea'] == 'yes'),
		unofficial: o.unofficial != 'no',
	});

	mkdir(o.out);

	let plan = {
		format: 'owrt-foreign-plan',
		version: 1,
		source: {
			product: model.product,
			config_version: model.config_version,
			hostname: model.system.hostname,
			sha256: o.sha256,
			label: o.source,
		},
		ports: {},
		ops: result.ops,
		packages: {
			features: result.packages.features,
			required: result.packages.required,
			external: filter(result.packages.external, (e) => e.use == 'required'),
		},
		rescue: { ipaddr: '192.168.1.1', netmask: '255.255.255.0' },
		backends: result.backends,
	};

	let lines = [];
	// exact when every port is exact; any inferred port makes it inferred,
	// a manual choice makes it manual, and an unmapped port unresolved.
	let worst = 'exact';

	for (let port in sort(keys(ports))) {
		let m = mapping.ports[port];
		let roles = join(',', ports[port]);

		if (m) {
			plan.ports[port] = { mac: m.mac, ifname: m.ifname, level: m.level };
			push(lines, join('|', [ port, roles, m.ifname, m.mac, m.driver, m.level, m.carrier ? '1' : '0', clean(m.note) ]));

			if (m.level == 'inferred' && worst == 'exact')
				worst = 'inferred';
			else if (m.level == 'manual' && worst in [ 'exact', 'inferred' ])
				worst = 'manual';
		}
		else if (port in mapping.disabled) {
			push(lines, join('|', [ port, roles, '', '', '', 'excluded', '0', 'excluded by the user' ]));
		}
		else {
			let fam = match(port, /^([a-z]+)[0-9]+$/);

			push(lines, join('|', [ port, roles, '', '', '', 'unresolved', '0',
				clean(fam ? `no ${fam[1]} device at this position` : 'unknown device name') ]));
			worst = 'unresolved';
		}
	}

	writefile(`${o.out}/mapping.txt`, length(lines) ? join('\n', lines) + '\n' : '');

	writefile(`${o.out}/interfaces.txt`, join('', map(result.interfaces, (i) =>
		join('|', [ i.key, clean(i.descr), i.port ?? '', i.proto, clean(i.address), i.uplink ? '1' : '0' ]) + '\n')));

	let nic_lines = map(nics, (n) => join('|', [ n.name, n.perm_mac, n.driver, family_note(n.driver) ?? '-', n.carrier ? '1' : '0' ]));

	writefile(`${o.out}/nics.txt`, length(nic_lines) ? join('\n', nic_lines) + '\n' : '');

	writefile(`${o.out}/plan.json`, sprintf('%.J\n', plan));

	let pk = result.packages;
	let pkg_lines = [
		...map(pk.required, (p) => `required|${p}`),
		...map(filter(pk.external, (e) => e.use == 'required'), (e) => `external|${e.name}`),
		...map(pk.recommended, (p) => `recommended|${p}`),
		...map(filter(pk.external, (e) => e.use != 'required'), (e) => `external-recommended|${e.name}`),
	];

	writefile(`${o.out}/packages.txt`, length(pkg_lines) ? join('\n', pkg_lines) + '\n' : '');

	let rep = result.report;
	let summary = {
		product: model.product,
		config_version: model.config_version ?? 'unknown',
		hostname: model.system.hostname ?? 'unknown',
		ports_total: length(keys(ports)),
		ports_mapped: length(keys(mapping.ports)),
		ports_excluded: length(mapping.disabled),
		ports_unresolved: length(mapping.unresolved),
		mapping_level: worst,
		converted: length(rep.converted),
		approximated: length(rep.approximated),
		skipped: length(rep.skipped),
		blocks_lost: result.blocks_lost ?? 0,
		errors: length(mapping.errors),
		first_error: mapping.errors[0] ?? '',
		packages_required: length(pk.required),
		packages_recommended: length(pk.recommended),
		dhcp_source: result.backends.dhcp_source,
		dhcp_backend: result.backends.dhcp,
		luci_kea: result.backends.luci_kea ? 'yes' : 'no',
		dns_source: result.backends.dns_source,
		dns_backend: result.backends.dns,
	};

	writefile(`${o.out}/summary.txt`, join('', map(keys(summary), (k) => `${k}=${clean(summary[k])}\n`)));

	let text = [];

	push(text, `Source: ${model.product} configuration (schema ${model.config_version ?? 'unknown'}), host ${model.system.hostname ?? 'unknown'}`);

	if (o.source)
		push(text, `File: ${o.source}`);

	if (o.sha256)
		push(text, `SHA-256: ${o.sha256}`);

	push(text, '', 'Interface mapping (FreeBSD -> OpenWrt):');

	for (let l in lines) {
		let f = split(l, '|');

		push(text, `  ${f[0]} [${f[1]}] -> ${f[2] || '-'} ${f[3]} ${f[5]}${f[7] ? ' (' + f[7] + ')' : ''}`);
	}

	for (let e in mapping.errors)
		push(text, `  ERROR: ${e}`);

	for (let section in [ 'converted', 'approximated', 'skipped' ]) {
		push(text, '', `${uc(substr(section, 0, 1))}${substr(section, 1)} (${length(rep[section])}):`);

		for (let msg in rep[section])
			push(text, `  - ${msg}`);
	}

	const STATUS = {
		converted: 'settings converted', unused: 'not converted (see above)', package: 'OpenWrt package recommended',
		installed: 'OpenWrt packages installed disabled, settings not converted',
		declined: 'not installed: it needs unofficial packages, which were declined',
		builtin: 'built into OpenWrt', none: 'no OpenWrt equivalent', alpha: 'external package (alpha)',
	};

	if (length(pk.report)) {
		push(text, '', `Source packages and features (${length(pk.report)}):`);

		for (let e in pk.report)
			push(text, `  - ${e.name}: ${STATUS[e.status] ?? e.status}${e.feature ? ' [' + e.feature + ']' : ''}${e.note ? '; ' + e.note : ''}`);
	}

	push(text, '', 'OpenWrt packages installed for the import:', length(pk.required) ? `  ${join(' ', pk.required)}` : '  (none)');

	for (let e in filter(pk.external, (e) => e.use == 'required'))
		push(text, `  external: ${e.name} (${e.repo ?? 'unknown repository'} ${e.tag ?? ''})`);

	if (length(filter(pk.external, (e) => e.use == 'required')))
		push(text, '  The external packages have no OpenWrt feed. Upgrade this system only with a newer',
			'  release of the OpenWrt x86 installer (Safe Upgrade, or sysupgrade with its target',
			'  image); an image from openwrt.org removes them.');

	if (length(pk.recommended) || length(filter(pk.external, (e) => e.use != 'required'))) {
		push(text, '', 'Recommended OpenWrt packages (not installed; settings need manual work):');

		if (length(pk.recommended))
			push(text, `  ${join(' ', pk.recommended)}`);

		for (let e in filter(pk.external, (e) => e.use != 'required'))
			push(text, `  external: ${e.name} from https://github.com/${e.repo ?? '?'}${e.tag ? ' ' + e.tag : ''} (${e.status ?? 'unknown'})`);
	}

	writefile(`${o.out}/report.txt`, join('\n', text) + '\n');
}

let cmd = ARGV[0];

if (cmd == 'detect' && length(ARGV) == 2)
	cmd_detect(ARGV[1]);
else if (cmd == 'analyze')
	cmd_analyze(slice(ARGV, 1));
else
	fail(2, 'usage: convert.uc detect FILE | analyze --config FILE --inventory FILE --out DIR [...]');
