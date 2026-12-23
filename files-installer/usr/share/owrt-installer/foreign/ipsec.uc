// IPsec site-to-site tunnels to strongswan-swanctl UCI (/etc/config/ipsec).
//
// Sources: pfSense phase1/phase2 (and OPNsense legacy IPsec, same layout) and
// OPNsense Swanctl connections, locals, remotes, children, and pre-shared
// keys. Each tunnel becomes a "remote" with "tunnel" children and
// "crypto_proposal" sections. Policy-based tunnels need a firewall zone for
// the remote subnets (matched by address; the kernel drops unprotected
// packets that match an inbound IPsec policy), the IKE and ESP rules that
// both products add implicitly, and no masquerading toward the remote
// subnets. Route-based (VTI) tunnels, mobile clients, EAP, and certificate
// authentication are reported.
//
// The swanctl init script writes the pre-shared key unquoted, so it is
// written in strongSwan's hexadecimal form (0x...).

'use strict';

import { at, all, kids, txt, flag, raw } from './xml.uc';
import { is_ipv4, is_ipv6, is_cidr4, is_cidr6, valid_domain, unique_ident, int_in } from './util.uc';

const DH = {
	'1': 'modp768', '2': 'modp1024', '5': 'modp1536', '14': 'modp2048', '15': 'modp3072', '16': 'modp4096',
	'17': 'modp6144', '18': 'modp8192', '19': 'ecp256', '20': 'ecp384', '21': 'ecp521', '22': 'modp1024s160',
	'23': 'modp2048s224', '24': 'modp2048s256', '28': 'ecp256bp', '29': 'ecp384bp', '30': 'ecp512bp',
	'31': 'curve25519', '32': 'curve448',
};

const HASH = {
	md5: 'md5', sha1: 'sha1', sha256: 'sha256', sha384: 'sha384', sha512: 'sha512', aesxcbc: 'aesxcbc',
	hmac_md5: 'md5', hmac_sha1: 'sha1', hmac_sha256: 'sha256', hmac_sha384: 'sha384', hmac_sha512: 'sha512',
	aesxcbc_128: 'aesxcbc',
};

// strongSwan proposal keywords accepted from OPNsense strings.
const TOKEN = /^(aes(128|192|256)(gcm(8|12|16)|ccm(8|12|16))?|chacha20poly1305|3des|cast128|blowfish(128|192|256)|camellia(128|192|256)|md5|sha1|sha256|sha384|sha512|aesxcbc|prfsha1|prfsha256|prfsha384|prfsha512|prfaesxcbc|modp[0-9]+(s[0-9]+)?|ecp[0-9]+(bp)?|curve25519|curve448|esn|noesn)$/;

// pfSense algorithm (name, key length) -> strongSwan keyword.
function pf_cipher(name, keylen) {
	let k = int_in(keylen, 64, 256);
	let m = match(name ?? '', /^aes(64|96|128)gcm$/);

	if (m)
		return (k in [ 128, 192, 256 ]) ? `aes${k}gcm${int(m[1]) / 8}` : null;

	if (name == 'aes')
		return (k in [ 128, 192, 256 ]) ? `aes${k}` : 'aes128';

	if (name == 'chacha20poly1305')
		return 'chacha20poly1305';

	if (name == '3des' || name == 'cast128')
		return name;

	if (name == 'blowfish' || name == 'camellia')
		return (k in [ 128, 192, 256 ]) ? `${name}${k}` : null;

	return null;
}

function aead(enc) {
	return match(enc ?? '', /gcm|ccm|chacha20poly1305/) != null;
}

// pfSense phase 2 identifiers: network, address, or an interface network.
function pf_ts(model, id) {
	let type = txt(id, 'type');
	let addr = txt(id, 'address');
	let bits = txt(id, 'netbits');

	if (type == 'network')
		return (is_ipv4(addr) || is_ipv6(addr)) && int_in(bits, 0, 128) != null ? `${addr}/${int(bits)}` : null;

	if (type == 'address')
		return is_ipv4(addr) ? `${addr}/32` : (is_ipv6(addr) ? `${addr}/128` : null);

	// Interface networks are resolved during translation.
	return type ? `iface:${type}` : null;
}

// A tunnel: { name, descr, version, local_ip, local_iface, remote, local_id,
// remote_id, psk, auth, ike: [ proposal ], rekey, dpd, mobike, encap,
// children: [ { name, local_ts, remote_ts, esp: [ proposal ], rekey,
// start, mode } ], problems: [ text ] }; a proposal is { enc, hash, prf, dh }.

