// Shared helpers for the foreign configuration converter.

'use strict';

export function is_ipv4(s) {
	return type(s) == 'string' && match(s, /^[0-9]{1,3}(\.[0-9]{1,3}){3}$/) &&
		length(filter(iptoarr(s) ?? [], (o) => o <= 255)) == 4;
};

export function is_ipv6(s) {
	return type(s) == 'string' && index(s, ':') >= 0 && iptoarr(s) != null;
};

export function is_cidr4(s) {
	let m = match(s ?? '', /^([0-9.]+)\/([0-9]{1,2})$/);

	return m != null && is_ipv4(m[1]) && int(m[2]) <= 32;
};

export function is_cidr6(s) {
	let m = match(s ?? '', /^([0-9A-Fa-f:.]+)\/([0-9]{1,3})$/);

	return m != null && is_ipv6(m[1]) && int(m[2]) <= 128;
};

export function ip2int(s) {
	let a = iptoarr(s);

	return ((a[0] * 256 + a[1]) * 256 + a[2]) * 256 + a[3];
};

export function int2ip(n) {
	return arrtoip([ (n >> 24) & 255, (n >> 16) & 255, (n >> 8) & 255, n & 255 ]);
};

export function prefix_mask(prefix) {
	prefix = int(prefix);

	return prefix <= 0 ? 0 : ((0xffffffff << (32 - prefix)) & 0xffffffff);
};

export function netmask(prefix) {
	return int2ip(prefix_mask(prefix));
};

export function network_of(ip, prefix) {
	return ip2int(ip) & prefix_mask(prefix);
};

export function in_subnet(ip, net_ip, prefix) {
	return is_ipv4(ip) && is_ipv4(net_ip) &&
		network_of(ip, prefix) == network_of(net_ip, prefix);
};

export function valid_prefix(p, max) {
	return p != null && match(p, /^[0-9]{1,3}$/) && int(p) >= 0 && int(p) <= max;
};

export function nonempty(s) {
	return (s != null && s != '') ? s : null;
};

export function words(s) {
	return filter(split(s ?? '', /[ ,;\t\r\n]+/), (w) => w != '');
};

// Decode base64 only when the result is printable text; otherwise keep it.
export function b64_or_plain(s) {
	if (s == null || s == '')
		return s;

	let d = match(s, /^[A-Za-z0-9+\/]+={0,2}$/) ? b64dec(s) : null;

	if (d != null && length(d) > 0 && match(d, /^[ -~]+$/))
		return d;

	return s;
};

// Decode a base64 PEM block (certificates, keys). Returns null unless the
// result looks like PEM.
export function pem(s) {
	s = replace(s ?? '', /[ \t\r\n]+/g, '');

	if (!match(s, /^[A-Za-z0-9+\/]+={0,2}$/))
		return null;

	let d = b64dec(s);

	return (d && match(d, /^-----BEGIN [A-Z0-9 ]+-----/)) ? d : null;
};

export function san_name(s, max) {
	s = replace(s ?? '', /[^A-Za-z0-9 ._:\/()+-]/g, '');

	return substr(trim(s), 0, max ?? 64);
};

export function valid_hostname(s) {
	return s != null && match(s, /^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$/);
};

export function valid_domain(s) {
	return s != null && length(s) <= 253 &&
		match(s, /^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)*[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$/);
};

export function port_ok(p) {
	return p != null && match(p, /^[0-9]{1,5}(-[0-9]{1,5})?$/);
};

// "8000:8080" (pfSense) or "8000-8080" -> "8000-8080"
export function norm_port(p) {
	p = replace(trim(p ?? ''), ':', '-');

	return port_ok(p) ? p : null;
};

export function has_control(s) {
	return match(s ?? '', /[[:cntrl:]]/) != null;
};

// Validation for values written to third-party configurations (mwan3, Kea,
// strongSwan, and others), several of which pass values unchecked into
// generated rule sets.

// An identifier of [A-Za-z0-9_] that starts with a letter, at most `max`
// characters; '' when nothing usable is left.
export function ident(s, max) {
	s = replace(s ?? '', /[^A-Za-z0-9_]+/g, '_');
	s = replace(s, /^[^A-Za-z]+/, '');
	s = replace(s, /_+$/, '');

	return substr(s, 0, max ?? 15);
};

// A unique identifier: `base` shortened to `max` with a numeric suffix when
// it is already in `used` (an object used as a set, updated here).
export function unique_ident(base, max, used, fallback) {
	max ??= 15;

	let id = ident(base, max) || ident(fallback ?? 'item', max);

	for (let n = 2; used[id]; n++) {
		let suffix = `_${n}`;

		id = substr(ident(base, max) || ident(fallback ?? 'item', max), 0, max - length(suffix)) + suffix;
	}

	used[id] = true;

	return id;
};

// An integer within [lo, hi], or null.
export function int_in(v, lo, hi) {
	if (type(v) == 'int')
		v = `${v}`;

	if (!match(v ?? '', /^[0-9]{1,9}$/))
		return null;

	let n = int(v);

	return (n >= lo && n <= hi) ? n : null;
};

// "80 443 8000-8080" (or with commas, or pfSense "8000:8080") -> a normalized
// space-separated list of ports and ranges, or null when any part is invalid.
export function port_list(s) {
	let out = [];

	for (let p in words(s)) {
		let m = match(replace(p, ':', '-'), /^([0-9]{1,5})(-([0-9]{1,5}))?$/);

		if (!m || int(m[1]) < 1 || int(m[1]) > 65535)
			return null;

		if (m[3] != null && (int(m[3]) < int(m[1]) || int(m[3]) > 65535))
			return null;

		push(out, m[3] != null ? `${m[1]}-${m[3]}` : m[1]);
	}

	return length(out) ? join(' ', out) : null;
};

// An IPv4/IPv6 address or CIDR of the requested family ('ipv4', 'ipv6', or
// null for either), or null.
export function addr_or_cidr(s, family) {
	let v4 = is_ipv4(s) || is_cidr4(s);
	let v6 = is_ipv6(s) || is_cidr6(s);

	if (family == 'ipv4')
		return v4 ? s : null;

	if (family == 'ipv6')
		return v6 ? s : null;

	return (v4 || v6) ? s : null;
};
