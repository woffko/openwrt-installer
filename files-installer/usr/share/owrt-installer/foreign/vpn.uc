// VPN translation: WireGuard tunnels and peers, OpenVPN servers and clients
// with their certificates. IPsec is reported only.

'use strict';

import { at, all, kids, txt, raw, flag } from './xml.uc';
import {
	is_ipv4, is_ipv6, is_cidr4, is_cidr6, nonempty, words, b64_or_plain, pem, san_name,
	netmask, has_control
} from './util.uc';

const WG_KEY = /^[A-Za-z0-9+\/]{42}[AEIMQUYcgkosw480]=$/;

function rows(n, path) {
	let out = [];

	for (let r in all(n, path)) {
		let a = txt(r, 'address');
		let m = txt(r, 'mask');

		if (a && m)
			push(out, `${a}/${m}`);
	}

	return out;
}

function read_wireguard(root, model) {
	let wg = model.wireguard;

	// pfSense package.
	for (let t in all(root, 'installedpackages/wireguard/tunnels/item'))
		push(wg.tunnels, {
			device: txt(t, 'name'),
			enabled: txt(t, 'enabled') == 'yes',
			descr: txt(t, 'descr') ?? '',
			listen_port: nonempty(txt(t, 'listenport')),
			private_key: txt(t, 'privatekey'),
			addresses: rows(t, 'addresses/row'),
			mtu: nonempty(txt(t, 'mtu')),
		});

	for (let p in all(root, 'installedpackages/wireguard/peers/item'))
		push(wg.peers, {
			device: txt(p, 'tun'),
			enabled: txt(p, 'enabled') == 'yes',
			descr: txt(p, 'descr') ?? '',
			public_key: txt(p, 'publickey'),
			preshared_key: nonempty(txt(p, 'presharedkey')),
			endpoint: nonempty(txt(p, 'endpoint')),
			endpoint_port: nonempty(txt(p, 'port')),
			keepalive: nonempty(txt(p, 'persistentkeepalive')),
			allowed_ips: rows(p, 'allowedips/row'),
		});

	// OPNsense core (MVC).
	let clients = {};

	for (let c in all(root, 'OPNsense/wireguard/client/clients/client'))
		clients[c.attrs.uuid ?? ''] = c;

	for (let s in all(root, 'OPNsense/wireguard/server/servers/server')) {
		let device = `wg${txt(s, 'instance') ?? '0'}`;

		push(wg.tunnels, {
			device,
			enabled: flag(s, 'enabled'),
			descr: txt(s, 'name') ?? '',
			listen_port: nonempty(txt(s, 'port')),
			private_key: txt(s, 'privkey'),
			addresses: filter(words(txt(s, 'tunneladdress')), (a) => is_cidr4(a) || is_cidr6(a)),
			mtu: nonempty(txt(s, 'mtu')),
			disable_routes: flag(s, 'disableroutes'),
		});

		for (let uuid in words(txt(s, 'peers'))) {
			let c = clients[uuid];

			if (!c)
				continue;

			push(wg.peers, {
				device,
				enabled: flag(c, 'enabled'),
				descr: txt(c, 'name') ?? '',
				public_key: txt(c, 'pubkey'),
				preshared_key: nonempty(txt(c, 'psk')),
				endpoint: nonempty(txt(c, 'serveraddress')),
				endpoint_port: nonempty(txt(c, 'serverport')),
				keepalive: nonempty(txt(c, 'keepalive')),
				allowed_ips: filter(words(txt(c, 'tunneladdress')), (a) => is_cidr4(a) || is_cidr6(a)),
			});
		}
	}

	if (length(wg.tunnels))
		model.features.wireguard = true;
}

function read_certs(root, model) {
	model.certs = {};
	model.certificate_authorities = length(all(root, 'ca'));

	for (let kind in [ 'ca', 'cert' ])
		for (let c in all(root, kind)) {
			let ref = txt(c, 'refid');

			if (ref)
				model.certs[ref] = {
					kind, descr: txt(c, 'descr') ?? '', crt: pem(txt(c, 'crt')), prv: pem(txt(c, 'prv')),
					caref: nonempty(txt(c, 'caref')),
				};
		}

	model.static_keys = {};

	// OPNsense 26.x: OpenVPN static keys (tls-auth/tls-crypt).
	for (let k in all(root, 'OPNsense/OpenVPN/StaticKeys/StaticKey'))
		model.static_keys[k.attrs.uuid ?? ''] = { mode: txt(k, 'mode'), key: txt(k, 'key') };
}