function read_pfsense(root, model) {
	let p2s = all(root, 'ipsec/phase2');

	for (let p1 in all(root, 'ipsec/phase1')) {
		let t = {
			name: txt(p1, 'descr') ?? `ike${txt(p1, 'ikeid')}`,
			descr: txt(p1, 'descr') ?? '',
			enabled: !flag(p1, 'disabled'),
			version: { ikev1: 'ikev1', ikev2: 'ikev2', auto: 'ike' }[txt(p1, 'iketype') ?? 'ikev2'] ?? 'ikev2',
			local_iface: txt(p1, 'interface'),
			remote: txt(p1, 'remote-gateway'),
			auth: { pre_shared_key: 'psk', cert: 'pubkey', rsasig: 'pubkey' }[txt(p1, 'authentication_method')] ?? 'other',
			psk: raw(p1, 'pre-shared-key'),
			local_id: { type: txt(p1, 'myid_type') ?? 'myaddress', value: txt(p1, 'myid_data') },
			remote_id: { type: txt(p1, 'peerid_type') ?? 'peeraddress', value: txt(p1, 'peerid_data') },
			ike: [],
			lifetime: int_in(txt(p1, 'lifetime'), 60, 864000),
			rekey: int_in(txt(p1, 'rekey_time'), 60, 864000),
			dpd: int_in(txt(p1, 'dpd_delay'), 1, 3600),
			mobike: txt(p1, 'mobike') == 'on',
			encap: txt(p1, 'nat_traversal') == 'force',
			start: txt(p1, 'startaction') ?? null,
			mobile: flag(p1, 'mobile'),
			children: [],
			problems: [],
		};

		for (let it in all(p1, 'encryption/item')) {
			let enc = pf_cipher(txt(it, 'encryption-algorithm/name'), txt(it, 'encryption-algorithm/keylen'));
			let hash = HASH[txt(it, 'hash-algorithm')];
			let prf = HASH[txt(it, 'prf-algorithm')];

			push(t.ike, enc ? {
				enc, hash: aead(enc) ? null : hash, prf: prf ? `prf${prf}` : null, dh: DH[txt(it, 'dhgroup')],
			} : null);
		}

		for (let p2 in p2s) {
			if (txt(p2, 'ikeid') != txt(p1, 'ikeid'))
				continue;

			let c = {
				name: txt(p2, 'descr') ?? `child${txt(p2, 'reqid') ?? ''}`,
				enabled: !flag(p2, 'disabled'),
				mode: txt(p2, 'mode') ?? 'tunnel',
				local_ts: [ pf_ts(model, at(p2, 'localid')) ],
				remote_ts: [ pf_ts(model, at(p2, 'remoteid')) ],
				esp: [],
				lifetime: int_in(txt(p2, 'lifetime'), 60, 864000),
				rekey: int_in(txt(p2, 'rekey_time'), 60, 864000),
				nat: at(p2, 'natlocalid/type') != null && txt(p2, 'natlocalid/type') != '',
			};
			let dh = DH[txt(p2, 'pfsgroup')];
			let hashes = map(kids(p2, 'hash-algorithm-option'), (h) => HASH[trim(h.text)]);

			for (let e in kids(p2, 'encryption-algorithm-option')) {
				let enc = pf_cipher(txt(e, 'name'), txt(e, 'keylen'));

				if (!enc) {
					push(c.esp, null);
					continue;
				}

				if (aead(enc))
					push(c.esp, { enc, dh });
				else
					for (let h in (length(hashes) ? hashes : [ 'sha256' ]))
						push(c.esp, h ? { enc, hash: h, dh } : null);
			}

			push(t.children, c);
		}

		push(model.ipsec, t);
	}
}

function parse_proposals(s) {
	let out = [];

	for (let p in split(s ?? '', ',')) {
		p = trim(p);

		if (p == '' || p == 'default') {
			push(out, 'default');
			continue;
		}

		let parts = split(p, '-');

		if (length(filter(parts, (x) => !match(x, TOKEN))))
			push(out, null);
		else {
			let pr = { enc: parts[0] };

			for (let x in slice(parts, 1)) {
				if (match(x, /^prf/))
					pr.prf = x;
				else if (match(x, /^(modp|ecp|curve)/))
					pr.dh = x;
				else if (!match(x, /^(no)?esn$/))
					pr.hash = x;
			}

			push(out, pr);
		}
	}

	return out;
}

