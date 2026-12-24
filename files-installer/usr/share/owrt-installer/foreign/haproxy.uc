// The HAProxy package of pfSense -> HAProxy Advanced (woffko/luci-app-haproxy-advanced).
//
// pfSense builds frontends with free conditions and actions; HAProxy Advanced
// has services: one host name, one backend, and an ordered access policy. The
// result must never let more through than the source did:
//  - an "allow" that has no equivalent is left out, the rules after it decide;
//  - a service whose other restrictions have no equivalent is created disabled
//    and the report says what to check.
// Passwords are not imported. Users are created disabled, so nobody can log in
// until they get a new password.

'use strict';

import { at, all, txt, flag } from './xml.uc';
import {
	is_ipv4, is_ipv6, is_cidr4, is_cidr6, nonempty, words, valid_domain, unique_ident, int_in, san_name, port_ok
} from './util.uc';
import { expand_alias } from './fw.uc';

const FEATURE = 'haproxy';
const CERT_DIR = '/etc/haproxy-advanced/certs';
const DENY_STATUSES = [ '400', '401', '403', '404', '405', '429', '500', '503' ];
const LOG_LEVELS = { emerg: 'emerg', alert: 'alert', crit: 'crit', err: 'err', warning: 'warning', notice: 'notice', info: 'info', debug: 'debug' };
const HTTP_METHODS = [ 'GET', 'HEAD', 'POST', 'PUT', 'DELETE', 'PATCH', 'OPTIONS' ];

// Actions that change neither who gets in nor what the server sees in a way
// that matters for access; the service still works without them.
const COSMETIC = /^(http-response_(add|set|del|replace)-(header|value)|http-after-response_|http-response_(set-status|allow)|tcp-re(quest|sponse)_(connection|content)_accept)/;

// Reading ----------------------------------------------------------------

function decoded_lines(s) {
	let text = s ? b64dec(replace(s, /[ \t\r\n]+/g, '')) : null;

	return filter(map(split(text ?? '', /\r?\n/), (l) => trim(l)), (l) => l != '' && substr(l, 0, 1) != '#');
}

// DNS names of a certificate: the dNSName entries of subjectAltName.
function cert_names(crt) {
	let m = match(replace(crt ?? '', /[ \t\r\n]+/g, ''), /-----BEGINCERTIFICATE-----([A-Za-z0-9+\/=]+)-----END/);
	let der = m ? b64dec(m[1]) : null;
	let names = [];
	let pos = der ? index(der, '\x55\x1d\x11') : -1;

	if (pos < 0)
		return names;

	function len_at(p) {
		let n = ord(der, p) ?? 0;

		if (n < 128)
			return [ n, p + 1 ];

		let v = 0;
		let c = n & 127;

		for (let i = 1; i <= c && c <= 3; i++)
			v = v * 256 + (ord(der, p + i) ?? 0);

		return [ v, p + 1 + c ];
	}

	pos += 3;

	// An optional BOOLEAN "critical" precedes the OCTET STRING.
	if (ord(der, pos) == 1)
		pos += 3;

	if (ord(der, pos) != 4)
		return names;

	pos = len_at(pos + 1)[1];

	if (ord(der, pos) != 0x30)
		return names;

	let l = len_at(pos + 1);
	let end = l[1] + l[0];

	pos = l[1];

	while (pos < end) {
		let tag = ord(der, pos);

		l = len_at(pos + 1);

		if (tag == 0x82)
			push(names, lc(substr(der, l[1], l[0])));

		pos = l[1] + l[0];
	}

	return names;
}

function read_addresses(f) {
	let out = map(all(f, 'a_extaddr/item'), (e) => ({
		addr: nonempty(txt(e, 'extaddr')), custom: nonempty(txt(e, 'extaddr_custom')),
		port: nonempty(txt(e, 'extaddr_port')), ssl: txt(e, 'extaddr_ssl') == 'yes',
	}));

	// Before package version 0.40 a frontend had one address.
	if (!length(out) && nonempty(txt(f, 'port')))
		push(out, { addr: nonempty(txt(f, 'extaddr')) ?? 'wan_ipv4', custom: null,
			port: txt(f, 'port'), ssl: txt(f, 'ssloffload') == 'yes' });

	return out;
}

