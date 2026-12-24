// Block lists: pfBlockerNG and the Unbound block list of OPNsense become
// adblock (DNS) and banIP (addresses), both from the official feeds.
//
// The lists themselves are downloaded by the router. A source list is matched
// by its address to a feed that the OpenWrt package knows; lists without such
// a feed are reported.

'use strict';

import { at, all, txt, flag } from './xml.uc';
import { is_ipv4, is_ipv6, is_cidr4, is_cidr6, valid_domain, san_name } from './util.uc';
import { device_of } from './svc.uc';

const DNS_FEEDS = [
	[ /StevenBlack\/hosts/i, 'stevenblack' ],
	[ /adaway\.org/i, 'stevenblack', 'AdAway is a part of it' ],
	[ /pgl\.yoyo\.org/i, 'yoyo' ],
	[ /lists\.disconnect\.me/i, 'disconnect', 'its list of malicious advertising' ],
	[ /AdGuardSDNSFilter|adguardteam\.github\.io|filters\.adtidy\.org/i, 'adguard' ],
	[ /cname-trackers/i, 'adguard_tracking' ],
	[ /small\.oisd\.nl/i, 'oisd_small' ],
	[ /nsfw\.oisd\.nl/i, 'oisd_nsfw' ],
	[ /oisd\.nl/i, 'oisd_big' ],
	[ /hagezi\/dns-blocklists/i, 'hagezi', 'its "multi normal" list' ],
	[ /phishing\.army/i, 'phishing_army' ],
	[ /hole\.cert\.pl/i, 'certpl' ],
	[ /anti-?AD\/(master|main)|anti-ad\.net/i, 'anti_ad' ],
	[ /hblock\.molinero/i, 'hblock' ],
	[ /someonewhocares\.org/i, 'whocares' ],
	[ /WindowsSpyBlocker/i, 'winspy' ],
	[ /hosts\/static\/w3kbl/i, 'wally3k' ],
	[ /adblock-nocoin-list/i, 'bitcoin' ],
	[ /stopforumspam\.com/i, 'stopforumspam' ],
	[ /PiHoleBlocklist.*SmartTV/i, 'smarttv_tracking' ],
	[ /divested\.dev/i, 'divested' ],
];

const IP_FEEDS = [
	[ /feodotracker\.abuse\.ch/i, 'feodo' ],
	[ /cinsarmy\.com|cinsscore\.com/i, 'cinsscore' ],
	[ /emerging-Block-IPs/i, 'threat' ],
	[ /emergingthreats\.net.*compromised|et_compromised/i, 'etcompromised' ],
	[ /isc\.sans\.edu\/.*block|dshield\.org\/.*block/i, 'dshield' ],
	[ /spamhaus\.org\/drop/i, 'spamhaus' ],
	[ /greensnow\.co/i, 'greensnow' ],
	[ /binarydefense\.com|bds_atif/i, 'binarydefense' ],
	[ /blocklist\.de/i, 'debl' ],
	[ /firehol_level1/i, 'firehol1' ],
	[ /firehol_level2/i, 'firehol2' ],
	[ /firehol_level3/i, 'firehol3' ],
	[ /firehol_level4/i, 'firehol4' ],
	[ /stamparm\/ipsum/i, 'ipsum' ],
	[ /danger\.rulez\.sk/i, 'bruteforceblock' ],
	[ /blocklist-abuseipdb/i, 'abuseipdb' ],
	[ /myip\.ms/i, 'myip' ],
	[ /voipbl\.org/i, 'voip' ],
	[ /dan\.me\.uk\/torlist/i, 'tor' ],
	[ /threatview\.io/i, 'threatview' ],
	[ /ipthreat\.net/i, 'ipthreat' ],
	[ /sentinel\.turris\.cz/i, 'turris' ],
];

// For sources whose list settings are not in the configuration.
const DEFAULT_DNS = [ 'adguard', 'adguard_tracking', 'certpl' ];
const DEFAULT_IP = [ 'feodo', 'spamhaus', 'threat', 'dshield', 'etcompromised', 'cinsscore' ];

function decode(s) {
	let d = (s && match(s, /^[A-Za-z0-9+\/ \r\n]+={0,2}$/)) ? b64dec(replace(s, /[ \r\n]/g, '')) : null;

	return d ?? '';
}

