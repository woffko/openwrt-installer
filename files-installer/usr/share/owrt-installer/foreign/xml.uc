// Minimal, defensive XML parser for pfSense/OPNsense config.xml files.
//
// The input comes from removable media and is untrusted. The parser accepts
// elements, attributes, text, CDATA, comments, and processing instructions.
// It rejects DOCTYPE and entity declarations, unknown entities, mismatched
// tags, and documents that exceed the depth or element limits. It never
// expands external or custom entities.
//
// Result nodes: { name, attrs: { ... }, children: [ ... ], text: "..." }

'use strict';

const ENTITIES = { lt: '<', gt: '>', amp: '&', quot: '"', apos: "'" };

function fail(msg) {
	die(`XML: ${msg}`);
}

function decode_entities(s) {
	if (index(s, '&') < 0)
		return s;

	let parts = split(s, '&');
	let out = parts[0];

	for (let i = 1; i < length(parts); i++) {
		let p = parts[i];
		let semi = index(p, ';');

		if (semi < 1 || semi > 12)
			fail('malformed entity reference');

		let name = substr(p, 0, semi);
		let ch;

		if (match(name, /^#[xX][0-9A-Fa-f]{1,6}$/))
			ch = uchr(hex(substr(name, 2)));
		else if (match(name, /^#[0-9]{1,7}$/))
			ch = uchr(int(substr(name, 1)));
		else if (exists(ENTITIES, name))
			ch = ENTITIES[name];
		else
			fail(`unsupported entity &${name};`);

		if (ch == null)
			fail('invalid character reference');

		out += ch + substr(p, semi + 1);
	}

	return out;
}

// Position of the '>' that closes a tag, ignoring '>' inside quoted values.
function tag_end(seg) {
	let gt = index(seg, '>');

	if (gt < 0)
		return -1;

	let head = substr(seg, 0, gt);

	if (index(head, '"') < 0 && index(head, "'") < 0)
		return gt;

	let quote = null;

	for (let i = 0; i < length(seg); i++) {
		let c = substr(seg, i, 1);

		if (quote) {
			if (c == quote)
				quote = null;
		}
		else if (c == '"' || c == "'") {
			quote = c;
		}
		else if (c == '>') {
			return i;
		}
	}

	return -1;
}

function parse_attrs(s) {
	let attrs = {};

	if (trim(s) == '')
		return attrs;

	let found = match(s, /([A-Za-z_][A-Za-z0-9_.:-]*)[ \t\r\n]*=[ \t\r\n]*("[^"]*"|'[^']*')/g) ?? [];
	let rest = s;

	for (let m in found) {
		let value = substr(m[2], 1, length(m[2]) - 2);

		if (index(value, '<') >= 0)
			fail('invalid attribute value');

		attrs[m[1]] = decode_entities(value);
		rest = replace(rest, m[0], '', 1);
	}

	if (trim(rest) != '')
		fail('malformed attributes');

	return attrs;
}

export function parse(text, opts) {
	opts ??= {};

	let max_depth = opts.max_depth ?? 64;
	let max_nodes = opts.max_nodes ?? 200000;

	if (type(text) != 'string')
		fail('input is not text');

	if (substr(text, 0, 3) == '\xef\xbb\xbf')
		text = substr(text, 3);

	let segs = split(text, '<');
	let root = null;
	let done = false;
	let stack = [];
	let nodes = 0;

	function add_text(t) {
		if (t == '')
			return;

		if (!length(stack)) {
			if (trim(t) != '')
				fail('text outside the root element');

			return;
		}

		stack[-1].text += decode_entities(t);
	}

	if (trim(segs[0]) != '')
		fail('content before the root element');

	let n = length(segs);

	for (let i = 1; i < n; i++) {
		let seg = segs[i];

		if (substr(seg, 0, 8) == '![CDATA[') {
			let buf = substr(seg, 8);

			while (index(buf, ']]>') < 0) {
				if (++i >= n)
					fail('unterminated CDATA section');

				buf += '<' + segs[i];
			}

			if (!length(stack))
				fail('CDATA outside the root element');

			let end = index(buf, ']]>');

			stack[-1].text += substr(buf, 0, end);
			add_text(substr(buf, end + 3));
			continue;
		}

		if (substr(seg, 0, 3) == '!--') {
			let buf = substr(seg, 3);

			while (index(buf, '-->') < 0) {
				if (++i >= n)
					fail('unterminated comment');

				buf += '<' + segs[i];
			}

			add_text(substr(buf, index(buf, '-->') + 3));
			continue;
		}

		if (substr(seg, 0, 1) == '?') {
			let end = index(seg, '?>');

			if (end < 0)
				fail('unterminated processing instruction');

			add_text(substr(seg, end + 2));
			continue;
		}

		if (substr(seg, 0, 1) == '!')
			fail('DOCTYPE and entity declarations are not allowed');

		let gt = tag_end(seg);

		if (gt < 0)
			fail('unterminated tag');

		let tag = substr(seg, 0, gt);
		let tail = substr(seg, gt + 1);

		if (substr(tag, 0, 1) == '/') {
			let name = trim(substr(tag, 1));

			if (!length(stack) || stack[-1].name != name)
				fail(`unexpected closing tag </${name}>`);

			pop(stack);

			if (!length(stack))
				done = true;

			add_text(tail);
			continue;
		}

		if (done)
			fail('content after the root element');

		let selfclose = (substr(tag, -1) == '/');

		if (selfclose)
			tag = substr(tag, 0, length(tag) - 1);

		let m = match(tag, /^([A-Za-z_][A-Za-z0-9_.:-]*)([ \t\r\n].*)?$/);

		if (!m)
			fail('invalid element name');

		let node = { name: m[1], attrs: parse_attrs(m[2] ?? ''), children: [], text: '' };

		if (++nodes > max_nodes)
			fail('too many elements');

		if (length(stack) >= max_depth)
			fail('elements are nested too deeply');

		if (length(stack))
			push(stack[-1].children, node);
		else if (root)
			fail('more than one root element');
		else
			root = node;

		if (selfclose) {
			if (!length(stack))
				done = true;
		}
		else {
			push(stack, node);
		}

		add_text(tail);
	}

	if (length(stack))
		fail(`unclosed element <${stack[-1].name}>`);

	if (!root)
		fail('no root element');

	return root;
};

// Navigation helpers ------------------------------------------------------

export function kids(node, name) {
	return filter(node?.children ?? [], (c) => c.name == name);
};

export function kid(node, name) {
	for (let c in node?.children ?? [])
		if (c.name == name)
			return c;

	return null;
};

export function at(node, path) {
	let cur = node;

	for (let p in split(path, '/')) {
		cur = kid(cur, p);

		if (!cur)
			return null;
	}

	return cur;
};

export function all(node, path) {
	let parts = split(path, '/');
	let last = pop(parts);
	let parent = length(parts) ? at(node, join('/', parts)) : node;

	return parent ? kids(parent, last) : [];
};

// Trimmed text of the element at path (or of node itself), null if absent.
export function txt(node, path) {
	let n = (path != null) ? at(node, path) : node;

	return n ? trim(n.text) : null;
};

// Untrimmed text, for secrets that may legitimately contain spaces.
export function raw(node, path) {
	let n = (path != null) ? at(node, path) : node;

	return n ? n.text : null;
};

// pfSense uses element presence (<enable/>); OPNsense uses 1/0.
export function flag(node, path) {
	let n = at(node, path);

	if (!n)
		return false;

	let t = lc(trim(n.text));

	return !(t == '0' || t == 'no' || t == 'off' || t == 'false');
};