export function read(root, model) {
	model.haproxy = null;
	// Addresses and ports that a reverse proxy of the source used; the web
	// interface of the router must not answer there instead.
	model.proxy_ports = {};

	for (let f in all(root, 'OPNsense/HAProxy/frontends/frontend'))
		if (flag(root, 'OPNsense/HAProxy/general/enabled') && flag(f, 'enabled'))
			for (let b in words(txt(f, 'bind'))) {
				let m = match(b, /:([0-9]{1,5})$/);

				if (m)
					model.proxy_ports[m[1]] = true;
			}

	let h = at(root, 'installedpackages/haproxy');

	if (!h || !length(all(h, 'ha_backends/item')))
		return;

	let proxy = {
		enabled: at(h, 'enable') != null,
		maxconn: nonempty(txt(h, 'maxconn')), log_level: nonempty(txt(h, 'loglevel')),
		frontends: [], pools: {}, userlists: {}, global_lines: 0,
	};
	let current = null;

	for (let line in decoded_lines(txt(h, 'advanced'))) {
		let w = split(line, /[ \t]+/);

		if (w[0] == 'userlist' && w[1]) {
			current = w[1];
			proxy.userlists[current] = [];
		}
		else if (w[0] == 'user' && w[1] && current) {
			push(proxy.userlists[current], w[1]);
		}
		else if (w[0] != 'group' || !current) {
			current = null;
			proxy.global_lines++;
		}
	}

	for (let f in all(h, 'ha_backends/item')) {
		let fe = {
			name: txt(f, 'name') ?? '', active: txt(f, 'status') == 'active', type: txt(f, 'type') ?? 'http',
			primary: txt(f, 'secondary') == 'yes' ? txt(f, 'primary_frontend') : null,
			addresses: read_addresses(f),
			cert: nonempty(txt(f, 'ssloffloadcert')),
			certs: filter(map(all(f, 'ha_certificates/item'), (c) => nonempty(txt(c, 'ssl_certificate'))), (c) => c),
			by_cert: length(filter([ 'ssloffloadacl', 'ssloffloadacl_an', 'ssloffloadacladditional', 'ssloffloadacladditional_an' ],
				(k) => txt(f, k) == 'yes')) > 0,
			client_ca: length(filter(all(f, 'clientcert_ca/item'), (c) => nonempty(txt(c, 'cert_ca')))) > 0,
			acls: map(all(f, 'ha_acls/item'), (a) => ({
				name: txt(a, 'name') ?? '', expression: txt(a, 'expression') ?? '', value: txt(a, 'value') ?? '',
				not: txt(a, 'not') == 'yes',
			})),
			actions: all(f, 'a_actionitems/item'),
			pool: nonempty(txt(f, 'backend_serverpool')),
			forwardfor: nonempty(txt(f, 'forwardfor')) != null,
			client_timeout: nonempty(txt(f, 'client_timeout')),
			lines: decoded_lines(txt(f, 'advanced')),
		};

		push(proxy.frontends, fe);

		if (proxy.enabled && fe.active)
			for (let a in fe.addresses)
				if (match(a.port ?? '', /^[0-9]{1,5}$/))
					model.proxy_ports[a.port] = true;
	}

	for (let p in all(h, 'ha_pools/item'))
		proxy.pools[txt(p, 'name') ?? ''] = p;

	model.haproxy = proxy;
};

// Conditions --------------------------------------------------------------

function plain_path(v) {
	return length(v) <= 200 && match(v, /^\/[A-Za-z0-9._~!*+,;=:@\/-]*$/) && !match(v, /\/\/|(^|\/)\.\.?(\/|$)/);
}

function host_name(v) {
	v = lc(replace(v, /:[0-9]+$/, ''));

	return (valid_domain(v) && !is_ipv4(v)) ? v : null;
}

function networks_of(ctx, value) {
	if (ctx.model.aliases[value]) {
		let before = length(ctx.unresolved_alias_entries);
		let list = expand_alias(ctx, value, 'addr');

		// A host name in the alias cannot be compared with addresses.
		return (length(ctx.unresolved_alias_entries) == before && length(list ?? [])) ? list : null;
	}

	let list = words(value);

	return (length(list) && !length(filter(list, (x) => !(is_ipv4(x) || is_ipv6(x) || is_cidr4(x) || is_cidr6(x))))) ? list : null;
}

function read_condition(ctx, a) {
	let v = words(a.value);
	let all_of = (kind, fn) => {
		let l = map(split(trim(a.value), /[ \t]+/), fn);

		return (length(l) && !length(filter(l, (x) => !x))) ? { kind, values: l } : { kind: 'other' };
	};

	switch (a.expression) {
	case 'host_matches':
		return all_of('host', host_name);

	case 'ssl_sni_matches':
		return all_of('sni', host_name);

	case 'path_starts_with':
		return all_of('path', (p) => plain_path(p) ? p : null);

	case 'path_matches':
		return all_of('exact', (p) => plain_path(p) ? p : null);

	case 'source_ip':
		v = networks_of(ctx, trim(a.value));
		return v ? { kind: 'source', values: v } : { kind: 'other' };

	case 'custom':
		let m = match(a.value, /^http_auth\(([A-Za-z0-9_.-]+)\)$/);

		if (m)
			return { kind: 'login', values: [ m[1] ] };

		if ((m = match(a.value, /^src ([0-9A-Fa-f:.\/ ]+)$/)) && (v = networks_of(ctx, m[1])))
			return { kind: 'source', values: v };

		if ((m = match(a.value, /^method ([A-Z ]+)$/)) && !length(filter(words(m[1]), (x) => !(x in HTTP_METHODS))))
			return { kind: 'method', values: words(m[1]) };
	}

	return { kind: 'other' };
}