function read_opnsense(root, model) {
	let psks = all(root, 'OPNsense/IPsec/preSharedKeys/preSharedKey');
	let enabled = flag(root, 'ipsec/enable');

	for (let cn in all(root, 'OPNsense/Swanctl/Connections/Connection')) {
		let uuid = cn.attrs?.uuid;
		let locs = filter(all(root, 'OPNsense/Swanctl/locals/local'), (l) => txt(l, 'connection') == uuid && flag(l, 'enabled'));
		let rems = filter(all(root, 'OPNsense/Swanctl/remotes/remote'), (r) => txt(r, 'connection') == uuid && flag(r, 'enabled'));
		let loc = locs[0];
		let rem = rems[0];
		let lid = txt(loc, 'id');
		let rid = txt(rem, 'id');
		let key = null;

		for (let k in psks)
			if (txt(k, 'keyType') != 'EAP' && txt(k, 'ident') == lid && (txt(k, 'remote_ident') ?? rid) == rid)
				key = raw(k, 'Key');

		let t = {
			name: txt(cn, 'description') ?? 'swanctl',
			descr: txt(cn, 'description') ?? '',
			enabled: enabled && flag(cn, 'enabled'),
			version: { '0': 'ike', '1': 'ikev1', '2': 'ikev2' }[txt(cn, 'version') ?? '2'] ?? 'ikev2',
			local_ip: txt(cn, 'local_addrs'),
			remote: txt(cn, 'remote_addrs'),
			auth: (txt(loc, 'auth') == 'psk' && txt(rem, 'auth') == 'psk') ? 'psk' :
				((txt(loc, 'auth') == 'pubkey') ? 'pubkey' : 'other'),
			psk: key,
			local_id: { type: 'literal', value: lid },
			remote_id: { type: 'literal', value: rid },
			ike: parse_proposals(txt(cn, 'proposals')),
			rekey: int_in(txt(cn, 'rekey_time'), 60, 864000),
			dpd: int_in(txt(cn, 'dpd_delay'), 1, 3600),
			mobike: flag(cn, 'mobike'),
			encap: flag(cn, 'encap'),
			mobile: length(filter(split(txt(cn, 'pools') ?? '', ','), (p) => p != '')) > 0,
			children: [],
			problems: [],
		};

		if (length(locs) > 1 || length(rems) > 1)
			push(t.problems, 'several authentication rounds');

		for (let ch in all(root, 'OPNsense/Swanctl/children/child')) {
			if (txt(ch, 'connection') != uuid || !flag(ch, 'enabled'))
				continue;

			push(t.children, {
				name: txt(ch, 'description') ?? 'child',
				enabled: true,
				mode: txt(ch, 'mode') ?? 'tunnel',
				local_ts: map(split(txt(ch, 'local_ts') ?? '', ','), (x) => trim(x)),
				remote_ts: map(split(txt(ch, 'remote_ts') ?? '', ','), (x) => trim(x)),
				esp: parse_proposals(txt(ch, 'esp_proposals')),
				rekey: int_in(txt(ch, 'rekey_time'), 60, 864000),
				start: txt(ch, 'start_action'),
				close: txt(ch, 'close_action'),
			});
		}

		push(model.ipsec, t);
	}
}

export function read(root, model) {
	model.ipsec = [];
	read_pfsense(root, model);

	if (model.product == 'opnsense')
		read_opnsense(root, model);
}

// Translation ----------------------------------------------------------------

function hex(s) {
	let out = '';

	for (let i = 0; i < length(s); i++)
		out += sprintf('%02x', ord(s, i));

	return out;
}

function valid_id(v) {
	return is_ipv4(v) || is_ipv6(v) || valid_domain(v) ||
		match(v ?? '', /^[A-Za-z0-9._+-]{1,64}@[A-Za-z0-9.-]{1,253}$/) != null;
}

function cidr_ok(c) {
	return is_cidr4(c) || is_cidr6(c);
}