function cidr_net(cidr) {
	let m = match(cidr ?? '', /^([0-9.]+)\/([0-9]{1,2})$/);

	return (m && is_ipv4(m[1])) ? `${m[1]} ${netmask(m[2])}` : null;
}

function read_openvpn(root, model) {
	for (let role in [ 'server', 'client' ])
		for (let s in all(root, `openvpn/openvpn-${role}`)) {
			let tls = nonempty(txt(s, 'tls'));

			push(model.openvpn, {
				role,
				id: txt(s, 'vpnid'),
				enabled: !flag(s, 'disable'),
				descr: txt(s, 'description') ?? '',
				mode: txt(s, 'mode'),
				protocol: txt(s, 'protocol') ?? 'UDP4',
				dev_mode: txt(s, 'dev_mode') ?? 'tun',
				interface: txt(s, 'interface'),
				port: nonempty(txt(s, 'local_port')) ?? nonempty(txt(s, 'server_port')),
				remote_host: nonempty(txt(s, 'server_addr')),
				remote_port: nonempty(txt(s, 'server_port')),
				ca: model.certs[txt(s, 'caref') ?? ''],
				cert: model.certs[txt(s, 'certref') ?? ''],
				tls_key: tls ? b64_or_plain(tls) : null,
				tls_type: txt(s, 'tls_type') ?? 'auth',
				tls_keydir: nonempty(txt(s, 'tlsauth_keydir')),
				dh: txt(s, 'dh_length') ?? 'none',
				ecdh: nonempty(txt(s, 'ecdh_curve')),
				ciphers: words(txt(s, 'data_ciphers')),
				cipher_fallback: nonempty(txt(s, 'data_ciphers_fallback')),
				digest: nonempty(txt(s, 'digest')),
				tunnel_network: nonempty(txt(s, 'tunnel_network')),
				local_networks: words(txt(s, 'local_network')),
				remote_networks: words(txt(s, 'remote_network')),
				topology: txt(s, 'topology') ?? 'subnet',
				dns: filter(map([ 1, 2, 3, 4 ], (i) => nonempty(txt(s, `dns_server${i}`))), (x) => x != null),
				// pfSense keeps unchecked boxes as empty elements here.
				client_to_client: txt(s, 'client2client') == 'yes',
				max_clients: nonempty(txt(s, 'maxclients')),
				keepalive: [ nonempty(txt(s, 'keepalive_interval')), nonempty(txt(s, 'keepalive_timeout')) ],
				username: nonempty(raw(s, 'auth_user')),
				password: nonempty(b64_or_plain(raw(s, 'auth_pass'))),
				custom: nonempty(txt(s, 'custom_options')),
			});
		}

	// OPNsense 26.x instances (MVC).
	for (let s in all(root, 'OPNsense/OpenVPN/Instances/Instance')) {
		let sk = model.static_keys[txt(s, 'tls_key') ?? ''];

		push(model.openvpn, {
			role: txt(s, 'role') ?? 'server',
			id: txt(s, 'vpnid'),
			enabled: flag(s, 'enabled'),
			descr: txt(s, 'description') ?? '',
			mode: 'server_tls',
			protocol: uc(txt(s, 'proto') ?? 'udp'),
			dev_mode: txt(s, 'dev_type') ?? 'tun',
			interface: null,
			port: nonempty(txt(s, 'port')),
			remote_host: nonempty(txt(s, 'remote')),
			remote_port: null,
			ca: model.certs[txt(s, 'ca') ?? ''],
			cert: model.certs[txt(s, 'cert') ?? ''],
			tls_key: sk?.key,
			tls_type: sk?.mode == 'crypt' ? 'crypt' : 'auth',
			tls_keydir: null,
			dh: 'none',
			ecdh: null,
			ciphers: words(txt(s, 'data-ciphers')),
			cipher_fallback: nonempty(txt(s, 'data-ciphers-fallback')),
			digest: nonempty(txt(s, 'auth')),
			tunnel_network: nonempty(txt(s, 'server')),
			local_networks: words(txt(s, 'push_route')),
			remote_networks: words(txt(s, 'route')),
			topology: txt(s, 'topology') ?? 'subnet',
			dns: words(txt(s, 'dns_servers')),
			client_to_client: false,
			max_clients: nonempty(txt(s, 'maxclients')),
			keepalive: [ nonempty(txt(s, 'keepalive_interval')), nonempty(txt(s, 'keepalive_timeout')) ],
			username: nonempty(raw(s, 'username')),
			password: nonempty(raw(s, 'password')),
			custom: null,
		});
	}

	if (length(model.openvpn))
		model.features.openvpn = true;
}