// The entries of a list that a user typed: one per line, with comments.
function typed(s) {
	let out = [];

	for (let l in split(decode(s), /[\r\n]+/)) {
		let w = split(trim(replace(l, /#.*/, '')), /[ \t]+/)[0];

		if (w)
			push(out, w);
	}

	return out;
}

function rows_of(cfg) {
	return map(filter(all(cfg, 'row'), (r) => txt(r, 'url') && txt(r, 'state') != 'Disabled'),
		(r) => ({ url: txt(r, 'url'), name: txt(r, 'header') ?? '' }));
}

export function read(root, model) {
	let b = null;
	let main = at(root, 'installedpackages/pfblockerng/config');

	if (main) {
		if (flag(main, 'enable_cb')) {
			let dns = at(root, 'installedpackages/pfblockerngdnsblsettings/config');
			let ip = at(root, 'installedpackages/pfblockerngipsettings/config');

			b = { source: 'pfBlockerNG', dns: null, ip: null, geoip: false };

			if (dns && flag(dns, 'pfb_dnsbl')) {
				b.dns = { lists: [], deny: [], allow: typed(txt(dns, 'suppression')) };

				for (let c in all(root, 'installedpackages/pfblockerngdnsbl/config'))
					if (!(txt(c, 'action') in [ null, '', 'Disabled' ])) {
						push(b.dns.lists, ...rows_of(c));
						push(b.dns.deny, ...typed(txt(c, 'custom')));
					}
			}

			let ipl = { lists: [], deny: [], allow: typed(txt(ip, 'v4suppression')), other: 0 };

			for (let sect in [ 'pfblockernglistsv4', 'pfblockernglistsv6' ])
				for (let c in all(root, `installedpackages/${sect}/config`)) {
					let action = txt(c, 'action') ?? 'Disabled';

					if (match(action, /^Deny_/)) {
						let dir = { Deny_Inbound: 'in', Deny_Outbound: 'out' }[action] ?? 'inout';

						push(ipl.lists, ...map(rows_of(c), (r) => ({ ...r, dir })));
						push(ipl.deny, ...typed(txt(c, 'custom')));
					}
					else if (action != 'Disabled') {
						ipl.other++;
					}
				}

			if (length(ipl.lists) || length(ipl.deny) || ipl.other)
				b.ip = ipl;

			for (let area in [ 'topspammers', 'africa', 'antarctica', 'asia', 'europe', 'northamerica', 'oceania',
				'southamerica', 'proxyandsatellite' ]) {
				let c = at(root, `installedpackages/pfblockerng${area}/config`);

				if (c && !(txt(c, 'action') in [ null, '', 'Disabled' ]))
					b.geoip = true;
			}
		}
	}
	else if (model.product == 'pfsense') {
		// A backup without package settings still has the aliases that
		// pfBlockerNG created.
		let names = map(filter(all(root, 'aliases/alias'), (a) => match(txt(a, 'name') ?? '', /^pfB_/) &&
			match(txt(a, 'url') ?? '', /pfblockerng/)), (a) => txt(a, 'name'));

		if (length(names))
			b = {
				source: 'pfBlockerNG', unknown: true, geoip: false,
				dns: (length(filter(names, (n) => match(n, /^pfB_DNSBL/))) ||
					match(decode(txt(root, 'unbound/custom_options')), /pfb_dnsbl/)) ? { lists: [], deny: [], allow: [] } : null,
				ip: { lists: [], deny: [], allow: [], other: 0 },
			};
	}

	// OPNsense: one block list in older releases, several in newer ones.
	let ob = at(root, 'OPNsense/unboundplus/dnsbl');
	let nodes = (ob && at(ob, 'enabled')) ? [ ob ] : all(root, 'OPNsense/unboundplus/dnsbl/blocklist');

	for (let n in nodes) {
		if (!flag(n, 'enabled'))
			continue;

		b ??= { source: 'the Unbound block list', geoip: false, ip: null, dns: { lists: [], deny: [], allow: [] } };

		for (let u in split(txt(n, 'lists') ?? '', /[, \r\n]+/))
			if (u)
				push(b.dns.lists, { url: u, name: u });

		if (txt(n, 'type'))
			b.unknown = true;
	}

	model.blocklists = b;
};

// Map lists to feeds. Returns { feeds: { feed: dir }, notes, lost }.
function match_feeds(lists, table) {
	let res = { feeds: {}, notes: [], lost: [] };

	for (let l in lists) {
		let hit = filter(table, (t) => match(l.url, t[0]))[0];

		if (!hit) {
			push(res.lost, san_name(l.name) || 'unnamed list');
			continue;
		}

		let dir = l.dir ?? 'inout';

		if (hit[2] && !res.feeds[hit[1]])
			push(res.notes, `${san_name(l.name)} -> ${hit[1]} (${hit[2]})`);

		res.feeds[hit[1]] = (res.feeds[hit[1]] ?? dir) == dir ? dir : 'inout';
	}

	return res;
}

function write_list(ctx, path, entries) {
	if (length(entries))
		push(ctx.ops, {
			config: 'file', op: 'file', path, content: join('\n', entries) + '\n', mode: '0644', append: true,
		});
}

function domains(list) {
	return filter(map(list, (d) => replace(lc(d), /^\.+/, '')), (d) => valid_domain(d) && index(d, '.') > 0);
}

function addresses(list) {
	return filter(list, (a) => is_ipv4(a) || is_cidr4(a) || is_ipv6(a) || is_cidr6(a));
}

function emit_dns(ctx, b) {
	if (!(ctx.dns_backend in [ 'unbound', 'dnsmasq' ])) {
		ctx.skip(`${b.source}: DNS block lists need the DNS server of the router, which is not used.`);
		return;
	}

	let m = match_feeds(b.dns.lists, DNS_FEEDS);
	let feeds = sort(keys(m.feeds));
	let defaults = !length(feeds);

	if (defaults)
		feeds = DEFAULT_DNS;

	ctx.need('adblock');
	ctx.op('adblock', 'section', 'global', 'adblock', {
		adb_enabled: '1', adb_dns: ctx.dns_backend, adb_feed: feeds,
		adb_stb_feed: ('stevenblack' in feeds) ? [ 'hosts' ] : null,
		adb_hag_feed: ('hagezi' in feeds) ? [ 'wildcard/multi-onlydomains.txt' ] : null,
	});
	write_list(ctx, '/etc/adblock/adblock.allowlist', domains(b.dns.allow));
	write_list(ctx, '/etc/adblock/adblock.blocklist', domains(b.dns.deny));

	let msg = `${b.source}: DNS blocking -> adblock with ${defaults ? 'its default lists ' : ''}${join(', ', feeds)}`;

	if (defaults || length(m.notes))
		ctx.approx(`${msg}${length(m.notes) ? '; ' + join('; ', m.notes) : ''}.`);
	else
		ctx.conv(`${msg}.`);

	if (length(m.lost))
		ctx.skip(`${b.source}: adblock has no feed for the DNS list(s) ${join(', ', m.lost)}. Select others under Services > Adblock.`);
}

function emit_ip(ctx, b) {
	let uplinks = filter(ctx.uplinks, (k) => device_of(ctx, k));

	if (!length(uplinks)) {
		ctx.skip(`${b.source}: address block lists need an uplink; none was converted.`);
		return;
	}

	let m = match_feeds(b.ip.lists, IP_FEEDS);
	let feeds = sort(keys(m.feeds));
	let defaults = !length(feeds) && !length(b.ip.deny);

	if (defaults && !b.unknown && !length(b.ip.lists)) {
		ctx.skip(`${b.source}: the address lists only create aliases or permit traffic; they are not converted.`);
		return;
	}

	if (defaults)
		feeds = DEFAULT_IP;

	let by_dir = (d) => {
		let l = filter(feeds, (f) => m.feeds[f] == d);

		return length(l) ? l : null;
	};

	ctx.need('banip');
	ctx.op('banip', 'section', 'global', 'banip', {
		ban_enabled: '1', ban_autodetect: '0', ban_protov4: '1',
		ban_ifv4: uplinks, ban_dev: map(uplinks, (k) => device_of(ctx, k)), ban_trigger: uplinks,
		ban_feed: length(feeds) ? feeds : null,
		ban_feedin: by_dir('in'), ban_feedout: by_dir('out'), ban_feedinout: by_dir('inout'),
	});
	write_list(ctx, '/etc/banip/banip.allowlist', addresses(b.ip.allow));
	write_list(ctx, '/etc/banip/banip.blocklist', addresses(b.ip.deny));
	ctx.ip_blocklists = true;
	ctx.ip_feeds = length(feeds) > 0;

	let msg = `${b.source}: address blocking -> banIP on ${join(', ', uplinks)} with ${defaults ? 'the lists ' : ''}${join(', ', feeds) || 'your own list'}`;

	if (defaults)
		ctx.approx(`${msg}.`);
	else
		ctx.conv(`${msg}.`);

	if (length(m.lost))
		ctx.skip(`${b.source}: banIP has no feed for the address list(s) ${join(', ', m.lost)}. Select others under Services > banIP.`);

	if (b.ip.other)
		ctx.skip(`${b.source}: ${b.ip.other} address list(s) that create aliases or permit traffic are not converted.`);
}

// Neither package repeats a download that failed because the uplink was not up
// yet: both count the empty result as loaded. pfBlockerNG also updated its
// lists on a schedule, which these packages leave to cron.
function emit_updates(ctx) {
	let checks = [];
	let jobs = [];

	if (ctx.needed.adblock) {
		push(checks, '\t\treload_if_empty adblock adblock.global.adb_enabled /tmp/adblock-backup/adb_list.');
		push(jobs, '17 4 * * * /etc/init.d/adblock reload');
	}

	if (ctx.needed.banip && ctx.ip_feeds) {
		push(checks, '\t\treload_if_empty banip banip.global.ban_enabled /tmp/banIP-backup/banIP.');
		push(jobs, '47 4 * * * /etc/init.d/banip reload');
	}

	let uplinks = filter(ctx.uplinks, (k) => match(k, /^[A-Za-z0-9_]+$/));

	if (!length(checks) || !length(uplinks))
		return;

	push(ctx.ops, { config: 'file', op: 'file', path: '/etc/crontabs/root', mode: '0600', append: true,
		content: join('\n', jobs) + '\n' });
	push(ctx.ops, { config: 'file', op: 'file', path: '/etc/hotplug.d/iface/90-owrt-foreign-blocklists', mode: '0755',
		content: join('\n', [
			'#!/bin/sh',
			'# Added by the pfSense/OPNsense configuration import. adblock and banIP do',
			'# not repeat a download that failed because the uplink came up late. Load',
			'# the lists again after an uplink comes up if there is none yet.',
			'[ "$ACTION" = ifup ] || exit 0',
			`case " ${join(' ', uplinks)} " in`,
			'	*" $INTERFACE "*) ;;',
			'	*) exit 0 ;;',
			'esac',
			'',
			'# SERVICE UCI-OPTION PREFIX: a loaded list leaves a file PREFIX*.gz.',
			'reload_if_empty() {',
			'	/etc/init.d/"$1" enabled || return 0',
			'	[ "$(uci -q get "$2")" = 1 ] || return 0',
			'	for list in "$3"*.gz; do',
			'		[ -e "$list" ] && return 0',
			'	done',
			'	empty=1',
			'	/etc/init.d/"$1" reload',
			'}',
			'',
			'(',
			'	exec 9> /var/lock/owrt-foreign-blocklists.lock',
			'	flock -n 9 || exit 0',
			'	tries=0',
			'	while [ "$tries" -lt 5 ]; do',
			'		sleep 60',
			'		empty=0',
			...checks,
			'		[ "$empty" = 1 ] || exit 0',
			'		tries=$((tries + 1))',
			'	done',
			') < /dev/null > /dev/null 2>&1 &',
			'exit 0',
			'',
		]) });
	ctx.conv('The block lists are updated every night, and after an uplink comes up if none could be loaded before.');
}

export function emit(ctx) {
	let b = ctx.model.blocklists;

	if (!b)
		return;

	if (b.unknown)
		ctx.approx(`${b.source}: the configuration does not say which lists were used; check the selection under Services > Adblock and banIP.`);

	if (b.dns)
		emit_dns(ctx, b);

	if (b.ip)
		emit_ip(ctx, b);

	emit_updates(ctx);

	if (b.geoip)
		ctx.skip(`${b.source}: blocking by country is not converted; banIP has the feed "country" for it.`);
};
