// Map FreeBSD interface names from pfSense/OPNsense to Linux network devices.
//
// Evidence levels:
//   exact     the old system's own boot log names the port with this MAC
//             address (read from the disk of the installed firewall)
//   manual    explicit user selection or --nic-map override
//   inferred  same hardware: Linux driver -> FreeBSD driver family, unit
//             number from depth-first PCI order (sysfs device path order)
//
// Lab evidence (2026-11-18): depth-first order matched 12 of 12 interfaces
// on pfSense CE 2.7.2 and OPNsense 26.7; plain bus-number order did not.

'use strict';

// Linux driver -> candidate FreeBSD families. Low-confidence entries are
// marked so the UI can warn more strongly.
const FAMILY = {
	e1000: { names: [ 'em' ] },
	e1000e: { names: [ 'em' ] },
	igb: { names: [ 'igb' ] },
	igc: { names: [ 'igc' ] },
	ixgbe: { names: [ 'ix' ] },
	ixgbevf: { names: [ 'ixv' ] },
	i40e: { names: [ 'ixl' ] },
	iavf: { names: [ 'iavf' ] },
	ice: { names: [ 'ice' ] },
	r8169: { names: [ 're', 'rge' ], low: true },
	tg3: { names: [ 'bge' ] },
	bnx2: { names: [ 'bce' ] },
	bnx2x: { names: [ 'bxe' ] },
	bnxt_en: { names: [ 'bnxt' ] },
	vmxnet3: { names: [ 'vmx' ] },
	virtio_net: { names: [ 'vtnet' ] },
	hv_netvsc: { names: [ 'hn' ] },
	ena: { names: [ 'ena' ] },
	atlantic: { names: [ 'aq' ] },
	'amd-xgbe': { names: [ 'axgbe', 'ax' ], low: true },
	'8139too': { names: [ 'rl' ] },
	e100: { names: [ 'fxp' ] },
	mlx5_core: { names: [ 'mce' ] },
	mlx4_en: { names: [ 'mlxen' ] },
	cxgb4: { names: [ 'cxl', 'cc', 'cxgbe' ], low: true },
	sky2: { names: [ 'msk' ] },
	skge: { names: [ 'sk' ] },
	atl1c: { names: [ 'alc' ] },
	atl1e: { names: [ 'age' ] },
	atl1: { names: [ 'ale' ] },
	r8152: { names: [ 'ue' ], low: true },
	ax88179_178a: { names: [ 'ue' ], low: true },
	asix: { names: [ 'ue' ], low: true },
	cdc_ether: { names: [ 'ue' ], low: true },
};

const MAC_RE = /^([0-9a-f]{2}:){5}[0-9a-f]{2}$/;

// Inventory lines: name|mac|perm_mac|driver|sysfs_path|vendor:device|carrier
export function parse_inventory(text) {
	let nics = [];

	for (let line in split(text ?? '', '\n')) {
		line = trim(line);

		if (line == '' || substr(line, 0, 1) == '#')
			continue;

		let f = split(line, '|');

		if (length(f) < 7)
			die(`INVENTORY: malformed line: ${line}`);

		let nic = {
			name: f[0], mac: lc(f[1]), perm_mac: lc(f[2]), driver: f[3],
			path: f[4], ids: f[5], carrier: f[6] == '1',
		};

		if (!match(nic.name, /^[A-Za-z0-9_.-]{1,15}$/) || !match(nic.mac, MAC_RE))
			die(`INVENTORY: invalid device entry: ${line}`);

		if (!match(nic.perm_mac, MAC_RE))
			nic.perm_mac = nic.mac;

		if (!match(nic.path, /^[A-Za-z0-9_.:\/-]*$/))
			die(`INVENTORY: invalid sysfs path for ${nic.name}`);

		push(nics, nic);
	}

	return nics;
};

// Sort key: sysfs device path components; PCI addresses compare numerically.
function path_key(path) {
	let key = [];

	for (let part in split(path, '/')) {
		if (part == '' || match(part, /^virtio[0-9]+$/))
			continue;

		let m = match(part, /^([0-9a-f]{4}):([0-9a-f]{2}):([0-9a-f]{2})\.([0-7])$/);

		if (m)
			push(key, sprintf('%05d%03d%03d%d', hex(m[1]), hex(m[2]), hex(m[3]), int(m[4])));
		else
			push(key, `~${part}`);
	}

	return key;
}