export function emit(ctx) {
	let m = ctx.model;

	if (!length(m.ipsec))
		return;

	let used = {};
	let props = {};
	let remote_subnets = [];
	let gateways = [];
	let converted = 0;

	function proposal(p, ike) {
		let parts = filter([ p.enc, p.hash, ike ? p.prf : null, p.dh ], (x) => x != null);
		let key = join('-', parts);

		if (props[key])
			return props[key];

		let sid = unique_ident(`p_${join('_', parts)}`, 63, used, 'proposal');

		props[key] = sid;
		ctx.op('ipsec', 'section', sid, 'crypto_proposal', {
			encryption_algorithm: p.enc,
			hash_algorithm: p.hash,
			prf_algorithm: ike ? p.prf : null,
			dh_group: p.dh,
		});

		return sid;
	}

	for (let t in m.ipsec) {
		let label = `IPsec "${t.descr || t.name}" to ${t.remote ?? '?'}`;

		if (!t.enabled) {
			ctx.skip(`${label}: disabled in the source configuration.`);
			continue;
		}

		if (t.mobile) {
			ctx.skip(`${label}: mobile clients are not converted (their EAP secrets are user passwords).`);
			continue;
		}

		if (t.auth != 'psk') {
			ctx.skip(`${label}: only pre-shared key authentication is converted; certificates and EAP need manual setup.`);
			continue;
		}

		if (length(t.problems)) {
			ctx.skip(`${label}: ${join(', ', t.problems)} are not converted.`);
			continue;
		}

		if (!(is_ipv4(t.remote) || is_ipv6(t.remote) || valid_domain(t.remote))) {
			ctx.skip(`${label}: the remote gateway is not an address or host name.`);
			continue;
		}

		if (t.psk == null || t.psk == '' || length(t.psk) > 1024) {
			ctx.skip(`${label}: the pre-shared key is missing.`);
			continue;
		}

		let local_ip = t.local_ip;
		let zone = null;

		if (t.local_iface) {
			let i = ctx.ifs[t.local_iface];

			if (!i || ctx.is_child(t.local_iface)) {
				ctx.skip(`${label}: interface ${t.local_iface} was not converted.`);
				continue;
			}

			zone = ctx.zone_of[t.local_iface];
			local_ip = (i.ipv4?.mode == 'static') ? i.ipv4.address : null;
		}
		else if (is_ipv4(local_ip)) {
			for (let k in ctx.order)
				if (!ctx.is_child(k) && ctx.ifs[k].ipv4?.mode == 'static' && ctx.ifs[k].ipv4.address == local_ip)
					zone = ctx.zone_of[k];
		}

		if (local_ip != null && !(is_ipv4(local_ip) || is_ipv6(local_ip))) {
			ctx.skip(`${label}: the local address ${local_ip} is not supported.`);
			continue;
		}

		// Identifiers: pfSense "my address" and "peer address" are the
		// addresses; strongSwan uses the same defaults.
		let lid = (t.local_id.type in [ 'myaddress' ]) ? local_ip :
			((t.local_id.type in [ 'address', 'fqdn', 'user_fqdn', 'literal', 'keyid tag' ]) ? t.local_id.value : null);
		let rid = (t.remote_id.type in [ 'peeraddress' ]) ? (is_ipv4(t.remote) || is_ipv6(t.remote) ? t.remote : null) :
			((t.remote_id.type in [ 'address', 'fqdn', 'user_fqdn', 'literal', 'keyid tag' ]) ? t.remote_id.value : null);

		if ((lid != null && !valid_id(lid)) || (rid != null && !valid_id(rid))) {
			ctx.skip(`${label}: identifier types other than addresses, FQDN, and user FQDN are not converted.`);
			continue;
		}

		if (!length(t.ike) || (null in t.ike)) {
			ctx.skip(`${label}: an IKE proposal uses an algorithm that is not converted.`);
			continue;
		}

		let tunnels = [];
		let bad = false;

		for (let c in t.children) {
			let clabel = `${label}, child "${c.name}"`;

			if (!c.enabled)
				continue;

			if (c.mode != 'tunnel' && c.mode != 'tunnel6') {
				ctx.skip(`${clabel}: ${c.mode} mode is not converted (route-based and transport tunnels need manual setup).`);
				bad = true;
				continue;
			}

			if (c.nat) {
				ctx.skip(`${clabel}: phase 2 NAT/BINAT is not converted.`);
				bad = true;
				continue;
			}

			let lts = map(c.local_ts, (x) => {
				let mm = match(x ?? '', /^iface:([a-z0-9_]+)$/);
				let i = mm ? ctx.ifs[mm[1]] : null;

				if (mm)
					return (i?.ipv4?.mode == 'static') ? `${ctx.net_cidr(i)}` : null;

				return x;
			});

			if (length(filter([ ...lts, ...c.remote_ts ], (x) => !cidr_ok(x))) || !length(lts) || !length(c.remote_ts)) {
				ctx.skip(`${clabel}: traffic selectors are not plain networks.`);
				bad = true;
				continue;
			}

			if (!length(c.esp) || (null in c.esp)) {
				ctx.skip(`${clabel}: an ESP proposal uses an algorithm that is not converted.`);
				bad = true;
				continue;
			}

			let sid = unique_ident(`t_${c.name}`, 31, used, 'tunnel');
			let esp = filter(c.esp, (p) => p != 'default');
			let rekey = c.rekey ?? (c.lifetime ? int(c.lifetime * 9 / 10) : null);

			ctx.op('ipsec', 'section', sid, 'tunnel', {
				local_subnet: lts,
				remote_subnet: c.remote_ts,
				crypto_proposal: length(esp) ? map(esp, (p) => proposal(p, false)) : null,
				startaction: (c.start == 'trap') ? 'trap' : ((c.start == 'none') ? 'none' : 'start'),
				closeaction: 'none',
				rekeytime: rekey ? `${rekey}s` : null,
			});
			push(tunnels, sid);
			push(remote_subnets, ...filter(c.remote_ts, (x) => is_cidr4(x)));
			ctx.conv(`${clabel}: ${join(', ', lts)} <-> ${join(', ', c.remote_ts)}${length(esp) ? ' (' + join(', ', map(esp, (p) => join('-', filter([ p.enc, p.hash, p.dh ], (x) => x)))) + ')' : ''}.`);
		}

		if (!length(tunnels)) {
			if (!bad)
				ctx.skip(`${label}: no child (phase 2) to convert.`);
			continue;
		}

		let ike = filter(t.ike, (p) => p != 'default');
		let rekey = t.rekey ?? (t.lifetime ? int(t.lifetime * 9 / 10) : null);
		let sid = unique_ident(`r_${t.name}`, 31, used, 'remote');

		ctx.op('ipsec', 'section', sid, 'remote', {
			enabled: '1',
			gateway: t.remote,
			local_ip: local_ip ?? null,
			authentication_method: 'psk',
			pre_shared_key: `0x${hex(t.psk)}`,
			local_identifier: lid,
			remote_identifier: rid,
			keyexchange: t.version,
			crypto_proposal: length(ike) ? map(ike, (p) => proposal(p, true)) : null,
			tunnel: tunnels,
			dpddelay: t.dpd ? `${t.dpd}s` : null,
			mobike: t.mobike ? '1' : '0',
			encap: t.encap ? '1' : '0',
			rekeytime: rekey ? `${rekey}s` : null,
			keyingtries: '%forever',
			fragmentation: 'yes',
		});

		if (is_ipv4(t.remote))
			push(gateways, { ip: t.remote, zone });

		converted++;
		ctx.conv(`${label} -> strongSwan remote ${sid} (${t.version}, pre-shared key, ${length(tunnels)} tunnel(s)).`);
	}

	if (!converted)
		return;

	// Firewall: decrypted traffic from the remote subnets gets its own zone,
	// which takes the rules of the source "IPsec" interface (enc0).
	ctx.ipsec_zone = { name: 'ipsec', subnets: uniq(remote_subnets) };
	ctx.zone_of.enc0 = 'ipsec';
	ctx.zone_of.ipsec = 'ipsec';
	ctx.groups.ipsec ??= [];
	push(ctx.groups.ipsec, 'ipsec');
	ctx.ipsec_gateways = gateways;
	ctx.conv(`IPsec firewall zone "ipsec" for ${join(', ', ctx.ipsec_zone.subnets)}, with the rules of the source IPsec interface.`);
	ctx.need('ipsec');
}