export function read(root, model) {
	read_wireguard(root, model);
	read_certs(root, model);
	read_openvpn(root, model);
};

// Translation ------------------------------------------------------------

// The OpenWrt interface keeps the source interface key when the tunnel was
// assigned (for example opt8), so rules written for it still match.
function iface_name_for(ctx, device, fallback) {
	for (let key, dev in ctx.vpn_ifaces)
		if (dev == device)
			return key;

	return fallback;
}

function emit_wireguard(ctx) {
	let wg = ctx.model.wireguard;
	let n = 0;

	for (let t in wg.tunnels) {
		let label = `WireGuard ${t.device} "${t.descr}"`;

		if (!t.enabled) {
			ctx.skip(`${label}: disabled in the source configuration.`);
			continue;
		}

		if (!match(t.private_key ?? '', WG_KEY)) {
			ctx.skip(`${label}: the private key is missing or invalid.`);
			continue;
		}

		let iface = iface_name_for(ctx, t.device, `wg${n}`);
		let vals = { proto: 'wireguard', private_key: t.private_key };

		n++;

		if (t.listen_port)
			vals.listen_port = t.listen_port;

		if (length(t.addresses))
			vals.addresses = t.addresses;

		if (t.mtu)
			vals.mtu = t.mtu;

		ctx.op('network', 'section', iface, 'interface', vals);

		let peers = 0;

		for (let p in wg.peers) {
			if (p.device != t.device)
				continue;

			if (!p.enabled || !match(p.public_key ?? '', WG_KEY)) {
				ctx.skip(`${label}: peer "${p.descr}" is disabled or has an invalid key.`);
				continue;
			}

			let pv = {
				description: san_name(p.descr) || 'peer', public_key: p.public_key,
				allowed_ips: p.allowed_ips, route_allowed_ips: t.disable_routes ? '0' : '1',
			};

			if (p.preshared_key && match(p.preshared_key, WG_KEY))
				pv.preshared_key = p.preshared_key;

			if (p.endpoint) {
				pv.endpoint_host = p.endpoint;

				if (p.endpoint_port)
					pv.endpoint_port = p.endpoint_port;
			}

			if (p.keepalive)
				pv.persistent_keepalive = p.keepalive;

			ctx.op('network', 'add', `wireguard_${iface}`, pv);
			peers++;
		}

		ctx.vpn_zone(iface, 'wireguard');
		ctx.need('wireguard');
		ctx.conv(`${label} -> interface ${iface} with ${peers} peer(s).`);
	}
}

function file_op(ctx, path, content, mode) {
	push(ctx.ops, { config: 'file', op: 'file', path, content, mode: mode ?? '0600' });
}