// Conditions by name. HAProxy joins conditions of one name with "or".
function conditions(ctx, fe) {
	let out = {};

	for (let a in fe.acls) {
		let c = read_condition(ctx, a);
		let old = out[a.name];

		if (!old)
			out[a.name] = { ...c, not: a.not };
		else if (old.kind == c.kind && c.kind != 'other')
			out[a.name] = { kind: c.kind, values: [ ...old.values, ...c.values ], not: old.not || a.not };
		else
			out[a.name] = { kind: 'other', not: old.not || a.not };
	}

	return out;
}

// The conditions of one action as [ { kind, values, neg } ], null when they
// cannot be read. pfSense applies "not" of a condition only to its bare name.
function terms_of(table, expr) {
	let out = [];

	for (let w in split(trim(expr ?? ''), /[ \t]+/)) {
		if (w == '')
			continue;

		let neg = substr(w, 0, 1) == '!';
		let c = table[neg ? substr(w, 1) : w];

		if (!c)
			return null;

		push(out, { kind: c.kind, values: c.values, neg: neg || c.not });
	}

	return out;
}

function subset(a, b) {
	return !length(filter(a, (x) => !(x in b)));
}

// Policy ------------------------------------------------------------------

function field(item, name) {
	return nonempty(txt(item, (txt(item, 'action') ?? '') + name));
}