// fw4 parts that depend on the zones (called from fw.uc).
export function emit_firewall(ctx) {
	if (!ctx.ipsec_zone)
		return;

	for (let g in ctx.ipsec_gateways) {
		let src = g.zone ?? '*';

		ctx.op('firewall', 'add', 'rule', {
			name: 'Allow-IPsec-IKE', src, src_ip: g.ip, proto: 'udp', dest_port: '500 4500', target: 'ACCEPT', family: 'ipv4',
		});
		ctx.op('firewall', 'add', 'rule', {
			name: 'Allow-IPsec-ESP', src, src_ip: g.ip, proto: 'esp', target: 'ACCEPT', family: 'ipv4',
		});
	}

	// No masquerading toward the remote subnets. fw4 takes one dest_ip per
	// nat section and ignores a section whose dest_ip is a list.
	for (let k in ctx.uplinks ?? []) {
		for (let subnet in ctx.ipsec_zone.subnets) {
			ctx.op('firewall', 'add', 'nat', {
				name: 'IPsec-no-NAT', src: ctx.zone_of[k], dest_ip: subnet, proto: 'all',
				target: 'ACCEPT', family: 'ipv4',
			});
		}
	}

	ctx.conv(`IPsec: IKE (UDP 500/4500) and ESP from ${length(ctx.ipsec_gateways)} peer(s) are allowed and traffic to the remote subnets is not masqueraded, as the source did implicitly.`);
}