function emit_openvpn(ctx) {
	for (let v in ctx.model.openvpn) {
		let name = `${v.role}${v.id ?? length(ctx.ovpn_done)}`;
		let label = `OpenVPN ${v.role} "${v.descr}"`;

		push(ctx.ovpn_done, name);

		if (!v.enabled) {
			ctx.skip(`${label}: disabled in the source configuration.`);
			continue;
		}

		if (v.mode && !match(v.mode, /^(server_tls|server_tls_user|p2p_tls|server_user)$/) && v.role == 'server') {
			ctx.skip(`${label}: mode ${v.mode} is not supported.`);
			continue;
		}

		if (v.dev_mode != 'tun') {
			ctx.skip(`${label}: tap mode is not converted.`);
			continue;
		}

		if (!v.ca?.crt || !v.cert?.crt || !v.cert?.prv) {
			ctx.skip(`${label}: the CA, certificate, or private key is missing.`);
			continue;
		}

		let dir = `/etc/openvpn/${name}`;
		let proto = lc(v.protocol);
		let dev = `ovpn${substr(v.role, 0, 1)}${v.id ?? '0'}`;
		let vals = {
			enabled: '1',
			dev, dev_type: 'tun',
			proto: match(proto, /^tcp/) ? (v.role == 'server' ? 'tcp-server' : 'tcp-client') : 'udp',
			ca: `${dir}/ca.crt`, cert: `${dir}/${v.role}.crt`, key: `${dir}/${v.role}.key`,
			persist_key: '1', persist_tun: '1', verb: '3',
		};

		file_op(ctx, `${dir}/ca.crt`, v.ca.crt, '0644');
		file_op(ctx, `${dir}/${v.role}.crt`, v.cert.crt, '0644');
		file_op(ctx, `${dir}/${v.role}.key`, v.cert.prv);

		if (v.tls_key && match(v.tls_key, /-----BEGIN OpenVPN Static key V1-----/)) {
			file_op(ctx, `${dir}/tls.key`, v.tls_key);

			if (v.tls_type == 'crypt')
				vals.tls_crypt = `${dir}/tls.key`;
			else
				vals.tls_auth = `${dir}/tls.key ${v.role == 'server' ? '0' : '1'}`;
		}

		if (length(v.ciphers))
			vals.data_ciphers = v.ciphers;

		if (v.cipher_fallback)
			vals.data_ciphers_fallback = v.cipher_fallback;

		if (v.digest)
			vals.auth = v.digest;

		if (v.keepalive[0] && v.keepalive[1])
			vals.keepalive = `${v.keepalive[0]} ${v.keepalive[1]}`;

		let notes = [];

		if (v.role == 'server') {
			let net = cidr_net(v.tunnel_network);

			if (!net) {
				ctx.skip(`${label}: the IPv4 tunnel network is missing.`);
				continue;
			}

			vals.port = v.port ?? '1194';
			vals.server = net;
			vals.topology = v.topology == 'net30' ? 'net30' : 'subnet';
			vals.dh = 'none';

			if (v.dh != 'none')
				push(notes, 'ECDH replaces the DH parameters');

			if (v.ecdh && v.ecdh != 'none')
				vals.ecdh_curve = v.ecdh;

			let pushes = [];

			for (let l in v.local_networks) {
				let r = cidr_net(l);

				if (r)
					push(pushes, `route ${r}`);
			}

			for (let d in v.dns)
				if (is_ipv4(d))
					push(pushes, `dhcp-option DNS ${d}`);

			if (length(pushes))
				vals.push = pushes;

			if (v.client_to_client)
				vals.client_to_client = '1';

			if (v.max_clients)
				vals.max_clients = v.max_clients;

			if (proto == 'udp4' || proto == 'udp')
				vals.explicit_exit_notify = '1';

			if (v.mode == 'server_tls_user' || v.mode == 'server_user')
				push(notes, 'user authentication is not converted; clients authenticate by certificate only');
		}
		else {
			if (!v.remote_host) {
				ctx.skip(`${label}: the server address is missing.`);
				continue;
			}

			vals.client = '1';
			vals.nobind = '1';
			vals.remote = `${v.remote_host} ${v.remote_port ?? '1194'}`;
			vals.remote_cert_tls = 'server';

			if (v.username && v.password && !has_control(v.username) && !has_control(v.password)) {
				file_op(ctx, `${dir}/auth.txt`, `${v.username}\n${v.password}\n`);
				vals.auth_user_pass = `${dir}/auth.txt`;
			}
		}

		if (v.custom)
			push(notes, 'custom options are not converted');

		if (!ctx.ovpn_cleared) {
			// Drop the disabled samples shipped in the package configuration.
			ctx.op('openvpn', 'clear', [ 'openvpn' ]);
			ctx.ovpn_cleared = true;
		}

		ctx.op('openvpn', 'section', name, 'openvpn', vals);

		let iface = iface_name_for(ctx, dev, dev);

		ctx.op('network', 'section', iface, 'interface', { proto: 'none', device: dev });
		ctx.vpn_zone(iface, 'openvpn');
		ctx.need('openvpn');

		if (length(notes))
			ctx.approx(`${label} -> ${name}: ${join('; ', notes)}.`);
		else
			ctx.conv(`${label} -> ${name} on ${dev}.`);
	}
}

export function emit(ctx) {
	ctx.ovpn_done = [];
	emit_wireguard(ctx);
	emit_openvpn(ctx);
};