// pfSense writes the realm as it is, so it can carry the condition of the
// rule: "realm Name unless LoggedIn". Returns [ realm, condition or null ],
// where a condition that cannot be read names no known one.
function realm_of(item) {
	let s = replace(field(item, 'realm') ?? '', /^realm[ \t]+/, '');
	let m = match(s, /^("[^"]*"|[^ \t]*)[ \t]+(if|unless)[ \t]+(.+)$/);

	if (!m)
		return [ replace(s, /^"(.*)"$/, '$1'), null ];

	let names = split(trim(m[3]), /[ \t]+/);
	let cond = m[3];

	if (m[2] == 'unless')
		cond = length(names) == 1 ? (substr(names[0], 0, 1) == '!' ? substr(names[0], 1) : '!' + names[0]) : '?';

	return [ replace(m[1], /^"(.*)"$/, '$1'), cond ];
}

// The actions of the frontends that apply to requests for `hosts`, without
// their host conditions. An action whose host condition matches only some of
// the names is marked as unreadable.
function actions_for(fes, hosts, kind) {
	let out = [];

	for (let fe in fes)
		for (let item in fe.actions) {
			let action = txt(item, 'action') ?? '';

			if (action == 'use_backend')
				continue;

			let cond = action == 'http-request_auth' ? realm_of(item)[1] : null;
			// Text after the name uses the raw state of a condition.
			let raw = cond ? terms_of(fe.raw_table, cond) : [];
			let terms = terms_of(fe.table, txt(item, 'acl'));

			terms = (terms && raw) ? [ ...terms, ...raw ] : null;

			if (terms && fe.cert_hosts)
				push(terms, { kind, values: fe.cert_hosts, neg: false });

			let applies = true;
			let rest = [];

			for (let t in terms ?? []) {
				if (t.kind != kind) {
					push(rest, t);
					continue;
				}

				let hit = length(filter(hosts, (x) => x in t.values));

				if (hit == (t.neg ? length(hosts) : 0))
					applies = false;
				else if (hit != (t.neg ? 0 : length(hosts)))
					terms = null;
			}

			if (applies)
				push(out, { action, item, terms: terms ? rest : null });
		}

	return out;
}

const LABELS = {
	'http-request_allow': 'allow', 'http-request_deny': 'deny', 'http-request_tarpit': 'tarpit',
	'http-request_auth': 'login', 'http-request_redirect': 'redirect', custom: 'custom action',
};

// Ordered pfSense actions -> rules of HAProxy Advanced.
function policy(ctx, acts) {
	let p = { rules: [], headers: [], notes: [], problems: [], groups: {} };
	let trusted = [];
	let restricting = (a) => a.action in [ 'http-request_deny', 'http-request_tarpit', 'http-request_auth' ];

	for (let i, a in acts) {
		let label = LABELS[a.action] ?? replace(a.action, '_', ' ');

		if (match(a.action, COSMETIC)) {
			push(p.notes, `the action "${label}" is left out`);
			continue;
		}

		if (match(a.action, /^http-request_(set|del)-header$/)) {
			let name = field(a.item, 'name');
			let fmt = field(a.item, 'fmt') ?? '%';
			let value = a.action == 'http-request_del-header' ? '' : replace(fmt, /^"(.*)"$/, '$1');

			// Words without quotes would be more than a value.
			if (a.terms && (value == '' || value != fmt || !match(value, /[ \t]/)) && !length(a.terms) && match(name ?? '', /^[A-Za-z0-9-]{1,64}$/) &&
			    match(value, /^[A-Za-z0-9 ._,;:=+*@!?()\/-]*$/))
				push(p.headers, `${name}: ${value}`);
			else
				push(p.notes, `the header action for "${san_name(name) || 'a header'}" is left out`);

			continue;
		}

		if (!(a.action == 'http-request_allow' || restricting(a))) {
			push(p.problems, `the action "${label}"`);
			continue;
		}

		let t = { source: null, path: null, method: null };
		let negated = [];
		let login = null;
		let readable = a.terms != null;
		let reachable = true;
		let exact = false;

		for (let c in a.terms ?? []) {
			if (c.kind == 'source' && length(trusted) && subset(c.values, trusted)) {
				// These clients were let in before this action.
				if (!c.neg)
					reachable = false;
			}
			else if (c.kind == 'login' && !login) {
				login = c;
			}
			else if (c.neg && c.kind in [ 'source', 'path' ]) {
				push(negated, c);
			}
			else if (!c.neg && c.kind == 'exact' && !t.path) {
				t.path = c.values;
				exact = true;
			}
			else if (!c.neg && c.kind in [ 'source', 'path', 'method' ] && !t[c.kind]) {
				t[c.kind] = c.values;
			}
			else {
				readable = false;
			}
		}

		if (!reachable)
			continue;

		if (a.action == 'http-request_allow') {
			if (!readable || login || length(negated) || exact) {
				push(p.notes, 'an allow rule has no equivalent and is left out; its requests go through the rules after it');
				continue;
			}

			push(p.rules, { action: 'allow', ...t });

			if (!t.path && !t.method) {
				if (!t.source)
					break;

				push(trusted, ...t.source);
			}

			continue;
		}

		let rule = { action: 'deny', ...t };

		if (a.action == 'http-request_auth') {
			// "Ask for a login unless there is one" is what the rule does.
			if (login && !login.neg)
				readable = false;

			let lists = keys(ctx.model.haproxy.userlists);
			let list = login?.values?.[0] ?? (length(lists) == 1 ? lists[0] : null);

			rule.action = 'auth';
			rule.list = list ?? 'haproxy_users';
			p.groups[rule.list] ??= realm_of(a.item)[0];
		}
		else {
			let status = field(a.item, 'deny_status');

			if (login || (status && !match(status, /^[0-9]{3}$/)))
				readable = false;

			rule.deny_status = (status in DENY_STATUSES) ? status : null;
		}

		if (exact)
			push(p.notes, `a ${label} rule for one exact path now covers everything below it`);

		// "Unless": the exception needs an allow rule, which ends the policy.
		// That is the same only if no other restriction follows.
		if (length(negated)) {
			let last = !length(filter(slice(acts, i + 1), restricting));

			if (length(negated) == 1 && last && !t[negated[0].kind]) {
				push(p.rules, { action: 'allow', ...t, [negated[0].kind]: negated[0].values });
			}
			else {
				readable = false;
			}
		}

		if (readable)
			push(p.rules, rule);
		else
			push(p.problems, `a ${label} rule`);
	}

	return p;
}

// Backends ----------------------------------------------------------------

function milliseconds(v, fallback) {
	let n = int_in(v, 1, 86400000);

	return `${n ?? fallback}ms`;
}

function emit_pool(ctx, st, name, mode, port) {
	let p = ctx.model.haproxy.pools[name];
	// Servers without a port use the one of the frontend.
	let floating = length(filter(all(p, 'ha_servers/item'), (s) => !nonempty(txt(s, 'port')))) > 0;
	let key = `${mode}:${name}:${floating ? port : ''}`;

	if (st.pools[key])
		return st.pools[key];

	let out = { problems: [], notes: [], hsts: null, id: null };

	st.pools[key] = out;

	if (!p) {
		push(out.problems, `the server pool "${san_name(name)}", which does not exist`);
		return out;
	}

	out.id = unique_ident(name, 48, st.used, 'pool');

	let balance = nonempty(txt(p, 'balance'));
	let check = txt(p, 'check_type') ?? 'none';
	let vals = {
		balance: balance in [ 'leastconn', 'source' ] ? balance : 'roundrobin',
		timeout_connect: milliseconds(txt(p, 'connection_timeout'), 30000),
		timeout_server: milliseconds(txt(p, 'server_timeout'), 30000),
		health_check: check in [ 'none', '' ] ? 'none' : ((check == 'HTTP' && mode == 'http') ? 'http' : 'tcp'),
	};

	if (balance && !(balance in [ 'roundrobin', 'static-rr', 'leastconn', 'source' ]))
		push(out.notes, `balancing by ${san_name(balance)} becomes round robin`);

	if (vals.health_check != 'none') {
		vals.check_interval = milliseconds(txt(p, 'checkinter'), 1000);

		if (vals.health_check == 'http') {
			let method = txt(p, 'httpcheck_method');
			let uri = nonempty(txt(p, 'monitor_uri')) ?? '/';
			let host = match(txt(p, 'monitor_httpversion') ?? '', /[Hh]ost:(\\ | )*([A-Za-z0-9.-]+)/);

			vals.check_method = method in [ 'GET', 'HEAD', 'OPTIONS' ] ? method : 'OPTIONS';
			vals.check_path = match(uri, /^\/[A-Za-z0-9._~!*+,;=:@\/?&-]*$/) ? uri : '/';
			vals.check_host = host ? host_name(host[2]) : null;
		}
		else if (check != 'Basic') {
			push(out.notes, `the ${san_name(check)} health check becomes a TCP check`);
		}
	}

	if (txt(p, 'persist_cookie_enabled') == 'yes' || !(txt(p, 'persist_sticky_type') in [ null, '', 'none' ])) {
		vals.balance = 'source';
		push(out.notes, 'sessions stay on one server by client address');
	}

	if (txt(p, 'transparent_clientip') == 'yes')
		push(out.notes, 'the servers see the address of the router instead of the client address');

	if (txt(p, 'stats_enabled') == 'yes')
		push(out.notes, 'the statistics page is left out; HAProxy Advanced shows the state in LuCI');

	let hsts = int_in(txt(p, 'strict_transport_security'), 1, 1000000000);

	if (hsts)
		out.hsts = `${hsts}`;

	// Backend lines and actions can restrict access as well.
	for (let line in decoded_lines(txt(p, 'advanced_backend')))
		if (match(line, /(http|tcp)-request|deny|reject|auth|allow|acl/)) {
			push(out.problems, `lines in the advanced settings of the pool "${san_name(name)}"`);
			break;
		}
		else {
			push(out.notes, `the advanced line "${san_name(line)}" of the pool is left out`);
		}

	if (length(filter(all(p, 'a_actionitems/item'), (x) => !match(txt(x, 'action') ?? '', COSMETIC))))
		push(out.problems, `actions of the pool "${san_name(name)}"`);

	ctx.op('haproxy-advanced', 'section', out.id, 'backend', vals);

	let names = {};

	for (let s in all(p, 'ha_servers/item')) {
		let status = txt(s, 'status') ?? 'active';
		let label = san_name(txt(s, 'name')) || 'server';
		let address = lc(txt(s, 'address') ?? '');
		let sport = nonempty(txt(s, 'port')) ?? port;

		if (nonempty(txt(s, 'forwardto')) || !(is_ipv4(address) || is_ipv6(address) || valid_domain(address)) ||
		    !port_ok(sport) || index(sport, '-') >= 0) {
			push(out.notes, `the server "${label}" is left out: its address or port is not supported`);
			continue;
		}

		let sname = substr(replace(label, /[^A-Za-z0-9_.-]/g, '_'), 0, 40);

		for (let n = 2; names[sname]; n++)
			sname = `${substr(replace(label, /[^A-Za-z0-9_.-]/g, '_'), 0, 40)}_${n}`;

		names[sname] = true;

		let tls = mode == 'http' && txt(s, 'ssl') == 'yes';
		let v = {
			backend: out.id, name: sname, address, port: sport,
			enabled: status in [ 'active', 'backup' ] ? '1' : '0', backup: status == 'backup' ? '1' : null,
			tls: tls ? '1' : null, weight: int_in(txt(s, 'weight'), 0, 256), maxconn: int_in(txt(s, 'maxconn'), 1, 1000000),
		};

		if (tls && txt(s, 'sslserververify') == 'yes') {
			let ca = ctx.model.certs?.[txt(s, 'ssl-server-ca') ?? ''];

			v.verify = 'required';
			v.verifyhost = host_name(txt(s, 'verifyhost') ?? '');
			v.ca_file = '@system-ca';

			if (ca?.crt) {
				v.ca_file = `${CERT_DIR}/${unique_ident('ca_' + ca.descr, 40, st.files, 'ca')}.pem`;
				push(ctx.ops, { config: 'file', op: 'file', path: v.ca_file, content: rtrim(ca.crt) + '\n', mode: '0600' });
			}
		}

		ctx.op('haproxy-advanced', 'add', 'server', v);
	}

	if (!length(names))
		push(out.problems, `the server pool "${san_name(name)}", which has no usable server`);

	return out;
}

// Certificate, chain without the root, and key in one file, as pfSense does.
function emit_cert(ctx, st, ref) {
	if (ref in st.certs)
		return st.certs[ref];

	let c = ctx.model.certs?.[ref];

	st.certs[ref] = null;

	if (!c?.crt || !c?.prv)
		return null;

	let parts = [ rtrim(c.crt) ];
	let seen = {};

	for (let up = c.caref; up && !seen[up]; ) {
		seen[up] = true;

		let ca = ctx.model.certs[up];

		up = ca?.caref;

		if (ca?.crt && up)
			push(parts, rtrim(ca.crt));
	}

	push(parts, rtrim(c.prv));

	let path = `${CERT_DIR}/${unique_ident(c.descr, 40, st.files, 'certificate')}.pem`;

	push(ctx.ops, { config: 'file', op: 'file', path, content: join('\n', parts) + '\n', mode: '0600' });
	push(st.cert_names, san_name(c.descr) || 'unnamed');
	st.certs[ref] = path;

	return path;
}

// Listeners ---------------------------------------------------------------

// The address of a frontend as { token, family } or null.
function listen_address(ctx, a) {
	if (a.addr == 'custom')
		return is_ipv4(a.custom ?? '') ? { token: a.custom, family: 'ipv4' } :
			(is_ipv6(a.custom ?? '') ? { token: a.custom, family: 'ipv6' } : null);

	let m = match(a.addr ?? '', /^(.+)_ipv([46])$/);

	if (m) {
		let family = `ipv${m[2]}`;

		if (m[1] == 'any')
			return { token: '*', family };

		if (m[1] == 'localhost')
			return { token: family == 'ipv4' ? '127.0.0.1' : '::1', family };

		return (ctx.ifs[m[1]] && match(m[1], /^[A-Za-z0-9_]{1,31}$/)) ? { token: m[1], family } : null;
	}

	// Virtual IPs: the address itself or the identifier of the entry.
	let ip = is_ipv4(a.addr ?? '') ? a.addr : filter(ctx.model.vips ?? [], (v) => v.uniqid && `_vip${v.uniqid}` == a.addr)[0]?.address;

	return is_ipv4(ip ?? '') ? { token: ip, family: 'ipv4' } : null;
}

const TO_HTTPS = /^(http-request )?redirect scheme https( code 30[1278])?( if !\{ ssl_fc \})?$/;

// A plain HTTP frontend that only sends clients to HTTPS.
function only_redirects(fes) {
	let found = false;

	for (let fe in fes) {
		for (let l in fe.lines)
			if (match(l, TO_HTTPS))
				found = true;
			else
				return false;

		for (let i in fe.actions) {
			if (txt(i, 'action') == 'http-request_redirect' &&
			    match(replace(field(i, 'rule') ?? '', /^"(.*)"$/, '$1'), /^scheme https( code 30[1278])?$/))
				found = true;
			else if (txt(i, 'action') != 'use_backend')
				return false;
		}
	}

	return found;
}

function emit_listeners(ctx, st, fe, tls_only) {
	let groups = {};

	for (let a in fe.addresses) {
		let l = listen_address(ctx, a);

		if (!l || !match(a.port ?? '', /^[0-9]{1,5}$/)) {
			ctx.skip(`HAProxy frontend "${san_name(fe.name)}": the address ${san_name(a.custom ?? a.addr)} port ${san_name(a.port)} is not supported.`);
			continue;
		}

		let ssl = fe.type == 'https' || (a.ssl && (fe.cert != null || length(fe.certs) > 0));

		if (tls_only && !ssl)
			continue;

		let key = `${a.port}|${ssl}|${l.family}`;

		groups[key] ??= { port: a.port, tls: ssl, family: l.family, tokens: [] };

		if (!(l.token in groups[key].tokens))
			push(groups[key].tokens, l.token);
	}

	let out = [];

	for (let k, g in groups) {
		g.id = unique_ident(`${fe.name}_${g.port}${g.family == 'ipv6' ? '_v6' : ''}`, 48, st.used, 'listener');
		push(out, g);
		push(st.listeners, g);
	}

	return out;
}

// Services ----------------------------------------------------------------

// Which names go to which pool: [ { hosts, pool } ], plus what has no
// equivalent. The first match wins, the default pool comes last.
function routes(ctx, fes, kind) {
	let out = { list: [], problems: [], unnamed: false };
	let taken = {};

	function add(hosts, pool) {
		hosts = filter(uniq(hosts), (x) => !taken[x]);

		for (let x in hosts)
			taken[x] = true;

		if (length(hosts))
			push(out.list, { hosts, pool });

		return length(hosts);
	}

	let defaults = [];

	for (let fe in fes) {
		for (let item in fe.actions) {
			if (txt(item, 'action') != 'use_backend')
				continue;

			let pool = field(item, 'backend');
			let terms = terms_of(fe.table, txt(item, 'acl'));

			if (terms && !length(terms)) {
				push(defaults, { fe, pool });
				continue;
			}

			let t = terms?.[0];

			if (length(terms ?? []) == 1 && t.kind == kind && !t.neg)
				add(filter(t.values, (x) => !fe.cert_hosts || x in fe.cert_hosts), pool);
			else
				push(out.problems, 'a choice of the server pool by something other than the host name');
		}

		if (fe.pool)
			push(defaults, { fe, pool: fe.pool });
	}

	for (let d in defaults) {
		// "Deny unless the host is ..." names the hosts of the default pool.
		let hosts = [];

		for (let item in d.fe.actions) {
			let terms = terms_of(d.fe.table, txt(item, 'acl'));

			if (txt(item, 'action') in [ 'http-request_deny', 'tcp-request_content_reject' ] && length(terms ?? []) &&
			    !length(filter(terms, (t) => t.kind != kind || !t.neg)))
				for (let t in terms)
					push(hosts, ...t.values);
		}

		let guessed = !length(hosts);

		if (guessed)
			hosts = d.fe.cert_hosts ?? filter(d.fe.names, (x) => valid_domain(x));

		if (!add(hosts, d.pool) && guessed)
			out.unnamed = true;
		else if (guessed && !d.fe.cert_hosts)
			out.by_cert = true;
	}

	return out;
}

function emit_group(ctx, st, list, realm) {
	if (st.groups[list])
		return st.groups[list];

	let id = unique_ident(list, 48, st.used, 'users');

	st.groups[list] = id;
	realm = trim(replace(realm ?? '', /[^A-Za-z0-9 ._,;:=+*@!?()\/-]/g, ''));
	ctx.op('haproxy-advanced', 'section', id, 'auth_group', { realm: substr(realm || 'Restricted', 0, 128) });

	for (let u in ctx.model.haproxy.userlists[list] ?? [])
		if (match(u, /^[A-Za-z0-9._@-]{1,64}$/)) {
			ctx.op('haproxy-advanced', 'add', 'user', { group: id, username: u, enabled: '0' });
			push(st.users, u);
		}

	st.logins = true;

	return id;
}

function emit_service(ctx, st, fes, listener, route, common) {
	let fe = fes[0];
	let mode = fe.type == 'https' ? 'passthrough' : 'http';
	let kind = mode == 'http' ? 'host' : 'sni';
	let pool = emit_pool(ctx, st, route.pool, mode == 'http' ? 'http' : 'tcp', listener.port);
	let acts = actions_for(fes, route.hosts, kind);
	let pol;
	let vals = { listener: listener.id, hostname: route.hosts, backend: pool.id };

	if (mode == 'passthrough') {
		pol = { rules: [], headers: [], notes: [], problems: [], groups: {} };
		vals.mode = 'passthrough';

		for (let a in acts) {
			let t = a.terms;

			if (match(a.action, /^tcp-request_(connection|content)_accept$/) && t && !length(t))
				continue;

			// "Reject unless the client is in ..." is the trusted network list.
			if (match(a.action, /^tcp-request_(connection|content)_reject$/) && length(t ?? []) == 1 &&
			    t[0].kind == 'source' && t[0].neg && !vals.trusted_network)
				vals.trusted_network = t[0].values;
			else if (t == null || length(t) || match(a.action, /reject|custom|lua|service/))
				push(pol.problems, `the action "${replace(a.action, /_/g, ' ')}"`);
		}
	}
	else {
		pol = policy(ctx, acts);
		vals.forward_headers = fe.forwardfor ? '1' : '0';
		vals.request_header = length(pol.headers) ? pol.headers : null;

		if (pool.hsts && listener.tls) {
			vals.hsts = '1';
			vals.hsts_max_age = pool.hsts;
		}

		if (listener.tls) {
			let refs = [];

			for (let f in fes)
				push(refs, ...filter([ f.cert, ...f.certs ], (r) => r));

			let named = filter(refs, (r) => length(filter(cert_names(ctx.model.certs?.[r]?.crt), (n) => n == route.hosts[0] ||
				(substr(n, 0, 2) == '*.' && substr(n, 1) == substr(route.hosts[0], index(route.hosts[0], '.'))))));

			vals.certificate = emit_cert(ctx, st, named[0] ?? refs[0] ?? '');

			if (!vals.certificate)
				push(pol.problems, 'its certificate, which has no key in this file');
		}
	}

	let problems = uniq([ ...common, ...pol.problems, ...pool.problems ]);
	let id = unique_ident(replace(route.hosts[0], /[.-]/g, '_'), 48, st.used, 'service');
	let label = `HAProxy "${san_name(fe.name)}" port ${listener.port}: ${join(', ', route.hosts)}`;

	vals.enabled = length(problems) ? '0' : '1';
	ctx.op('haproxy-advanced', 'section', id, 'service', vals);

	let order = 0;

	for (let r in pol.rules) {
		order += 10;
		ctx.op('haproxy-advanced', 'add', 'rule', {
			service: id, order: `${order}`, action: r.action, source: r.source, path: r.path, method: r.method,
			deny_status: r.deny_status, auth_group: r.list ? emit_group(ctx, st, r.list, pol.groups[r.list]) : null,
		});
	}

	let summary = `${label} -> HAProxy Advanced service ${id}${length(pol.rules) ? ' with ' + length(pol.rules) + ' access rule(s)' : ''}`;

	if (length(problems)) {
		st.disabled++;
		ctx.approx(`${summary}. It is disabled, because this has no equivalent: ${join('; ', problems)}. Check its access rules under Services > HAProxy Advanced before you enable it.`);
	}
	else {
		st.enabled++;
		ctx.conv(`${summary}.`);
	}

	for (let n in uniq([ ...pol.notes, ...pool.notes ]))
		ctx.approx(`${label}: ${n}.`);
}

export function emit(ctx) {
	let h = ctx.model.haproxy;

	if (!h) {
		if (length(filter(ctx.model.packages, (p) => p in [ 'haproxy', 'haproxy-devel' ])))
			ctx.skip('HAProxy: no frontend is configured.');

		return;
	}

	ctx.unresolved_alias_entries ??= {};

	let active = filter(h.frontends, (f) => f.active);

	if (ctx.declined(FEATURE)) {
		ctx.skip('HAProxy is not converted: it needs HAProxy Advanced, an unofficial package, which was declined.');
		return;
	}

	if (!length(active)) {
		ctx.skip('HAProxy: no active frontend.');
		return;
	}

	let st = {
		used: {}, files: {}, pools: {}, certs: {}, groups: {}, cert_names: [], users: [], listeners: [],
		enabled: 0, disabled: 0, logins: false,
	};
	let redirects = [];
	let start = length(ctx.ops);

	ctx.op('haproxy-advanced', 'clear', [ 'listener', 'service', 'backend', 'server', 'rule', 'auth_group', 'user' ]);

	// TLS frontends first: a plain one may turn out to be their redirect.
	for (let plain in [ false, true ])
		for (let fe in active) {
			if (fe.primary)
				continue;

			let label = `HAProxy frontend "${san_name(fe.name)}"`;
			let fes = [ fe, ...filter(active, (f) => f.primary == fe.name) ];
			let has_tls = fe.type == 'https' || length(filter(fe.addresses, (a) => a.ssl)) > 0;

			if (has_tls == plain)
				continue;

			if (!(fe.type in [ 'http', 'https' ])) {
				ctx.skip(`${label}: plain TCP is not supported by HAProxy Advanced; use a port forward or an own HAProxy configuration.`);
				continue;
			}

			if (!has_tls && only_redirects(fes)) {
				push(redirects, fe);
				continue;
			}

			// One frontend for both ports with "redirect scheme https if !{ ssl_fc }".
			let redirect_line = length(filter(fe.lines, (l) => match(l, TO_HTTPS))) > 0;
			let common = [];

			for (let f in fes) {
				let names = [];

				for (let r in filter([ f.cert, ...f.certs ], (r) => r))
					push(names, ...cert_names(ctx.model.certs?.[r]?.crt));

				f.table = conditions(ctx, f);
				f.raw_table = {};

				for (let n, c in f.table)
					f.raw_table[n] = { ...c, not: false };

				f.names = names;
				f.cert_hosts = f.by_cert ? filter(names, (x) => valid_domain(x)) : null;

				if (length(filter(f.lines, (l) => !match(l, TO_HTTPS))))
					push(common, `lines in the advanced settings of the frontend "${san_name(f.name)}"`);

				if (f.client_ca)
					push(common, 'client certificates');
			}

			let kind = fe.type == 'https' ? 'sni' : 'host';
			let rt = routes(ctx, fes, kind);

			push(common, ...rt.problems);

			if (rt.unnamed)
				ctx.skip(`${label}: its default server pool answers any host name; HAProxy Advanced needs names. Add a service for it.`);

			if (!length(rt.list))
				continue;

			if (rt.by_cert)
				ctx.approx(`${label}: its default server pool now answers only the names in its certificate.`);

			let listeners = emit_listeners(ctx, st, fe, redirect_line);

			if (redirect_line)
				push(redirects, { ...fe, addresses: filter(fe.addresses, (a) => !a.ssl) });

			for (let l in listeners)
				for (let r in rt.list)
					emit_service(ctx, st, fes, l, r, common);
		}

	// A redirect uses the addresses of the TLS listener it belongs to.
	for (let fe in redirects)
		for (let a in fe.addresses) {
			let l = listen_address(ctx, a);
			let t = l ? filter(st.listeners, (x) => x.tls && !x.redirect && x.family == l.family &&
				(l.token in x.tokens || l.token == '*' || '*' in x.tokens)) : [];

			for (let x in t) {
				x.redirect = a.port;
				ctx.conv(`HAProxy frontend "${san_name(fe.name)}" port ${a.port} -> redirect to HTTPS on listener ${x.id}.`);
			}
		}

	if (!st.enabled && !st.disabled) {
		splice(ctx.ops, start);
		ctx.skip('HAProxy: no service could be converted.');
		return;
	}

	for (let l in st.listeners)
		ctx.op('haproxy-advanced', 'section', l.id, 'listener', {
			address: l.tokens, family: l.family, port: l.port, tls: l.tls ? '1' : '0', redirect_port: l.redirect,
		});

	ctx.op('haproxy-advanced', 'section', 'global', 'global', {
		enabled: (h.enabled && st.enabled) ? '1' : '0', hardening: '1',
		maxconn: int_in(h.maxconn, 1, 1000000), log_level: LOG_LEVELS[h.log_level ?? ''],
	});
	// The package of HAProxy starts a sample configuration on ports of its own.
	push(ctx.ops, { config: 'service', op: 'service', name: 'haproxy', action: 'disable' });
	ctx.need(FEATURE);
	ctx.haproxy_certs = length(st.cert_names) > 0;

	// To renew the copied certificates.
	if (ctx.haproxy_certs)
		ctx.need('acme');

	if (!h.enabled)
		ctx.approx('HAProxy was disabled in the source and stays disabled.');
	else if (!st.enabled)
		ctx.approx('HAProxy Advanced itself is disabled, because no service is enabled yet. Enable it in its settings after you have checked the services.');

	if (st.logins)
		ctx.approx(`HAProxy: passwords are not imported. ${length(st.users) ? 'Set new passwords for ' + join(', ', uniq(st.users)) + ' and enable them' : 'Create the users'} under Services > HAProxy Advanced; until then nobody can log in.`);

	if (h.global_lines)
		ctx.skip(`HAProxy: ${h.global_lines} line(s) of the global advanced settings are not converted.`);

	for (let n in uniq(st.cert_names))
		ctx.approx(`HAProxy: the certificate "${n}" was copied, its renewal was not. Set up a new one in HAProxy Advanced (Let's Encrypt) before it expires.`);
};