function compare_paths(a, b) {
	let ka = path_key(a.path), kb = path_key(b.path);

	for (let i = 0; i < length(ka) && i < length(kb); i++)
		if (ka[i] != kb[i])
			return ka[i] < kb[i] ? -1 : 1;

	if (length(ka) != length(kb))
		return length(ka) < length(kb) ? -1 : 1;

	return a.name < b.name ? -1 : (a.name > b.name ? 1 : 0);
}

// Predict FreeBSD names for every Linux NIC. Returns { freebsd_name: nic }.
export function predict(nics) {
	let groups = {};
	let names = {};

	for (let nic in nics) {
		let fam = FAMILY[nic.driver];

		if (!fam || nic.path == '')
			continue;

		for (let fname in fam.names) {
			groups[fname] ??= [];
			push(groups[fname], nic);
		}
	}

	for (let fname, members in groups) {
		members = sort([ ...members ], compare_paths);

		for (let unit = 0; unit < length(members); unit++)
			names[`${fname}${unit}`] = {
				nic: members[unit],
				low: !!FAMILY[members[unit].driver].low,
				alternatives: length(FAMILY[members[unit].driver].names) > 1,
			};
	}

	return names;
};

export function family_note(driver) {
	let fam = FAMILY[driver];

	return fam ? join('/', fam.names) : null;
};

// Parse "port|mac" lines taken from the boot log of the old system. The last
// line for a port wins (the log may hold several boots).
export function parse_source_macs(text) {
	let macs = {};

	for (let line in split(text ?? '', '\n')) {
		line = trim(line);

		if (line == '')
			continue;

		let m = match(line, /^([a-z][a-z0-9]{0,14}[0-9])\|([0-9a-fA-F]{2}(:[0-9a-fA-F]{2}){5})$/);

		if (!m)
			die(`Invalid source MAC line: ${line}`);

		macs[m[1]] = lc(m[2]);
	}

	return macs;
};

// ports: { freebsd_port: [ interface keys ] }
// overrides: { freebsd_port: "mac" | "ifname" | "none" }
// source_macs: { freebsd_port: "mac" } from the old system's boot log
export function map_ports(ports, nics, overrides, source_macs) {
	let predicted = predict(nics);
	let result = { ports: {}, unresolved: [], errors: [], disabled: [] };
	let used = {};

	function by_ref(ref) {
		ref = lc(ref);

		for (let nic in nics)
			if (nic.mac == ref || nic.perm_mac == ref || lc(nic.name) == ref)
				return nic;

		return null;
	}

	for (let port in sort(keys(ports))) {
		let ov = overrides?.[port];
		let entry = null;

		if (ov == 'none') {
			push(result.disabled, port);
			continue;
		}

		if (ov != null) {
			let nic = by_ref(ov);

			if (!nic) {
				push(result.errors, `Override for ${port} does not match any network device: ${ov}`);
				push(result.unresolved, port);
				continue;
			}

			entry = { nic, level: 'manual', note: 'selected by the user' };
		}
		else if (source_macs?.[port] && by_ref(source_macs[port])) {
			entry = { nic: by_ref(source_macs[port]), level: 'exact',
				note: 'MAC address from the boot log of the old system' };
		}
		else if (predicted[port]) {
			let p = predicted[port];

			entry = {
				nic: p.nic,
				level: 'inferred',
				note: p.low ? 'low-confidence driver family; confirm the cable'
					: 'same driver family and PCI order',
			};
		}
		else {
			push(result.unresolved, port);
			continue;
		}

		let owner = used[entry.nic.name];

		if (owner) {
			push(result.errors, `${port} and ${owner} both map to ${entry.nic.name}`);
			push(result.unresolved, port);
			continue;
		}

		used[entry.nic.name] = port;
		result.ports[port] = {
			ifname: entry.nic.name,
			mac: entry.nic.perm_mac,
			driver: entry.nic.driver,
			carrier: entry.nic.carrier,
			level: entry.level,
			note: entry.note,
			roles: ports[port],
		};
	}

	return result;
};
