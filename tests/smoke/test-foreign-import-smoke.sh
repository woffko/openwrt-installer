#!/bin/sh
# shellcheck disable=SC2016 # Inline sh -c scripts and ${port:...} placeholders are literal.

# pfSense/OPNsense configuration import: parser, adapters, interface mapping,
# UCI translation, first-boot applier, and installer integration.

set -eu

PROJECT_DIR="$(CDPATH='' cd -- "$(dirname "$0")/../.." && pwd)"
INSTALLER="$PROJECT_DIR/files-installer/usr/sbin/owrt-install"
UI_LIB="$PROJECT_DIR/files-installer/usr/libexec/owrt-installer-ui"
IMPORT_LIB="$PROJECT_DIR/files-installer/usr/libexec/owrt-installer-config-import"
FOREIGN_LIB="$PROJECT_DIR/files-installer/usr/libexec/owrt-installer-foreign-import"
FOREIGN_DIR="$PROJECT_DIR/files-installer/usr/share/owrt-installer/foreign"
FIXTURES="$PROJECT_DIR/tests/fixtures/foreign"
BUILD_DIR="${BUILD_DIR:-$PROJECT_DIR/build}"
UCODE="$BUILD_DIR/host-tools/ucode/bin/ucode-host"
UCI_BIN="$BUILD_DIR/host-tools/ucode/bin/uci"
TMPDIR="${TMPDIR:-/tmp}"

fail() {
	printf 'ERROR: %s\n' "$*" >&2
	exit 1
}

assert_contains() {
	grep -F -- "$2" "$1" >/dev/null 2>&1 || {
		printf '%s\n' "--- $1 ---" >&2
		sed -n '1,120p' "$1" >&2 || true
		fail "Expected $1 to contain: $2"
	}
}

assert_not_contains() {
	if grep -F -- "$2" "$1" >/dev/null 2>&1; then
		printf '%s\n' "--- $1 ---" >&2
		sed -n '1,120p' "$1" >&2 || true
		fail "Expected $1 not to contain: $2"
	fi
}

uci_show() {
	LD_LIBRARY_PATH="$BUILD_DIR/host-tools/ucode/lib" "$UCI_BIN" -c "$1" show "$2"
}

convert() {
	"$UCODE" -S -- "$FOREIGN_DIR/convert.uc" "$@"
}

# The mixed-a lab inventory (OpenWrt 25.12.5 on QEMU, see fixtures README).
write_inventory() {
	awk -F'|' '{ print $1 "|" $2 "|" $2 "|" $3 "|/sys/devices/" $6 "|" $5 "|1" }' \
		"$FIXTURES/openwrt-25.12.5-mixed-a-sysfs-nics.txt" > "$1"
}

write_zoneinfo() {
	printf '%s\n' '// Test subset of the LuCI zoneinfo table.' 'export default {' \
		"	'Europe/Kyiv': 'EET-2EEST,M3.5.0/3,M10.5.0/4'," "	'UTC': 'UTC0'," '};' > "$1"
}

run_parser_smoke() {
	parser_dir="$1/parser"
	mkdir -p "$parser_dir"
	cat > "$parser_dir/parser.uc" <<EOF
import { parse, txt, raw } from '$FOREIGN_DIR/xml.uc';
let ok = parse('<?xml version="1.0"?><!-- c --><pfsense a="1>2"><x>t&amp;&#x41;&#66;<![CDATA[<raw&>]]></x><y/></pfsense>');
print(ok.name, ' ', ok.attrs.a, ' ', raw(ok, 'x'), ' ', txt(ok, 'y'), '\n');
for (let bad in [ '<!DOCTYPE x [<!ENTITY a "b">]><x/>', '<x>&ent;</x>', '<x><y></x>', '<x/><y/>',
                  'text<x/>', '<x>', '<x a="1" b></x>', '<1x/>' ]) {
	try { parse(bad); print('ACCEPTED ', bad, '\n'); }
	catch (e) { print('rejected: ', e.message, '\n'); }
}
let deep = '';
for (let i = 0; i < 80; i++) deep = '<d>' + deep + '</d>';
try { parse(deep); print('ACCEPTED deep\n'); } catch (e) { print('rejected: ', e.message, '\n'); }
EOF
	"$UCODE" -S -- "$parser_dir/parser.uc" > "$parser_dir/run.out" 2>&1 || fail "Parser smoke failed"
	assert_contains "$parser_dir/run.out" 'pfsense 1>2 t&AB<raw&> '
	assert_not_contains "$parser_dir/run.out" 'ACCEPTED'
	assert_contains "$parser_dir/run.out" 'DOCTYPE and entity declarations are not allowed'
	assert_contains "$parser_dir/run.out" 'unsupported entity &ent;'
	assert_contains "$parser_dir/run.out" 'nested too deeply'
}

run_detect_smoke() {
	detect_dir="$1/detect"
	mkdir -p "$detect_dir"
	convert detect "$FIXTURES/pfsense-2.7.2-mixed-a.xml" > "$detect_dir/pfsense.out"
	assert_contains "$detect_dir/pfsense.out" 'pfsense|23.3|fw-lab'
	convert detect "$FIXTURES/opnsense-26.7-mixed-a.xml" > "$detect_dir/opnsense.out"
	assert_contains "$detect_dir/opnsense.out" 'opnsense|unknown|fw-lab'

	printf '%s\n' '---- BEGIN config.xml ----' 'Version: OPNsense 26.7' 'U2FsdGVkX1+abc=' \
		'---- END config.xml ----' > "$detect_dir/encrypted.xml"
	set +e
	convert detect "$detect_dir/encrypted.xml" > /dev/null 2> "$detect_dir/encrypted.err"
	status=$?
	printf '<?xml version="1.0"?>\n<opnsense-like><x/></opnsense-like>\n' > "$detect_dir/other.xml"
	convert detect "$detect_dir/other.xml" > /dev/null 2> "$detect_dir/other.err"
	other_status=$?
	printf '<pfsense><system>\n' > "$detect_dir/broken.xml"
	convert detect "$detect_dir/broken.xml" > /dev/null 2> "$detect_dir/broken.err"
	broken_status=$?
	set -e
	[ "$status" -eq 3 ] || fail "Encrypted backup returned $status"
	assert_contains "$detect_dir/encrypted.err" 'encrypted'
	[ "$other_status" -eq 3 ] || fail "Unknown XML root returned $other_status"
	assert_contains "$detect_dir/other.err" 'expected <pfsense> or <opnsense>'
	[ "$broken_status" -eq 2 ] || fail "Malformed XML returned $broken_status"
}

check_mixed_a_mapping() {
	mapping_file="$1"
	assert_contains "$mapping_file" 'igb0|wan|eth2|52:54:00:0d:00:01|igb|inferred|'
	assert_contains "$mapping_file" 'igb1|lan,opt5|eth3|52:54:00:0d:00:02|igb|inferred|'
	# em0/em1 are the depth-first PCI order case: em0 is behind root port 00:10.1.
	assert_contains "$mapping_file" 'em0|opt1|eth4|52:54:00:0d:00:03|e1000e|inferred|'
	assert_contains "$mapping_file" 'vtnet0|opt2|eth0|52:54:00:0d:00:04|virtio_net|inferred|'
	assert_contains "$mapping_file" 'vmx0|opt4|eth1|52:54:00:0d:00:06|vmxnet3|inferred|'
}

# Rules that pfSense users write for guest networks ("everything except the
# LAN"), block rules that cannot be converted, and an unusual host name.
run_negated_rule_smoke() {
	neg_dir="$1/negated"
	mkdir -p "$neg_dir"
	python3 -I - "$FIXTURES/pfsense-2.7.2-mixed-a.xml" "$neg_dir/config.xml" <<'EOF'
import sys

text = open(sys.argv[1]).read()


def rule(name, kind, source, destination, family="inet", extra=""):
    return (f"<rule><type>{kind}</type><ipprotocol>{family}</ipprotocol><descr>{name}</descr>"
            f"<interface>opt5</interface><source>{source}</source>"
            f"<destination>{destination}</destination>{extra}</rule>")


net = "<network>opt5</network>"
rules = "".join([
    rule("not lan", "pass", net, "<network>lan</network><not></not>", "inet46"),
    rule("not list", "pass", net, "<address>PRIVATE</address><not></not>"),
    rule("not firewall", "pass", net, "<network>(self)</network><not></not>"),
    rule("not one", "pass", net, "<address>192.0.2.9</address><not></not>"),
    rule("spoofed", "block", net + "<not></not>", "<any></any>"),
    rule("digit", "pass", net, "<address>1c_server</address>"),
    rule("feed", "block", "<any></any>", "<address>FEED</address>"),
    rule("feed off", "block", "<any></any>", "<address>FEED</address>", extra="<disabled></disabled>"),
])
aliases = ("<alias><name>PRIVATE</name><type>network</type><address>10.0.0.0/8 192.168.0.0/16</address></alias>"
           "<alias><name>1c_server</name><type>host</type><address>192.0.2.20</address></alias>"
           "<alias><name>FEED</name><type>urltable</type><url>https://example.com/feed</url></alias>")
forward = ("<rule><source><any></any></source><destination><address>10.10.10.9</address></destination>"
           "<ipprotocol>inet</ipprotocol><protocol>any</protocol><target>192.168.1.50</target>"
           "<interface>opt5</interface><descr>whole address</descr></rule>"
           "<rule><source><any></any></source><destination><network>lanip</network><not></not><port>53</port></destination>"
           "<ipprotocol>inet</ipprotocol><protocol>udp</protocol><target>192.168.1.50</target><local-port>53</local-port>"
           "<interface>lan</interface><descr>dns redirect</descr></rule>")
assert "<filter>" in text and "<nat>" in text and "</aliases>" in text
text = text.replace("<filter>", "<filter>" + rules, 1).replace("<nat>", "<nat>" + forward, 1)
text = text.replace("</aliases>", aliases + "</aliases>", 1)
start = text.index("<hostname>") + len("<hostname>")
text = text[:start] + "fw_primary" + text[text.index("</hostname>"):]
open(sys.argv[2], "w").write(text)
EOF
	convert analyze --config "$neg_dir/config.xml" --inventory "$1/inventory.txt" --out "$neg_dir/out" ||
		fail "Negated rule conversion failed"
	assert_contains "$neg_dir/out/summary.txt" 'blocks_lost=1'
	assert_contains "$neg_dir/out/report.txt" 'Rule "feed" on opt5 (blocks traffic): alias FEED is of an unsupported type.'
	assert_contains "$neg_dir/out/report.txt" '1 rule(s) that block traffic could not be converted'
	assert_contains "$neg_dir/out/report.txt" 'Hostname fw_primary is not valid on OpenWrt; fw-primary is used.'
	python3 -I - "$neg_dir/out/plan.json" <<'EOF' || fail "Negated rules were converted wrongly"
import json
import sys

ops = json.load(open(sys.argv[1]))["ops"]
rules = [o["values"] for o in ops if o["config"] == "firewall" and o.get("type") == "rule"]
redirects = {o["values"]["name"]: o["values"] for o in ops if o.get("type") == "redirect"}


def parts(name):
    found = [r for r in rules if r["name"] == name]
    return ([r for r in found if r.get("dest")], [r for r in found if not r.get("dest")])


def check(condition, what):
    if not condition:
        raise SystemExit(what)


fwd, inp = parts("not lan")
check(len(fwd) == len(inp) == 1, "not lan: one rule each for forwarding and input")
check(all(r["dest_ip"] == ["!192.168.1.0/24"] and r["family"] == "ipv4" for r in fwd + inp), "not lan: subnet")
check(fwd[0]["dest"] == "*", "not lan: destination zone")
fwd, inp = parts("not list")
check([r["ipset"] for r in fwd + inp] == ["!PRIVATE dest"] * 2, "not list: address set")
check(not any("dest_ip" in r for r in fwd + inp), "not list: no plain addresses")
# "Not this firewall" must never open the router itself.
fwd, inp = parts("not firewall")
check(len(fwd) == 1 and not inp, "not firewall: forwarding only")
fwd, inp = parts("not one")
check(len(fwd) == len(inp) == 1 and inp[0]["dest_ip"] == ["!192.0.2.9"], "not one: input")
fwd, inp = parts("digit")
check(fwd and fwd[0].get("ipset") == "a_1c_server dest", "alias name with a leading digit")
sets = [o["values"] for o in ops if o.get("type") == "ipset"]
check(any(s["name"] == "a_1c_server" and s["entry"] == ["192.0.2.20"] for s in sets), "set name")
fwd, inp = parts("spoofed")
check(fwd and inp and all(r["src_ip"] == ["!10.10.10.0/24"] and r["target"] == "DROP" for r in fwd + inp), "spoofed")
whole = redirects["whole address"]
check(whole["proto"] == "all" and whole["src_dip"] == "10.10.10.9", "whole address")
check(not whole.get("src_dport") and not whole.get("dest_port"), "whole address: ports")
check(redirects["dns redirect"]["src_dip"] == "!192.168.1.1", "dns redirect")
EOF
}

# pfBlockerNG becomes adblock and banIP.
run_blocklist_smoke() {
	bl_dir="$1/blocklists"
	mkdir -p "$bl_dir"
	python3 -I - "$FIXTURES/pfsense-2.7.2-mixed-a.xml" "$bl_dir" <<'EOF'
import base64
import sys

text = open(sys.argv[1]).read()


def b64(s):
    return base64.b64encode(s.encode()).decode()


def rows(*items):
    return "".join(f"<row><format>auto</format><state>{state}</state><url>{url}</url><header>{name}</header></row>"
                   for name, url, state in items)


settings = (
    "<package><name>pfBlockerNG</name></package>"
    "<pfblockerng><config><enable_cb>on</enable_cb></config></pfblockerng>"
    "<pfblockerngdnsblsettings><config><pfb_dnsbl>on</pfb_dnsbl><suppression>"
    + b64(".allowed.example # typed\r\nwww.ok.example\r\nbad;name\r\n") + "</suppression></config></pfblockerngdnsblsettings>"
    "<pfblockerngipsettings><config><v4suppression>" + b64("192.0.2.7/32\r\n") + "</v4suppression></config></pfblockerngipsettings>"
    "<pfblockerngdnsbl><config><aliasname>Ads</aliasname><action>unbound</action>"
    + rows(("SB", "https://raw.githubusercontent.com/StevenBlack/hosts/master/hosts", "Enabled"),
           ("Yo", "https://pgl.yoyo.org/adservers/serverlist.php", "Enabled"),
           ("Gone", "https://hosts-file.net/ad_servers.txt", "Enabled"),
           ("Off", "https://small.oisd.nl/", "Disabled"))
    + "<custom>" + b64("tracker.example\r\n") + "</custom></config>"
    "<config><aliasname>Idle</aliasname><action>Disabled</action>"
    + rows(("Army", "https://phishing.army/list.txt", "Enabled")) + "</config></pfblockerngdnsbl>"
    "<pfblockernglistsv4><config><aliasname>PRI1</aliasname><action>Deny_Outbound</action>"
    + rows(("Drop", "https://www.spamhaus.org/drop/drop.txt", "Enabled"),
           ("Talos", "https://talosintelligence.com/documents/ip-blacklist", "Enabled")) + "</config>"
    "<config><aliasname>In</aliasname><action>Deny_Inbound</action>"
    + rows(("Cins", "https://cinsarmy.com/list/ci-badguys.txt", "Enabled")) + "</config></pfblockernglistsv4>")
alias = ("<alias><name>pfB_PRI1_v4</name><type>urltable</type>"
         "<url>https://127.0.0.1:443/pfblockerng/pfblockerng.php?pfb=pfB_PRI1_v4</url></alias>")
rule = ("<rule><type>reject</type><interface>lan</interface><ipprotocol>inet</ipprotocol><descr>pfB_PRI1_v4 auto rule</descr>"
        "<source><any></any></source><destination><address>pfB_PRI1_v4</address></destination></rule>")
text = text.replace("</aliases>", alias + "</aliases>", 1).replace("<filter>", "<filter>" + rule, 1)
# A backup without package settings.
open(sys.argv[2] + "/plain.xml", "w").write(text)
if "<installedpackages>" in text:
    text = text.replace("<installedpackages>", "<installedpackages>" + settings, 1)
else:
    text = text.replace("</pfsense>", "<installedpackages>" + settings + "</installedpackages></pfsense>", 1)
open(sys.argv[2] + "/full.xml", "w").write(text)
EOF
	for bl_case in full plain; do
		convert analyze --config "$bl_dir/$bl_case.xml" --inventory "$1/inventory.txt" --out "$bl_dir/$bl_case" ||
			fail "Block list conversion failed ($bl_case)"
		assert_contains "$bl_dir/$bl_case/packages.txt" 'required|banip'
		assert_contains "$bl_dir/$bl_case/summary.txt" 'blocks_lost=0'
		assert_contains "$bl_dir/$bl_case/report.txt" '1 rule(s) of pfBlockerNG are replaced by banIP.'
	done
	assert_contains "$bl_dir/full/packages.txt" 'required|adblock'
	assert_contains "$bl_dir/full/report.txt" 'adblock has no feed for the DNS list(s) Gone.'
	assert_contains "$bl_dir/full/report.txt" 'banIP has no feed for the address list(s) Talos.'
	assert_contains "$bl_dir/full/report.txt" 'pfBlockerNG: settings converted'
	assert_contains "$bl_dir/plain/report.txt" 'the configuration does not say which lists were used'
	python3 -I - "$bl_dir/full/plan.json" "$bl_dir/plain/plan.json" "$bl_dir/hotplug" <<'EOF' || fail "Block lists were converted wrongly"
import json
import sys


def load(path):
    ops = json.load(open(path))["ops"]
    conf = {o["config"]: o["values"] for o in ops if o["config"] in ("adblock", "banip")}
    return conf, {o["path"]: o["content"] for o in ops if o["config"] == "file"}


conf, files = load(sys.argv[1])
assert conf["adblock"]["adb_enabled"] == "1" and conf["adblock"]["adb_feed"] == ["stevenblack", "yoyo"], conf
assert conf["adblock"]["adb_stb_feed"] == ["hosts"], conf
ban = conf["banip"]
assert ban["ban_feed"] == ["cinsscore", "spamhaus"] and ban["ban_feedin"] == ["cinsscore"], ban
assert ban["ban_feedout"] == ["spamhaus"] and "ban_feedinout" not in ban, ban
assert ban["ban_autodetect"] == "0" and len(ban["ban_ifv4"]) == len(ban["ban_dev"]) > 0, ban
assert files["/etc/adblock/adblock.allowlist"] == "allowed.example\nwww.ok.example\n", files
assert files["/etc/adblock/adblock.blocklist"] == "tracker.example\n", files
assert files["/etc/banip/banip.allowlist"] == "192.0.2.7/32\n", files
assert files["/etc/crontabs/root"].splitlines() == ["17 4 * * * /etc/init.d/adblock reload",
                                                    "47 4 * * * /etc/init.d/banip reload"], files
open(sys.argv[3], "w").write(files["/etc/hotplug.d/iface/90-owrt-foreign-blocklists"])
conf, files = load(sys.argv[2])
assert "adblock" not in conf and "feodo" in conf["banip"]["ban_feed"], conf
assert files["/etc/crontabs/root"] == "47 4 * * * /etc/init.d/banip reload\n", files
EOF
	run_blocklist_hotplug_smoke "$bl_dir/hotplug" "$bl_dir/hotplug-run"
}

# The lists are loaded again after an uplink comes up only while there are none.
run_blocklist_hotplug_smoke() {
	bh_dir="$2"
	mkdir -p "$bh_dir/bin"
	sed -e "s|/tmp/|$bh_dir/|g" -e "s|/etc/init.d/|$bh_dir/bin/|g" -e "s|/var/lock/|$bh_dir/|g" "$1" > "$bh_dir/hotplug"
	mkdir -p "$bh_dir/adblock-backup" "$bh_dir/banIP-backup"
	: > "$bh_dir/banIP-backup/banIP.feodo.v4.gz"
	# The second download of adblock succeeds.
	cat > "$bh_dir/bin/adblock" <<EOF
#!/bin/sh
[ "\$1" = reload ] || exit 0
echo adblock >> "$bh_dir/reloads"
[ "\$(grep -c adblock "$bh_dir/reloads")" -lt 2 ] || : > "$bh_dir/adblock-backup/adb_list.yoyo.gz"
EOF
	printf '#!/bin/sh\n[ "$1" = reload ] || exit 0\necho banip >> "%s/reloads"\n' "$bh_dir" > "$bh_dir/bin/banip"
	printf '#!/bin/sh\necho 1\n' > "$bh_dir/bin/uci"
	printf '#!/bin/sh\necho sleep >> "%s/sleeps"\n' "$bh_dir" > "$bh_dir/bin/sleep"
	chmod +x "$bh_dir/bin/adblock" "$bh_dir/bin/banip" "$bh_dir/bin/uci" "$bh_dir/bin/sleep"
	: > "$bh_dir/reloads"
	: > "$bh_dir/sleeps"

	PATH="$bh_dir/bin:$PATH" ACTION=ifdown INTERFACE=wan sh "$bh_dir/hotplug"
	PATH="$bh_dir/bin:$PATH" ACTION=ifup INTERFACE=lan sh "$bh_dir/hotplug"
	sleep 0.5
	[ ! -s "$bh_dir/sleeps" ] || fail "The block list script must act only when an uplink comes up"

	PATH="$bh_dir/bin:$PATH" ACTION=ifup INTERFACE=wan sh "$bh_dir/hotplug"
	bh_wait=0
	while [ "$(wc -l < "$bh_dir/sleeps")" -lt 3 ] && [ "$bh_wait" -lt 100 ]; do
		sleep 0.1
		bh_wait=$((bh_wait + 1))
	done
	sleep 0.5
	[ "$(tr '\n' ' ' < "$bh_dir/reloads")" = 'adblock adblock ' ] ||
		fail "The block list script must load a missing list again until it is there"
	[ "$(wc -l < "$bh_dir/sleeps")" -eq 3 ] || fail "The block list script must stop once the lists are there"
}

# The HAProxy package of pfSense becomes HAProxy Advanced. What it lets through
# must never be more than before, so the order and the kind of rules matter.
run_haproxy_smoke() {
	ha_dir="$1/haproxy"
	mkdir -p "$ha_dir"
	openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout "$ha_dir/key.pem" \
		-out "$ha_dir/crt.pem" -days 2 -subj /CN=cert.example.com \
		-addext 'subjectAltName=DNS:cert.example.com,DNS:*.wild.example.com' >/dev/null 2>&1 ||
		fail "openssl could not create a test certificate"
	python3 -I - "$FIXTURES/pfsense-2.7.2-mixed-a.xml" "$ha_dir" <<'EOF'
import base64
import sys
from xml.sax.saxutils import escape

text = open(sys.argv[1]).read()
out = sys.argv[2]


def b64(value):
    return base64.b64encode(value.encode()).decode()


def tags(**values):
    return "".join(f"<{k.replace('__', '-')}>{v if v.startswith('<') else escape(v)}</{k.replace('__', '-')}>"
                   for k, v in values.items())


def acl(name, expression, value, negate=False):
    return "<item>" + tags(name=name, expression=expression, value=value, **({"not": "yes"} if negate else {})) + "</item>"


def act(action, cond="", **fields):
    extra = "".join(f"<{action}{k}>{escape(v)}</{action}{k}>" for k, v in fields.items())
    return f"<item><action>{action}</action><acl>{escape(cond)}</acl>{extra}</item>"


def frontend(name, addresses, acls="", actions="", pool="", kind="http", advanced="", **more):
    addr = "".join("<item>" + tags(extaddr=a, extaddr_port=p, extaddr_ssl="yes" if s else "") + "</item>" for a, p, s in addresses)
    return ("<item>" + tags(name=name, status="active", type=kind, ssloffloadcert="hacert", backend_serverpool=pool,
                            forwardfor="yes", advanced=b64(advanced), **more)
            + f"<a_extaddr>{addr}</a_extaddr><ha_acls>{acls}</ha_acls><a_actionitems>{actions}</a_actionitems></item>")


def pool(name, servers, **more):
    items = "".join("<item>" + tags(name=n, address=a, port=p, status=s, ssl=tls) + "</item>" for n, a, p, s, tls in servers)
    return "<item>" + tags(name=name, **{"check_type": "none", **more}) + f"<ha_servers>{items}</ha_servers></item>"


nas = frontend(
    "nas", [("wan_ipv4", "443", True), ("lan_ipv4", "443", True), ("wan_ipv4", "80", False)],
    acl("name", "host_matches", "nas.example.com") + acl("inside", "source_ip", "192.168.1.0/24")
    + acl("admin", "path_starts_with", "/admin/") + acl("share", "path_starts_with", "/s/")
    + acl("share", "path_starts_with", "/t/") + acl("odd", "path_regex", "^/x[0-9]") + acl("ok", "custom", "http_auth(Staff)"),
    act("http-request_allow", "inside") + act("http-request_deny", "!name") + act("http-request_allow", "odd")
    + act("http-request_deny", "!inside admin", deny_status="404") + act("http-request_allow", "share")
    + act("http-request_auth", realm="realm NAS unless ok"),
    "pool one", advanced="redirect scheme https if !{ ssl_fc }\n")
apps = frontend(
    "apps", [("opt2_ipv4", "8443", True)],
    acl("h1", "host_matches", "one.example.com uno.example.com") + acl("h2", "host_matches", "two.example.com")
    + acl("bad", "path_regex", "/secret") + acl("office", "source_ip", "198.51.100.0/24"),
    act("use_backend", "h1", backend="pool one") + act("use_backend", "h2", backend="pool two")
    + act("http-request_deny", "h2 bad") + act("http-request_deny", "h1 !office"), "pool two")
passthrough = frontend(
    "pass", [("opt4_ipv4", "443", True)], acl("sni", "ssl_sni_matches", "raw.example.com") + acl("office", "source_ip", "198.51.100.7"),
    act("tcp-request_content_reject", "!office") + act("use_backend", "sni", backend="pool raw"), kind="https")
plain = frontend("tcp", [("wan_ipv4", "2525", False)], pool="pool two", kind="tcp")
pools = (pool("pool one", [("a", "192.168.1.50", "443", "active", "yes"), ("b", "192.168.1.51", "8080", "backup", "")],
              balance="leastconn", check_type="HTTP", httpcheck_method="GET", monitor_uri="/health", strict_transport_security="600")
         + pool("pool two", [("c", "192.168.1.52", "80", "active", "")])
         + pool("pool raw", [("d", "192.168.1.53", "443", "active", "")]))
users = "userlist Staff\nuser anna password $5$abc$SECRETHASH\nuser bert insecure-password SECRETWORD\n"
settings = ("<haproxy><enable></enable><maxconn>1000</maxconn><advanced>" + b64(users) + "</advanced>"
            f"<ha_backends>{nas}{apps}{passthrough}{plain}</ha_backends><ha_pools>{pools}</ha_pools></haproxy>"
            "<package><name>haproxy</name></package>")
cert = ("<cert><refid>hacert</refid><descr>web cert</descr><crt>" + b64(open(out + "/crt.pem").read())
        + "</crt><prv>" + b64(open(out + "/key.pem").read()) + "</prv></cert>")
if "<installedpackages>" in text:
    text = text.replace("<installedpackages>", "<installedpackages>" + settings, 1)
else:
    text = text.replace("</pfsense>", "<installedpackages>" + settings + "</installedpackages></pfsense>", 1)
text = text.replace("</pfsense>", cert + "</pfsense>", 1)
start = text.index("<webgui>")
default = text[:start] + "<webgui><protocol>https</protocol></webgui>" + text[text.index("</webgui>") + 9:]
moved = text[:start] + "<webgui><protocol>https</protocol><port>8883</port></webgui>" + text[text.index("</webgui>") + 9:]
open(out + "/default.xml", "w").write(default)
open(out + "/moved.xml", "w").write(moved)
EOF
	for ha_case in default moved declined; do
		ha_file="$ha_case"
		set --
		if [ "$ha_case" = declined ]; then
			ha_file=default
			set -- --unofficial no
		fi
		convert analyze --config "$ha_dir/$ha_file.xml" --inventory "$conv_dir/inventory.txt" --out "$ha_dir/$ha_case" "$@" ||
			fail "HAProxy conversion failed ($ha_case)"
		! grep -q 'SECRETHASH\|SECRETWORD' "$ha_dir/$ha_case/plan.json" "$ha_dir/$ha_case/report.txt" ||
			fail "HAProxy passwords must not be imported"
	done
	assert_contains "$ha_dir/default/packages.txt" 'external|haproxy-advanced'
	assert_contains "$ha_dir/default/packages.txt" 'required|haproxy'
	assert_contains "$ha_dir/default/packages.txt" 'required|luci-app-acme'
	assert_contains "$ha_dir/default/report.txt" 'haproxy: settings converted'
	assert_contains "$ha_dir/default/report.txt" 'port 8443: two.example.com -> HAProxy Advanced service two_example_com. It is disabled, because this has no equivalent: a deny rule.'
	assert_contains "$ha_dir/default/report.txt" 'HAProxy frontend "tcp": plain TCP is not supported'
	assert_contains "$ha_dir/default/report.txt" 'Set new passwords for anna, bert'
	assert_contains "$ha_dir/default/report.txt" 'port 443 belongs to the reverse proxy of the source; LuCI uses https port'
	assert_contains "$ha_dir/moved/report.txt" 'Web interface: LuCI uses https port 8883, as in the source.'
	assert_contains "$ha_dir/declined/report.txt" 'HAProxy is not converted: it needs HAProxy Advanced'
	python3 -I - "$ha_dir" <<'EOF' || fail "HAProxy was converted wrongly"
import json
import sys


def ops(case):
    return json.load(open(f"{sys.argv[1]}/{case}/plan.json"))["ops"]


def check(condition, what):
    if not condition:
        raise SystemExit(what)


def ports(case):
    gui = next(o["values"] for o in ops(case) if o["config"] == "uhttpd")
    lock = next(o["values"]["dest_port"] for o in ops(case) if (o.get("values") or {}).get("name") == "Anti-lockout")
    return gui["listen_http"], gui["listen_https"], lock


plan = [o for o in ops("default") if o["config"] == "haproxy-advanced"]
named = {o["name"]: o["values"] for o in plan if o["op"] == "section"}
rules = {}
for o in plan:
    if o.get("type") == "rule":
        rules.setdefault(o["values"]["service"], []).append(o["values"])
nas = named["nas_example_com"]
check(nas["enabled"] == "1" and nas["hostname"] == ["nas.example.com"] and nas["hsts_max_age"] == "600", nas)
got = [(r["action"], r.get("source"), r.get("path"), r.get("deny_status"), r.get("auth_group")) for r in rules["nas_example_com"]]
check(got == [
    ("allow", ["192.168.1.0/24"], None, None, None),
    ("deny", None, ["/admin/"], "404", None),
    ("allow", None, ["/s/", "/t/"], None, None),
    ("auth", None, None, None, "Staff"),
], got)
check([int(r["order"]) for r in rules["nas_example_com"]] == [10, 20, 30, 40], "order")
listener = named[nas["listener"]]
check(listener["address"] == ["wan", "lan"] and listener["port"] == "443" and listener["redirect_port"] == "80", listener)
check(not any(v.get("port") == "80" for v in named.values()), "port 80 is only a redirect")
# "Deny unless the office" is the last rule: let the office in, deny the rest.
check(named["one_example_com"]["enabled"] == "1", "one: enabled")
got = [(r["action"], r.get("source")) for r in rules["one_example_com"]]
check(got == [("allow", ["198.51.100.0/24"]), ("deny", None)], got)
check(named["two_example_com"]["enabled"] == "0", "two: an unknown restriction disables the service")
raw = named["raw_example_com"]
check(raw["mode"] == "passthrough" and raw["trusted_network"] == ["198.51.100.7"] and raw["enabled"] == "1", raw)
users = [o["values"] for o in plan if o.get("type") == "user"]
check(len(users) == 2 and all(u["enabled"] == "0" and "password_hash" not in u for u in users), users)
servers = {o["values"]["name"]: o["values"] for o in plan if o.get("type") == "server"}
check(servers["a"]["tls"] == "1" and servers["b"]["backup"] == "1" and "tls" not in servers["d"], servers)
pem = next(o for o in ops("default") if o.get("path") == nas["certificate"])
check(pem["mode"] == "0600" and pem["content"].count("-----BEGIN") == 2, "certificate file")
check(any(o.get("name") == "haproxy" and o.get("action") == "disable" for o in ops("default")), "sample service")

# LuCI must never answer on a port of the proxy, whether it is converted or not.
for case, tls in (("default", 10443), ("declined", 10443), ("moved", 8883)):
    http, https, lock = ports(case)
    check(not http and https == [f"0.0.0.0:{tls}", f"[::]:{tls}"] and lock == f"22 {tls}", (case, http, https, lock))
check(not any(o["config"] == "haproxy-advanced" for o in ops("declined")), "declined")
EOF

	# The other settings of the web server, such as its certificate, stay.
	for ha_case in default moved; do
		ha_root="$ha_dir/$ha_case-root"
		mkdir -p "$ha_root/etc/config" "$ha_dir/$ha_case-save" "$ha_dir/$ha_case-state"
		cp "$FIXTURES/openwrt-defaults/"* "$ha_root/etc/config/"
		cp "$ha_dir/$ha_case/plan.json" "$ha_dir/$ha_case-state/"
		# shellcheck disable=SC2046 # One MAC per field.
		write_sysfs "$ha_dir/$ha_case-sys" $(cut -d'|' -f2 "$FIXTURES/openwrt-25.12.5-mixed-a-sysfs-nics.txt")
		"$UCODE" -S -- "$FOREIGN_DIR/apply.uc" "$ha_dir/$ha_case-state/plan.json" --confdir "$ha_root/etc/config" \
			--savedir "$ha_dir/$ha_case-save" --sysfs "$ha_dir/$ha_case-sys" --root "$ha_root" \
			> "$ha_dir/$ha_case.out" 2>&1 || fail "The HAProxy plan could not be applied"
		uci_show "$ha_root/etc/config" uhttpd > "$ha_dir/$ha_case-uhttpd.out"
		assert_contains "$ha_dir/$ha_case-uhttpd.out" "uhttpd.main.cert='/etc/uhttpd.crt'"
		assert_contains "$ha_dir/$ha_case-uhttpd.out" "uhttpd.main.home='/www'"
		assert_contains "$ha_dir/$ha_case-uhttpd.out" "uhttpd.defaults=cert"
		assert_not_contains "$ha_dir/$ha_case-uhttpd.out" "uhttpd.main.listen_http="
		[ "$(stat -c %a "$ha_root/etc/haproxy-advanced/certs/web_cert.pem")" = 600 ] ||
			fail "The HAProxy certificate must be readable by root only"
		assert_contains "$ha_root/etc/sysupgrade.conf" /etc/haproxy-advanced/certs
	done
	assert_contains "$ha_dir/default-uhttpd.out" "uhttpd.main.listen_https='0.0.0.0:10443' '[::]:10443'"
	assert_contains "$ha_dir/moved-uhttpd.out" "uhttpd.main.listen_https='0.0.0.0:8883' '[::]:8883'"
}

run_convert_smoke() {
	conv_dir="$1/convert"
	mkdir -p "$conv_dir"
	write_inventory "$conv_dir/inventory.txt"
	write_zoneinfo "$conv_dir/zoneinfo.uc"

	for product in pfsense-2.7.2 opnsense-26.7; do
		out="$conv_dir/$product"
		# Both sources resolve with Unbound; these checks cover the dnsmasq choice.
		convert analyze --config "$FIXTURES/$product-mixed-a.xml" --inventory "$conv_dir/inventory.txt" \
			--out "$out" --zoneinfo "$conv_dir/zoneinfo.uc" --sha256 abc --source "$product.xml" --dns dnsmasq ||
			fail "Conversion failed for $product"
		check_mixed_a_mapping "$out/mapping.txt"
		assert_contains "$out/summary.txt" 'mapping_level=inferred'
		assert_contains "$out/summary.txt" 'ports_unresolved=0'
		assert_contains "$out/interfaces.txt" 'wan|WAN|igb0|dhcp|DHCP|1'
		assert_contains "$out/interfaces.txt" 'lan|LAN|igb1|static|192.168.1.1/24|0'
		assert_contains "$out/interfaces.txt" 'opt1|PPPOE|em0|pppoe|PPPoE|1'
		assert_contains "$out/interfaces.txt" 'opt5|IOT|igb1|static|10.10.10.1/24|0'
		assert_contains "$out/report.txt" 'VLAN 10 on igb1'
		assert_contains "$out/report.txt" 'Port forward "web to nas" wan tcp/8080 -> 192.168.1.50:80.'
		assert_contains "$out/report.txt" 'DNS domain override corp.example -> 10.99.0.53.'
		assert_contains "$out/report.txt" 'Time zone Europe/Kyiv.'
		assert_contains "$out/report.txt" 'The root password is not imported'
		# The PPPoE password is base64 in config.xml and must be decoded once.
		assert_contains "$out/plan.json" '"password": "lab-secret-1"'
		assert_contains "$out/plan.json" '"name": "${port:igb1}.10"'
		assert_not_contains "$out/report.txt" 'lab-secret-1'
	done
	assert_contains "$conv_dir/opnsense-26.7/mapping.txt" 'em1|opt3|eth5|52:54:00:0d:00:05|e1000|inferred|'
	assert_contains "$conv_dir/pfsense-2.7.2/report.txt" 'OPT3 "OPT3" (em1): disabled in the source configuration.'

	# Manual override, exclusion, and duplicate detection.
	convert analyze --config "$FIXTURES/pfsense-2.7.2-mixed-a.xml" --inventory "$conv_dir/inventory.txt" \
		--out "$conv_dir/override" --map igb0=52:54:00:0d:00:05 --map vmx0=none ||
		fail "Override conversion failed"
	assert_contains "$conv_dir/override/mapping.txt" 'igb0|wan|eth5|52:54:00:0d:00:05|e1000|manual|'
	assert_contains "$conv_dir/override/mapping.txt" 'vmx0|opt4||||excluded|'
	assert_contains "$conv_dir/override/summary.txt" 'mapping_level=manual'
	assert_contains "$conv_dir/override/report.txt" 'port vmx0 was excluded by the user'
	convert analyze --config "$FIXTURES/pfsense-2.7.2-mixed-a.xml" --inventory "$conv_dir/inventory.txt" \
		--out "$conv_dir/duplicate" --map igb0=eth3 || fail "Duplicate conversion failed"
	assert_contains "$conv_dir/duplicate/summary.txt" 'errors=1'
	assert_contains "$conv_dir/duplicate/mapping.txt" '|unresolved|'

	run_negated_rule_smoke "$conv_dir"
	run_blocklist_smoke "$conv_dir"
	run_haproxy_smoke "$conv_dir"

	# Hostile device names and PPPoE credentials are skipped, not passed through.
	sed -e 's#<if>vtnet0</if>#<if>vtnet0;reboot</if>#' \
		-e 's|<username><!\[CDATA\[lab-user\]\]></username>|<username>lab\&#10;user</username>|' \
		"$FIXTURES/pfsense-2.7.2-mixed-a.xml" > "$conv_dir/hostile.xml"
	convert analyze --config "$conv_dir/hostile.xml" --inventory "$conv_dir/inventory.txt" \
		--out "$conv_dir/hostile" || fail "Hostile conversion failed"
	assert_contains "$conv_dir/hostile/report.txt" 'Interface opt2 uses an invalid device name and was skipped.'
	assert_contains "$conv_dir/hostile/report.txt" 'PPPoE credentials contain control characters.'
	assert_not_contains "$conv_dir/hostile/plan.json" 'reboot'
	assert_not_contains "$conv_dir/hostile/plan.json" '"proto": "pppoe"'

	# Different hardware: no igb devices at all.
	grep -v '|igb|' "$conv_dir/inventory.txt" > "$conv_dir/no-igb.txt"
	convert analyze --config "$FIXTURES/pfsense-2.7.2-mixed-a.xml" --inventory "$conv_dir/no-igb.txt" \
		--out "$conv_dir/no-igb" || fail "Unmapped conversion failed"
	assert_contains "$conv_dir/no-igb/summary.txt" 'ports_unresolved=2'
	assert_contains "$conv_dir/no-igb/mapping.txt" 'igb0|wan||||unresolved|0|no igb device at this position'
	assert_contains "$conv_dir/no-igb/report.txt" 'port igb0 is not mapped to a network device'
}

write_sysfs() {
	sysfs_root="$1"
	shift
	sysfs_index=0
	for sysfs_mac in "$@"; do
		mkdir -p "$sysfs_root/eth$sysfs_index"
		printf '%s\n' "$sysfs_mac" > "$sysfs_root/eth$sysfs_index/address"
		sysfs_index=$((sysfs_index + 1))
	done
	mkdir -p "$sysfs_root/lo" "$sysfs_root/br-lan"
	printf '00:00:00:00:00:00\n' > "$sysfs_root/lo/address"
	printf '52:54:00:0d:00:02\n' > "$sysfs_root/br-lan/address"
}

run_apply_smoke() {
	apply_dir="$1/apply"
	mkdir -p "$apply_dir/conf" "$apply_dir/save" "$apply_dir/state"
	cp "$FIXTURES/openwrt-defaults/network" "$FIXTURES/openwrt-defaults/dhcp" \
		"$FIXTURES/openwrt-defaults/firewall" "$FIXTURES/openwrt-defaults/system" "$apply_dir/conf/"
	cp "$1/convert/pfsense-2.7.2/plan.json" "$apply_dir/state/"
	# Linux names differ from the ones the live installer saw.
	write_sysfs "$apply_dir/sys" 52:54:00:0d:00:02 52:54:00:0d:00:01 52:54:00:0d:00:04 \
		52:54:00:0d:00:03 52:54:00:0d:00:06 52:54:00:0d:00:05
	"$UCODE" -S -- "$FOREIGN_DIR/apply.uc" "$apply_dir/state/plan.json" --confdir "$apply_dir/conf" \
		--savedir "$apply_dir/save" --sysfs "$apply_dir/sys" > "$apply_dir/run.out" 2>&1 ||
		fail "Applier failed"
	assert_contains "$apply_dir/run.out" 'port igb1 52:54:00:0d:00:02 eth0 (installer saw eth3)'
	[ -f "$apply_dir/state/applied" ] || fail "Applier did not write the applied marker"

	uci_show "$apply_dir/conf" network > "$apply_dir/network.out"
	assert_contains "$apply_dir/network.out" "network.br_lan.ports='eth0'"
	assert_contains "$apply_dir/network.out" "network.wan.device='eth1'"
	assert_contains "$apply_dir/network.out" "network.wan6.device='eth1'"
	assert_contains "$apply_dir/network.out" "network.opt1.device='eth3'"
	assert_contains "$apply_dir/network.out" "network.opt1.proto='pppoe'"
	assert_contains "$apply_dir/network.out" "network.opt1.metric='10'"
	assert_contains "$apply_dir/network.out" "network.opt5.device='eth0.10'"
	assert_contains "$apply_dir/network.out" ".vid='10'"
	assert_contains "$apply_dir/network.out" ".gateway='172.16.20.254'"
	assert_contains "$apply_dir/network.out" "network.loopback.device='lo'"
	assert_contains "$apply_dir/network.out" "network.globals.ula_prefix="
	assert_not_contains "$apply_dir/network.out" "list ports 'eth0'"
	[ "$(grep -c "name='br-lan'" "$apply_dir/network.out")" = "1" ] ||
		fail "Applied network must contain exactly one br-lan device"

	uci_show "$apply_dir/conf" dhcp > "$apply_dir/dhcp.out"
	assert_contains "$apply_dir/dhcp.out" "dhcp.opt5.start='100'"
	assert_contains "$apply_dir/dhcp.out" "dhcp.opt5.limit='51'"
	assert_contains "$apply_dir/dhcp.out" "dhcp.wan.ignore='1'"
	assert_contains "$apply_dir/dhcp.out" ".name='printer.lab.example'"
	assert_contains "$apply_dir/dhcp.out" "'/corp.example/10.99.0.53' '1.1.1.1'"
	assert_contains "$apply_dir/dhcp.out" ".mac='52:54:00:aa:bb:01'"
	assert_contains "$apply_dir/dhcp.out" "dhcp.@dnsmasq[0].rebind_protection='1'"

	uci_show "$apply_dir/conf" firewall > "$apply_dir/firewall.out"
	assert_contains "$apply_dir/firewall.out" ".src_dport='8080'"
	assert_contains "$apply_dir/firewall.out" ".dest='lan'"
	assert_contains "$apply_dir/firewall.out" ".name='Allow-DHCP-Renew-wan'"
	assert_contains "$apply_dir/firewall.out" ".name='Allow-DHCP-opt5'"
	[ "$(grep -c "=zone$" "$apply_dir/firewall.out")" = "6" ] || fail "Expected six firewall zones"

	uci_show "$apply_dir/conf" system > "$apply_dir/system.out"
	assert_contains "$apply_dir/system.out" "hostname='fw-lab'"
	assert_contains "$apply_dir/system.out" "zonename='Europe/Kyiv'"
	assert_contains "$apply_dir/system.out" "system.ntp.server='0.pool.ntp.org' '1.pool.ntp.org'"

	# A missing port leaves the default configuration untouched.
	rescue_dir="$1/apply-rescue"
	mkdir -p "$rescue_dir/conf" "$rescue_dir/save" "$rescue_dir/state"
	cp "$FIXTURES/openwrt-defaults/network" "$FIXTURES/openwrt-defaults/dhcp" \
		"$FIXTURES/openwrt-defaults/firewall" "$FIXTURES/openwrt-defaults/system" "$rescue_dir/conf/"
	cp "$1/convert/pfsense-2.7.2/plan.json" "$rescue_dir/state/"
	write_sysfs "$rescue_dir/sys" 52:54:00:0d:00:02 52:54:00:0d:00:01
	"$UCODE" -S -- "$FOREIGN_DIR/apply.uc" "$rescue_dir/state/plan.json" --confdir "$rescue_dir/conf" \
		--savedir "$rescue_dir/save" --sysfs "$rescue_dir/sys" > "$rescue_dir/run.out" 2>&1 ||
		fail "Applier rescue path failed"
	assert_contains "$rescue_dir/state/failed" 'was not found on this system'
	[ ! -e "$rescue_dir/state/applied" ] || fail "Rescue path must not write the applied marker"
	for config in network dhcp firewall system; do
		cmp -s "$rescue_dir/conf/$config" "$FIXTURES/openwrt-defaults/$config" ||
			fail "Rescue path changed $config"
	done
}

# installer_env WORKDIR COMMAND [ARGS...]
installer_env() {
	installer_env_dir="$1"
	shift
	env OWRT_INSTALL_TEST_SOURCE_ONLY=1 OWRT_IMPORT_TEST_MODE=1 \
		OWRT_IMPORT_TEST_MEM_AVAILABLE=1073741824 OWRT_UI_MODE=line TERM=dumb \
		OWRT_FOREIGN_UCODE="$UCODE" OWRT_FOREIGN_LIB_DIR="$FOREIGN_DIR" \
		OWRT_FOREIGN_ZONEINFO="$installer_env_dir/zoneinfo.uc" \
		OWRT_FOREIGN_TEST_INVENTORY="$installer_env_dir/inventory.txt" \
		TMPDIR="$installer_env_dir" UI_LIB="$UI_LIB" CONFIG_IMPORT_LIB="$IMPORT_LIB" \
		FOREIGN_IMPORT_LIB="$FOREIGN_LIB" "$@"
}

run_cli_smoke() {
	cli_dir="$1/cli"
	mkdir -p "$cli_dir"
	cli_case=0
	while IFS='|' read -r cli_args cli_expected; do
		cli_case=$((cli_case + 1))
		# shellcheck disable=SC2086 # Intentional word splitting of test arguments.
		if OWRT_UI_MODE=line TERM=dumb TMPDIR="$cli_dir" sh "$INSTALLER" $cli_args \
			> "$cli_dir/out.$cli_case" 2>&1; then
			fail "Installer accepted invalid arguments: $cli_args"
		fi
		assert_contains "$cli_dir/out.$cli_case" "$cli_expected"
	done <<EOF
--import-foreign /x.xml|--import-foreign requires --target
--nic-map igb0=eth0|--nic-map requires --import-foreign
--accept-inferred-mapping|--accept-inferred-mapping requires --import-foreign
--target /dev/sda --import-foreign /x.xml --nic-map BAD|Invalid --nic-map value: BAD
--target /dev/sda --import-foreign /x.xml --config-backup /b.tar.gz|--import-foreign cannot be combined with --config-backup
--target /dev/sda --import-foreign /x.xml --lan-mac 52:54:00:00:00:01 --wan-mac 52:54:00:00:00:02|use --nic-map instead of --lan-mac/--wan-mac
--import-foreign-disk|--import-foreign-disk requires --target
--target /dev/sda --import-foreign-disk /dev/sda3 --import-foreign /x.xml|--import-foreign-disk cannot be combined with --import-foreign
--target /dev/sda --import-foreign-disk /tmp/x|Invalid --import-foreign-disk device: /tmp/x
--target /dev/sda --import-foreign-disk --import-foreign-password-file /p|--import-foreign-password-file applies to --import-foreign files only
--target /dev/sda --import-foreign-disk --config-backup /b.tar.gz|--import-foreign cannot be combined with --config-backup
--import-foreign-password-file /p|--import-foreign-password-file requires --import-foreign
EOF
	OWRT_UI_MODE=line TERM=dumb TMPDIR="$cli_dir" sh "$INSTALLER" --help > "$cli_dir/help" 2>&1 ||
		fail "Installer --help failed"
	assert_contains "$cli_dir/help" '--import-foreign'
	assert_contains "$cli_dir/help" '--import-foreign-disk [DEVICE]'
	assert_contains "$cli_dir/help" '--import-foreign-password-file'
}

run_installer_smoke() {
	inst_dir="$1/installer"
	mkdir -p "$inst_dir/usb/backup" "$inst_dir/root/usr/bin" "$inst_dir/root/usr/lib/ucode" "$inst_dir/root/etc"
	write_inventory "$inst_dir/inventory.txt"
	write_zoneinfo "$inst_dir/zoneinfo.uc"
	cp "$FIXTURES/opnsense-26.7-mixed-a.xml" "$inst_dir/usb/backup/config-fw-lab.xml"
	printf '<?xml version="1.0"?>\n<other/>\n' > "$inst_dir/usb/backup/unrelated.xml"
	touch "$inst_dir/root/usr/bin/ucode" "$inst_dir/root/usr/lib/ucode/uci.so"
	chmod 0755 "$inst_dir/root/usr/bin/ucode"

	# Non-interactive preparation without --accept-inferred-mapping is refused.
	installer_env "$inst_dir" sh -eu -c '
		. "$1"
		INSTALL_LOG="$2/install.log"
		FOREIGN_SOURCE_REQUEST="$3"
		if foreign_import_prepare_requested; then exit 1; fi
		printf "%s\n" "$FOREIGN_ERROR"
		FOREIGN_ACCEPT_INFERRED=1
		foreign_import_prepare_requested
		INSTALL_MODE=foreign
		NETWORK_SOURCE=foreign
		foreign_import_summary_lines
		foreign_import_apply_to_target "$2/root"
		cleanup
	' sh "$INSTALLER" "$inst_dir" "$FIXTURES/pfsense-2.7.2-mixed-a.xml" < /dev/null > "$inst_dir/requested.out" 2>&1 ||
		fail "Requested foreign import smoke failed"
	assert_contains "$inst_dir/requested.out" 'Inferred mapping needs --accept-inferred-mapping or --nic-map for every port'
	assert_contains "$inst_dir/requested.out" 'Source config: pfSense (schema 23.3), host fw-lab'
	assert_contains "$inst_dir/requested.out" 'Port igb0 [wan]: eth2 52:54:00:0d:00:01 (inferred'
	assert_contains "$inst_dir/requested.out" 'Interface opt5 (IOT): static 10.10.10.1/24 via igb1'
	for installed in plan.json report.txt mapping.txt interfaces.txt source-config.xml apply.uc; do
		[ -f "$inst_dir/root/etc/owrt-installer/foreign/$installed" ] || fail "Missing installed $installed"
		[ "$(stat -c %a "$inst_dir/root/etc/owrt-installer/foreign/$installed")" = "600" ] ||
			fail "Installed $installed must be private"
	done
	[ "$(stat -c %a "$inst_dir/root/etc/owrt-installer/foreign")" = "700" ] || fail "Foreign state dir must be 0700"
	[ "$(stat -c %a "$inst_dir/root/etc/uci-defaults/97-owrt-foreign-import")" = "755" ] ||
		fail "First-boot hook must be executable"
	if find "$inst_dir" -maxdepth 1 -name 'owrt-foreign.*' -print | grep . >/dev/null 2>&1; then
		fail "Cleanup left a foreign import workspace"
	fi

	# Interactive USB selection and mapping review in line mode: select the
	# configuration and swap em0/em1. Moving em0 to eth5 first leaves em1
	# unmapped (conflict), which hides Continue until em1 is moved to eth4.
	printf '%s\n' "/dev/test-usb1|vfat|16777216|TEST-USB|$inst_dir/usb" > "$inst_dir/partitions.list"
	printf '%s\n' 1 1 6 2 5 7 > "$inst_dir/answers"
	installer_env "$inst_dir" env OWRT_IMPORT_TEST_PARTITIONS_FILE="$inst_dir/partitions.list" sh -eu -c '
		. "$1"
		INSTALL_LOG="$2/install.log"
		TARGET=/dev/test-target
		prepare_interactive_foreign_import
		printf "mode=%s network=%s level=%s skip=%s\n" "$INSTALL_MODE" "$NETWORK_SOURCE" \
			"$FOREIGN_MAPPING_LEVEL" "$SKIP_NETWORK"
		cat "$FOREIGN_WORKDIR/out/mapping.txt"
		cleanup
	' sh "$INSTALLER" "$inst_dir" < "$inst_dir/answers" > "$inst_dir/interactive.out" 2>&1 ||
		{ sed -n '1,200p' "$inst_dir/interactive.out" >&2; fail "Interactive foreign import smoke failed"; }
	assert_contains "$inst_dir/interactive.out" 'config-fw-lab.xml [/dev/test-usb1 vfat TEST-USB]'
	assert_not_contains "$inst_dir/interactive.out" 'unrelated.xml'
	assert_contains "$inst_dir/interactive.out" 'mode=foreign network=foreign level=manual skip=1'
	assert_contains "$inst_dir/interactive.out" '[2] em1 [opt3] -> NOT MAPPED'
	assert_contains "$inst_dir/interactive.out" 'em0|opt1|eth5|52:54:00:0d:00:05|e1000|manual|'
	assert_contains "$inst_dir/interactive.out" 'em1|opt3|eth4|52:54:00:0d:00:03|e1000e|manual|'

	# The installer's own OWRT_CONFIG partition is listed first.
	mkdir -p "$inst_dir/owrt-config/foreign-config"
	cp "$FIXTURES/pfsense-2.7.2-mixed-a.xml" "$inst_dir/owrt-config/foreign-config/config.xml"
	printf '%s\n' "/dev/test-usb1|vfat|16777216|TEST-USB|$inst_dir/usb" \
		"/dev/test-usb3|vfat|41943040|OWRT_CONFIG|$inst_dir/owrt-config" > "$inst_dir/partitions2.list"
	installer_env "$inst_dir" env OWRT_IMPORT_TEST_PARTITIONS_FILE="$inst_dir/partitions2.list" sh -eu -c '
		. "$1"
		foreign_import_scan_usb
		cat "$FOREIGN_FILE_LIST"
		cleanup
	' sh "$INSTALLER" < /dev/null > "$inst_dir/order.out" 2>&1 || fail "USB scan with OWRT_CONFIG failed"
	[ "$(sed -n 1p "$inst_dir/order.out" | cut -d'|' -f1-5)" = "1|/dev/test-usb3|vfat|foreign-config/config.xml|OWRT_CONFIG" ] ||
		fail "OWRT_CONFIG files must be listed first: $(head -n 2 "$inst_dir/order.out")"
	[ "$(sed -n 2p "$inst_dir/order.out" | cut -d'|' -f1-2)" = "2|/dev/test-usb1" ] ||
		fail "Other USB files must follow: $(head -n 2 "$inst_dir/order.out")"
}

run_mode_switch_smoke() {
	switch_dir="$1/mode-switch"
	mkdir -p "$switch_dir"
	# Choose the foreign import, go back from the storage screen, then choose a
	# clean installation: the LAN/WAN wizard must run again.
	OWRT_INSTALL_TEST_SOURCE_ONLY=1 TMPDIR="$switch_dir" UI_LIB="$UI_LIB" \
	CONFIG_IMPORT_LIB="$IMPORT_LIB" FOREIGN_IMPORT_LIB="$FOREIGN_LIB" OWRT_UI_MODE=line TERM=dumb sh -eu -c '
		. "$1"
		INSTALL_LOG="$2/install.log"
		CALLS="$2/calls"
		DRY_RUN=1
		record() { printf "%s\n" "$1" >> "$CALLS"; }
		count() { grep -c -x "$1" "$CALLS" 2>/dev/null || true; }
		setup_ui() { :; }
		ui_welcome_screen() { :; }
		ui_install_stage() { :; }
		ui_notice() { :; }
		prepare_initial_payload() { :; }
		verify_payload() { PAYLOAD_SHA256=fake; PAYLOAD_VERSION=25.12.5; }
		ui_set_payload_version() { :; }
		select_target_disk() { TARGET=/dev/testdisk; }
		validate_target_disk() { :; }
		disk_label() { printf test-disk; }
		storage_prepare_target_geometry() { :; }
		storage_probe_existing_openwrt() { STORAGE_EXISTING_FOUND=0; return 1; }
		select_installation_type() {
			record install-type
			if [ "$(count install-type)" = "1" ]; then
				SELECTED_INSTALL_MODE=foreign
			else
				SELECTED_INSTALL_MODE=clean
			fi
		}
		prepare_interactive_foreign_import() {
			record foreign
			INSTALL_MODE=foreign
			NETWORK_SOURCE=foreign
			SKIP_NETWORK=1
		}
		select_storage_layout() {
			record storage
			[ "$(count storage)" != "1" ] || return 2
		}
		record_storage_selection() { :; }
		select_network() { record select_network; }
		review_and_confirm() { record "review:$INSTALL_MODE:$NETWORK_SOURCE:$SKIP_NETWORK"; }
		run_install
		cleanup
	' sh "$INSTALLER" "$switch_dir" > "$switch_dir/run.out" 2>&1 || {
		sed -n '1,80p' "$switch_dir/run.out" >&2
		fail "Mode switch smoke failed"
	}
	assert_contains "$switch_dir/calls" 'foreign'
	assert_contains "$switch_dir/calls" 'select_network'
	assert_contains "$switch_dir/calls" 'review:clean:wizard:0'
}

# Phase 2 ------------------------------------------------------------------

# The mixed-b lab inventory: mixed-a plus a dual-port igb card (igb2/igb3).
write_inventory_b() {
	awk -F'|' '{ print $1 "|" $2 "|" $2 "|" $3 "|/sys/devices/" $6 "|" $5 "|1" }' \
		"$FIXTURES/openwrt-25.12.5-mixed-b-sysfs-nics.txt" > "$1"
}

# The fixtures carry no certificates or private keys. Generate a throwaway CA
# and server certificate and put them into the LabCA/LabServer entries.
inject_certs() {
	certs_dir="$1"
	fixture="$2"
	output="$3"
	if [ ! -s "$certs_dir/ca.crt" ]; then
		mkdir -p "$certs_dir"
		openssl req -x509 -newkey rsa:2048 -nodes -keyout "$certs_dir/ca.key" -out "$certs_dir/ca.crt" \
			-days 2 -subj /CN=fixture-ca >/dev/null 2>&1 || fail "openssl could not create a test CA"
		openssl req -newkey rsa:2048 -nodes -keyout "$certs_dir/server.key" -out "$certs_dir/server.csr" \
			-subj /CN=fixture-server >/dev/null 2>&1 || fail "openssl could not create a test key"
		openssl x509 -req -in "$certs_dir/server.csr" -CA "$certs_dir/ca.crt" -CAkey "$certs_dir/ca.key" \
			-CAcreateserial -out "$certs_dir/server.crt" -days 2 >/dev/null 2>&1 ||
			fail "openssl could not sign a test certificate"
	fi
	awk -v ca_crt="$(base64 -w0 < "$certs_dir/ca.crt")" -v ca_key="$(base64 -w0 < "$certs_dir/ca.key")" \
		-v srv_crt="$(base64 -w0 < "$certs_dir/server.crt")" -v srv_key="$(base64 -w0 < "$certs_dir/server.key")" '
		/<(ca|cert)( [^>]*)?>/ { inblock = 1; block = "" }
		inblock { block = block $0 "\n"
			if ($0 ~ /<\/(ca|cert)>/) {
				if (block ~ /LabCA/) { crt = ca_crt; key = ca_key }
				else if (block ~ /LabServer/) { crt = srv_crt; key = srv_key }
				else { crt = ""; key = "" }
				if (crt != "") {
					sub(/<crt>REDACTED<\/crt>/, "<crt>" crt "</crt>", block)
					sub(/<prv>REDACTED<\/prv>/, "<prv>" key "</prv>", block)
				}
				printf "%s", block
				inblock = 0
			}
			next
		}
		{ print }
	' "$fixture" > "$output"
}

run_phase2_convert_smoke() {
	p2_dir="$1/phase2"
	mkdir -p "$p2_dir"
	write_inventory_b "$p2_dir/inventory.txt"
	write_zoneinfo "$p2_dir/zoneinfo.uc"

	for product in pfsense-2.7.2 opnsense-26.7; do
		inject_certs "$p2_dir/certs" "$FIXTURES/$product-mixed-b.xml" "$p2_dir/$product.xml"
		out="$p2_dir/$product"
		convert analyze --config "$p2_dir/$product.xml" --inventory "$p2_dir/inventory.txt" \
			--out "$out" --zoneinfo "$p2_dir/zoneinfo.uc" || fail "Phase 2 conversion failed for $product"
		assert_contains "$out/summary.txt" 'ports_unresolved=0'
		assert_contains "$out/mapping.txt" 'igb2|opt6|eth4|52:54:00:0d:00:07|igb|inferred|'
		assert_contains "$out/mapping.txt" 'igb3|opt6|eth5|52:54:00:0d:00:08|igb|inferred|'
		assert_contains "$out/report.txt" 'LAGG lagg0 "TRUNK" (failover: igb2, igb3) -> bonding device bond0 (active-backup).'
		assert_contains "$out/report.txt" 'Bridge bridge0 "LABBRIDGE" (opt3, opt4) -> br-opt7.'
		assert_contains "$out/report.txt" 'OPT3 "BRPORT" (em1): member of the bridge on opt7.'
		assert_contains "$out/report.txt" '-> interface opt8 with 1 peer(s).'
		assert_contains "$out/report.txt" 'OpenVPN server "lab road warrior" -> server1'
		assert_contains "$out/report.txt" 'Alias WEBSERVERS -> fw4 ipset (2 entries).'
		assert_contains "$out/report.txt" 'Rule "IOT to web servers" on opt5 -> 1 fw4 rule(s).'
		assert_contains "$out/report.txt" 'Rule "LAN to IOT blocked" on lan -> 2 fw4 rule(s).'
		assert_contains "$out/report.txt" 'Outbound NAT "no NAT DMZ to lab route" on wan -> fw4 nat ACCEPT.'
		assert_contains "$out/report.txt" '1:1 NAT "printer 1:1" 10.0.2.100 <-> 192.168.1.60: converted to DNAT and SNAT'
		assert_contains "$out/report.txt" 'Hybrid outbound NAT -> masquerading on uplink zones.'
		assert_contains "$out/report.txt" 'Dynamic DNS "lab ddns" (cloudflare): fw.lab.example -> ddns-scripts cloudflare.com-v4 on wan.'
		assert_contains "$out/report.txt" 'UPnP/NAT-PMP -> miniupnpd on wan for lan.'
		assert_contains "$out/report.txt" 'User netops (administrator, LuCI access) with 1 SSH key(s); no password is set.'
		assert_contains "$out/report.txt" '(administrator): 1 SSH key(s) -> root.'
		assert_contains "$out/report.txt" 'Imported users have no password: netops.'
		assert_contains "$out/report.txt" 'Recommended OpenWrt packages (not installed'
		for pkg in kmod-bonding kmod-wireguard wireguard-tools openvpn-openssl ddns-scripts-cloudflare curl \
			miniupnpd-nftables; do
			assert_contains "$out/packages.txt" "required|$pkg"
		done
		assert_contains "$out/packages.txt" 'recommended|iperf3'
		assert_not_contains "$out/packages.txt" 'required|haproxy'
		assert_contains "$out/plan.json" '"ipset": "WEBSERVERS dest"'
		assert_contains "$out/plan.json" '"reflection": "0"'
		# Password hashes and user passwords never reach the plan.
		assert_not_contains "$out/plan.json" 'REDACTED'
		assert_not_contains "$out/plan.json" '$2y$'
		assert_not_contains "$out/plan.json" 'argon2'
	done
}

run_phase2_apply_smoke() {
	p2a_dir="$1/phase2-apply"
	mkdir -p "$p2a_dir/root/etc/config" "$p2a_dir/save" "$p2a_dir/state"
	cp "$FIXTURES/openwrt-defaults/network" "$FIXTURES/openwrt-defaults/dhcp" \
		"$FIXTURES/openwrt-defaults/firewall" "$FIXTURES/openwrt-defaults/system" "$p2a_dir/root/etc/config/"
	printf '%s\n' 'root:x:0:0:root:/root:/bin/ash' 'daemon:*:1:1:daemon:/var:/bin/false' > "$p2a_dir/root/etc/passwd"
	printf '%s\n' 'root:::0:99999:7:::' 'daemon:*:0:0:99999:7:::' > "$p2a_dir/root/etc/shadow"
	printf '%s\n' 'root:x:0:' 'users:x:100:' > "$p2a_dir/root/etc/group"
	cp "$1/phase2/pfsense-2.7.2/plan.json" "$p2a_dir/state/"
	# shellcheck disable=SC2046 # One MAC per field.
	write_sysfs "$p2a_dir/sys" $(cut -d'|' -f2 "$FIXTURES/openwrt-25.12.5-mixed-b-sysfs-nics.txt")
	"$UCODE" -S -- "$FOREIGN_DIR/apply.uc" "$p2a_dir/state/plan.json" --confdir "$p2a_dir/root/etc/config" \
		--savedir "$p2a_dir/save" --sysfs "$p2a_dir/sys" --root "$p2a_dir/root" > "$p2a_dir/run.out" 2>&1 ||
		fail "Phase 2 applier failed"
	[ -f "$p2a_dir/state/applied" ] || fail "Phase 2 applier did not finish"
	[ ! -e "$p2a_dir/state/warnings" ] || fail "Phase 2 applier warned: $(cat "$p2a_dir/state/warnings")"
	assert_contains "$p2a_dir/run.out" 'created user netops (uid 2000) without a password'

	uci_show "$p2a_dir/root/etc/config" network > "$p2a_dir/network.out"
	assert_contains "$p2a_dir/network.out" "network.bond0.type='bonding'"
	assert_contains "$p2a_dir/network.out" "network.bond0.ports='eth4' 'eth5'"
	assert_contains "$p2a_dir/network.out" "network.bond0.policy='active-backup'"
	assert_contains "$p2a_dir/network.out" "network.opt6.device='bond0'"
	assert_contains "$p2a_dir/network.out" "network.br_opt7.ports='eth7' 'eth1'"
	assert_contains "$p2a_dir/network.out" "network.opt7.device='br-opt7'"
	assert_contains "$p2a_dir/network.out" "network.opt8.proto='wireguard'"
	assert_contains "$p2a_dir/network.out" "network.opt8.listen_port='51820'"
	assert_contains "$p2a_dir/network.out" ".allowed_ips='10.99.99.2/32'"
	assert_contains "$p2a_dir/network.out" "network.ovpns1.device='ovpns1'"

	uci_show "$p2a_dir/root/etc/config" firewall > "$p2a_dir/firewall.out"
	assert_contains "$p2a_dir/firewall.out" ".name='WEBSERVERS'"
	assert_contains "$p2a_dir/firewall.out" ".ipset='WEBSERVERS dest'"
	assert_contains "$p2a_dir/firewall.out" ".name='Anti-lockout'"
	assert_contains "$p2a_dir/firewall.out" ".name='Block-private-wan'"
	assert_contains "$p2a_dir/firewall.out" ".snat_ip='10.0.2.100'"
	assert_contains "$p2a_dir/firewall.out" ".target='MASQUERADE'"
	assert_contains "$p2a_dir/firewall.out" ".src_ip='10.10.10.0/24'"
	assert_not_contains "$p2a_dir/firewall.out" ".name='Allow-Ping'"
	assert_not_contains "$p2a_dir/firewall.out" ".name='Allow-IPSec-ESP'"

	uci_show "$p2a_dir/root/etc/config" openvpn > "$p2a_dir/openvpn.out"
	assert_contains "$p2a_dir/openvpn.out" "openvpn.server1.server='10.98.0.0 255.255.255.0'"
	assert_contains "$p2a_dir/openvpn.out" "openvpn.server1.push='route 192.168.1.0 255.255.255.0'"
	assert_not_contains "$p2a_dir/openvpn.out" 'client_to_client'
	[ "$(stat -c %a "$p2a_dir/root/etc/openvpn/server1/server.key")" = "600" ] ||
		fail "The OpenVPN private key must be private"
	assert_contains "$p2a_dir/root/etc/openvpn/server1/server.key" 'PRIVATE KEY-----'
	assert_contains "$p2a_dir/root/etc/openvpn/server1/ca.crt" 'BEGIN CERTIFICATE'

	uci_show "$p2a_dir/root/etc/config" ddns > "$p2a_dir/ddns.out"
	assert_contains "$p2a_dir/ddns.out" "ddns.imported_0.domain='fw@lab.example'"
	assert_contains "$p2a_dir/ddns.out" "ddns.imported_0.username='Bearer'"
	assert_contains "$p2a_dir/ddns.out" "ddns.imported_0.password='lab-ddns-token'"
	uci_show "$p2a_dir/root/etc/config" upnpd > "$p2a_dir/upnpd.out"
	assert_contains "$p2a_dir/upnpd.out" ".external_iface='wan'"
	assert_contains "$p2a_dir/upnpd.out" ".internal_iface='lan'"
	# The source does not deny by default, so the package defaults stay.
	assert_not_contains "$p2a_dir/upnpd.out" "=perm_rule"
	uci_show "$p2a_dir/root/etc/config" rpcd > "$p2a_dir/rpcd.out"
	assert_contains "$p2a_dir/rpcd.out" ".username='netops'"
	assert_contains "$p2a_dir/rpcd.out" ".password='\$p\$netops'"

	assert_contains "$p2a_dir/root/etc/passwd" 'netops:x:2000:100:lab network operator:/home/netops:/bin/ash'
	assert_contains "$p2a_dir/root/etc/shadow" 'netops:*:'
	assert_contains "$p2a_dir/root/etc/shadow" 'root:::0:99999:7:::'
	assert_contains "$p2a_dir/root/home/netops/.ssh/authorized_keys" 'fixture@example'
	assert_contains "$p2a_dir/root/etc/dropbear/authorized_keys" 'fixture@example'
	[ "$(stat -c %a "$p2a_dir/root/etc/dropbear/authorized_keys")" = "600" ] ||
		fail "authorized_keys must be private"
}

run_packages_smoke() {
	pkg_dir="$1/packages"
	mkdir -p "$pkg_dir/work/out" "$pkg_dir/root/etc/owrt-installer/foreign" "$pkg_dir/root/etc/apk/keys" \
		"$pkg_dir/bundle/base" "$pkg_dir/bundle/kmods" "$pkg_dir/bundle/external"
	printf 'adb\n' > "$pkg_dir/bundle/base/packages.adb"
	printf 'adb\n' > "$pkg_dir/bundle/kmods/packages.adb"
	# External packages: one intact, one whose file was altered after the build.
	printf 'mwan3 package\n' > "$pkg_dir/bundle/external/mwan3-1.apk"
	printf 'luci package\n' > "$pkg_dir/bundle/external/luci-app-mwan3-1.apk"
	printf 'kea ui\n' > "$pkg_dir/bundle/external/luci-app-kea-1.apk"
	{
		printf 'mwan3|mwan3-1.apk|%s|ip-full nftables-json\n' \
			"$(sha256sum "$pkg_dir/bundle/external/mwan3-1.apk" | awk '{ print $1 }')"
		printf 'luci-app-mwan3|luci-app-mwan3-1.apk|%s|luci-base\n' \
			"$(sha256sum "$pkg_dir/bundle/external/luci-app-mwan3-1.apk" | awk '{ print $1 }')"
		printf 'luci-app-kea|luci-app-kea-1.apk|%s|kea-uci\n' \
			"0000000000000000000000000000000000000000000000000000000000000000"
	} > "$pkg_dir/bundle/external/manifest.txt"
	printf '%s\n' 'required|kmod-wireguard' 'required|wireguard-tools' 'required|bad;name' \
		'required|not-bundled' 'recommended|haproxy' 'external|mwan3' 'external|luci-app-mwan3' \
		'external|luci-app-kea' 'external|unknown-ext' 'external-recommended|cake-autorate-rs' \
		> "$pkg_dir/work/out/packages.txt"
	printf 'Converted (1):\n' > "$pkg_dir/root/etc/owrt-installer/foreign/report.txt"
	cat > "$pkg_dir/fake-apk" <<'EOF'
#!/bin/sh
printf 'IPKG_INSTROOT=%s ARGS=%s\n' "$IPKG_INSTROOT" "$*" >> "$FAKE_APK_LOG"
for arg in "$@"; do
	[ "$arg" != "not-bundled" ] || { echo "ERROR: unable to select packages: not-bundled" >&2; exit 1; }
done
exit 0
EOF
	chmod 0755 "$pkg_dir/fake-apk"
	FAKE_APK_LOG="$pkg_dir/apk-calls" OWRT_FOREIGN_APK="$pkg_dir/fake-apk" \
		OWRT_FOREIGN_BUNDLE_DIR="$pkg_dir/bundle" sh -eu -c '
		. "$1"
		log() { printf "%s\n" "$*"; }
		FOREIGN_WORKDIR="$2/work"
		foreign_import_install_packages "$2/root"
	' sh "$FOREIGN_LIB" "$pkg_dir" > "$pkg_dir/run.out" 2>&1 || fail "Package installation smoke failed"
	assert_contains "$pkg_dir/run.out" 'could not be installed offline: unknown-ext not-bundled luci-app-kea'
	assert_contains "$pkg_dir/apk-calls" "IPKG_INSTROOT=$pkg_dir/root"
	assert_contains "$pkg_dir/apk-calls" "--repositories-file /dev/null --repository $pkg_dir/bundle/base/packages.adb --repository $pkg_dir/bundle/kmods/packages.adb --network=no --cache=no --preserve-env --force-no-chroot add"
	assert_not_contains "$pkg_dir/apk-calls" 'bad;name'
	assert_not_contains "$pkg_dir/apk-calls" 'haproxy'
	state="$pkg_dir/root/etc/owrt-installer/foreign"
	assert_contains "$state/packages-installed.txt" 'kmod-wireguard'
	assert_contains "$state/packages-installed.txt" 'wireguard-tools'
	assert_contains "$state/packages-pending.txt" 'not-bundled'
	assert_contains "$state/report.txt" 'NOT installed: unknown-ext not-bundled luci-app-kea'
	assert_contains "$state/report.txt" 'apk update && apk add unknown-ext not-bundled luci-app-kea'
	# Dependencies of the wanted external packages come from the signed indexes.
	assert_contains "$pkg_dir/apk-calls" 'add kmod-wireguard wireguard-tools not-bundled ip-full nftables-json luci-base kea-uci'
	# The intact external packages install in one unsigned transaction without repositories.
	assert_contains "$pkg_dir/apk-calls" "--repositories-file /dev/null --allow-untrusted --network=no --cache=no --preserve-env --force-no-chroot add $pkg_dir/bundle/external/mwan3-1.apk $pkg_dir/bundle/external/luci-app-mwan3-1.apk"
	assert_not_contains "$pkg_dir/apk-calls" 'luci-app-kea-1.apk'
	assert_not_contains "$pkg_dir/apk-calls" 'cake-autorate-rs'
	assert_contains "$pkg_dir/run.out" 'External package luci-app-kea failed its checksum and is not installed'
	assert_contains "$state/packages-installed.txt" 'luci-app-mwan3'
	assert_contains "$state/packages-pending.txt" 'luci-app-kea'
	assert_contains "$state/packages-pending.txt" 'unknown-ext'
}

# Validation helpers for values written to third-party configurations.
# Encrypted exports, made at run time with each parameter set the products
# use: pfSense (no header lines, 64 columns) at 500000 and 10000 PBKDF2
# iterations and legacy MD5; OPNsense (header lines, 76 columns) with
# SHA-512 and 100000 iterations, and its pre-21.7 format without headers.
encrypt_backup() {
	enc_style="$1"
	enc_in="$2"
	enc_out="$3"
	enc_pass="$4"
	case "$enc_style" in
		pfsense-500000) set -- -md sha256 -pbkdf2 -iter 500000; enc_cols=64 ;;
		pfsense-10000) set -- -md sha256 -pbkdf2 -iter 10000; enc_cols=64 ;;
		pfsense-legacy) set -- -md md5; enc_cols=64 ;;
		opnsense) set -- -md sha512 -pbkdf2 -iter 100000; enc_cols=76 ;;
		opnsense-legacy) set -- -md md5; enc_cols=76 ;;
		*) fail "unknown encryption style $enc_style" ;;
	esac
	{
		printf '%s\n' '---- BEGIN config.xml ----'
		if [ "$enc_style" = "opnsense" ]; then
			printf '%s\n' 'Version: OPNsense 26.7.9_3' 'Cipher: AES-256-CBC' 'PBKDF2: 100000' 'Hash: SHA512' ''
		fi
		openssl enc -e -aes-256-cbc -salt "$@" -in "$enc_in" -pass "file:$enc_pass" 2>/dev/null |
			base64 -w "$enc_cols"
		printf '%s\n' '---- END config.xml ----'
	} > "$enc_out" || fail "Could not encrypt $enc_in ($enc_style)"
}

run_crypt_smoke() {
	crypt_dir="$1/crypt"
	mkdir -p "$crypt_dir/bin"
	write_inventory "$crypt_dir/inventory.txt"
	write_zoneinfo "$crypt_dir/zoneinfo.uc"
	printf '%s\n' 'fixture-backup-pass' > "$crypt_dir/pass"
	printf '%s\r\n' 'fixture-backup-pass' > "$crypt_dir/pass-crlf"
	printf '%s\n' 'not-the-password' > "$crypt_dir/wrong"
	# The password must never reach a command line: record every openssl call.
	real_openssl="$(command -v openssl)"
	cat > "$crypt_dir/bin/openssl" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$crypt_dir/openssl-argv"
exec "$real_openssl" "\$@"
EOF
	chmod 0755 "$crypt_dir/bin/openssl"

	for style in pfsense-500000 pfsense-10000 pfsense-legacy opnsense opnsense-legacy; do
		case "$style" in
			pfsense*) plain="$FIXTURES/pfsense-2.7.2-mixed-a.xml" ;;
			*) plain="$FIXTURES/opnsense-26.7-mixed-a.xml" ;;
		esac
		encrypt_backup "$style" "$plain" "$crypt_dir/$style.xml" "$crypt_dir/pass"
		pass_file="$crypt_dir/pass"
		[ "$style" != "pfsense-10000" ] || pass_file="$crypt_dir/pass-crlf"
		installer_env "$crypt_dir" env OWRT_FOREIGN_OPENSSL="$crypt_dir/bin/openssl" sh -eu -c '
			. "$1"
			INSTALL_LOG="$2/install.log"
			FOREIGN_PASSWORD_FILE_REQUEST="$4"
			foreign_import_prepare_file "$3"
			cmp "$FOREIGN_WORKDIR/config.xml" "$5"
			printf "label=%s\nproduct=%s\nencryption=%s\n" "$FOREIGN_SOURCE_LABEL" "$FOREIGN_PRODUCT" "$FOREIGN_ENCRYPTION"
			find "$FOREIGN_WORKDIR" -name pass -print
			cleanup
		' sh "$INSTALLER" "$crypt_dir" "$crypt_dir/$style.xml" "$pass_file" "$plain" \
			< /dev/null > "$crypt_dir/$style.out" 2>&1 ||
			{ cat "$crypt_dir/$style.out" >&2; fail "Encrypted backup ($style) was not decrypted"; }
		assert_contains "$crypt_dir/$style.out" "label=$crypt_dir/$style.xml (encrypted)"
		assert_not_contains "$crypt_dir/$style.out" '/encrypted/pass'
	done
	assert_contains "$crypt_dir/pfsense-500000.out" 'product=pfsense'
	assert_contains "$crypt_dir/pfsense-500000.out" 'encryption=AES-256-CBC, SHA256, PBKDF2 500000 iterations'
	assert_contains "$crypt_dir/pfsense-10000.out" 'encryption=AES-256-CBC, SHA256, PBKDF2 10000 iterations'
	assert_contains "$crypt_dir/pfsense-legacy.out" 'encryption=AES-256-CBC, MD5, legacy key derivation'
	assert_contains "$crypt_dir/opnsense.out" 'product=opnsense'
	assert_contains "$crypt_dir/opnsense.out" 'encryption=AES-256-CBC, SHA512, PBKDF2 100000 iterations'
	assert_contains "$crypt_dir/opnsense-legacy.out" 'encryption=AES-256-CBC, MD5, legacy key derivation'
	# openssl reads the password from a private file only.
	assert_contains "$crypt_dir/openssl-argv" '-pass file:'
	assert_not_contains "$crypt_dir/openssl-argv" ' pass:'

	# Wrong password, missing password file, damaged envelope.
	printf '%s\n' '---- BEGIN config.xml ----' 'U2FsdGVkX19hYmNkZWZnaA==' > "$crypt_dir/truncated.xml"
	installer_env "$crypt_dir" env OWRT_FOREIGN_OPENSSL="$crypt_dir/bin/openssl" sh -eu -c '
		. "$1"
		INSTALL_LOG="$2/install.log"
		FOREIGN_PASSWORD_FILE_REQUEST="$2/wrong"
		if foreign_import_prepare_file "$2/opnsense.xml"; then exit 1; fi
		printf "wrong: %s\n" "$FOREIGN_ERROR"
		FOREIGN_PASSWORD_FILE_REQUEST=""
		if foreign_import_prepare_file "$2/pfsense-500000.xml"; then exit 1; fi
		printf "missing: %s\n" "$FOREIGN_ERROR"
		FOREIGN_PASSWORD_FILE_REQUEST="$2/pass"
		if foreign_import_prepare_file "$2/truncated.xml"; then exit 1; fi
		printf "damaged: %s\n" "$FOREIGN_ERROR"
		cleanup
	' sh "$INSTALLER" "$crypt_dir" < /dev/null > "$crypt_dir/errors.out" 2>&1 ||
		{ cat "$crypt_dir/errors.out" >&2; fail "Encrypted backup error cases failed"; }
	assert_contains "$crypt_dir/errors.out" 'wrong: The backup could not be decrypted: the password is wrong, or the backup is damaged.'
	assert_contains "$crypt_dir/errors.out" 'missing: This backup is encrypted. Pass its password with --import-foreign-password-file FILE.'
	assert_contains "$crypt_dir/errors.out" 'damaged: The encrypted backup is damaged or incomplete.'

	# Interactive: a wrong password, then the right one, at the hidden prompt.
	printf '%s\n' 'not-the-password' 'fixture-backup-pass' > "$crypt_dir/answers"
	installer_env "$crypt_dir" env OWRT_FOREIGN_OPENSSL="$crypt_dir/bin/openssl" sh -eu -c '
		. "$1"
		INSTALL_LOG="$2/install.log"
		foreign_import_copy_to_ram "$2/opnsense.xml"
		foreign_import_decrypt_if_needed interactive
		cmp "$FOREIGN_WORKDIR/config.xml" "$3"
		printf "interactive=%s\n" "$FOREIGN_ENCRYPTION"
		cleanup
	' sh "$INSTALLER" "$crypt_dir" "$FIXTURES/opnsense-26.7-mixed-a.xml" < "$crypt_dir/answers" \
		> "$crypt_dir/interactive.out" 2>&1 ||
		{ cat "$crypt_dir/interactive.out" >&2; fail "Interactive decryption failed"; }
	assert_contains "$crypt_dir/interactive.out" 'This OPNsense backup is encrypted.'
	assert_contains "$crypt_dir/interactive.out" 'Attempt 1 of 5 failed.'
	assert_contains "$crypt_dir/interactive.out" 'interactive=AES-256-CBC, SHA512, PBKDF2 100000 iterations'

	# The password appears in no output, log, or openssl command line.
	for checked in "$crypt_dir"/*.out "$crypt_dir/install.log" "$crypt_dir/openssl-argv"; do
		[ -e "$checked" ] || continue
		assert_not_contains "$checked" 'fixture-backup-pass'
		assert_not_contains "$checked" 'not-the-password'
	done
	if find "$crypt_dir" -maxdepth 1 -name 'owrt-foreign.*' -print | grep . >/dev/null 2>&1; then
		fail "Cleanup left a foreign import workspace"
	fi
}

# Installed firewalls on local disks, simulated with directory trees and
# stand-ins for grub-fstest and zdb that serve files from them with the same
# command syntax as the real tools.
write_disk_tools() {
	cat > "$1/grub-fstest" <<'EOF'
#!/bin/sh
# grub-fstest [-n LEN] IMAGE cp|ls (loop0)/PATH [DEST]
printf '%s\n' "grub-fstest $*" >> "${FAKE_TOOL_LOG:-/dev/null}"
[ "$1" != "-n" ] || shift 2
image="$1"; cmd="$2"; path="${3#(loop0)/}"
case "$cmd" in
	cp) [ -f "$image/$path" ] || exit 1; cp "$image/$path" "$4" ;;
	ls) [ -d "$image/$path" ] || exit 1; ls "$image/$path" ;;
	*) exit 2 ;;
esac
EOF
	cat > "$1/zdb" <<'EOF'
#!/bin/sh
# zdb -l DEV | zdb -e -p DIR [-X] -d POOL | zdb -e -p DIR [-X] -r DATASET PATH DEST
# zdb -e -p DIR [-X] -vvvv -O DATASET DIR (directory listing)
printf '%s\n' "zdb $*" >> "${FAKE_TOOL_LOG:-/dev/null}"
if [ "$1" = "-l" ]; then
	[ -f "$2/.pool" ] || exit 1
	printf '    version: 5000\n    name: '"'"'%s'"'"'\n' "$(cat "$2/.pool")"
	exit 0
fi
[ "$1" = "-e" ] && [ "$2" = "-p" ] || exit 2
root="$(readlink "$3/part")"; shift 3
if [ "$1" = "-X" ]; then shift; else [ ! -e "$root/.needs-rewind" ] || exit 1; fi
case "$1" in
	-d) while IFS= read -r ds; do printf 'Dataset %s [ZPL], ID 54, cr_txg 1, 1M, 9 objects\n' "$ds"; done < "$root/.datasets" ;;
	-r) ds="$(printf '%s' "$2" | tr / %)"; [ -f "$root/$ds/$3" ] || exit 1; cp "$root/$ds/$3" "$4" ;;
	-vvvv)
		[ "$2" = "-O" ] || exit 2
		ds="$(printf '%s' "$3" | tr / %)"
		[ -d "$root/$ds/$4" ] || exit 1
		printf '\tmicrozap: 512 bytes, 2 entries\n\n'
		for f in "$root/$ds/$4"/*; do printf '\t\t%s = 9 (type: Regular File)\n' "$(basename "$f")"; done
		;;
	*) exit 2 ;;
esac
EOF
	chmod 0755 "$1/grub-fstest" "$1/zdb"
}

run_disk_smoke() {
	disk_dir="$1/disk"
	mkdir -p "$disk_dir/bin" "$disk_dir/zfs" "$disk_dir/ufs/conf" "$disk_dir/ufs/var/log"
	write_disk_tools "$disk_dir/bin"
	write_inventory_c "$disk_dir/inventory.txt"
	write_zoneinfo "$disk_dir/zoneinfo.uc"
	nics="$FIXTURES/openwrt-25.12.5-mixed-c-sysfs-nics.txt"

	# pfSense on ZFS: boot environment "default" holds the current
	# configuration, "old" an older one. The boot log names every port with
	# the MAC address it has on this machine.
	zfs="$disk_dir/zfs"
	printf 'pfSense\n' > "$zfs/.pool"
	printf '%s\n' pfSense pfSense/ROOT pfSense/ROOT/default pfSense/ROOT/default/cf pfSense/ROOT/old \
		pfSense/ROOT/old/cf pfSense/var pfSense/var/log > "$zfs/.datasets"
	# One directory per dataset ("/" -> "%"): /cf is its own file system.
	mkdir -p "$zfs/pfSense%ROOT%default%cf/conf" "$zfs/pfSense%ROOT%old%cf/conf" "$zfs/pfSense%var%log" \
		"$zfs/pfSense%ROOT%default/cf"
	cp "$FIXTURES/pfsense-2.7.2-mixed-c.xml" "$zfs/pfSense%ROOT%default%cf/conf/config.xml"
	mkdir -p "$zfs/pfSense%ROOT%default%cf/conf/backup"
	sed 's/<hostname>fw-lab</<hostname>fw-saved</' "$FIXTURES/pfsense-2.7.2-mixed-a.xml" \
		> "$zfs/pfSense%ROOT%default%cf/conf/backup/config-1795000000.xml"
	printf 'x\n' > "$zfs/pfSense%ROOT%default%cf/conf/backup/backup.cache"
	sed 's/<hostname>fw-lab</<hostname>fw-older</' "$FIXTURES/pfsense-2.7.2-mixed-a.xml" |
		awk '/<revision>/ { r = 1 } r && /<time>/ { sub(/<time>[0-9]+</, "<time>1000<"); r = 0 } { print }' \
		> "$zfs/pfSense%ROOT%old%cf/conf/config.xml"
	{
		printf '%s\n' 'Copyright (c) 1992-2023 The FreeBSD Project.' 'virtio_pci0: <VirtIO PCI (modern) Network adapter>'
		for pair in vtnet0:eth0 vtnet1:eth1 vtnet2:eth2 vmx0:eth3 igb0:eth4 igb1:eth5 igb2:eth6 igb3:eth7 \
			em0:eth8 em1:eth9; do
			printf '%s: Ethernet address: %s\n' "${pair%%:*}" \
				"$(awk -F'|' -v n="${pair#*:}" '$1 == n { print toupper($2) }' "$nics")"
		done
		printf '%s\n' 'lagg0: Ethernet address: 02:00:00:00:00:01' 'bogus line: Ethernet address: zz'
	} > "$zfs/pfSense%var%log/dmesg.boot"
	: > "$zfs/.needs-rewind"

	# OPNsense on UFS: dmesg.today lacks em1, which falls back to inference.
	ufs="$disk_dir/ufs"
	cp "$FIXTURES/opnsense-26.7-mixed-c.xml" "$ufs/conf/config.xml"
	# dmesg.today is written once a day and may predate the last boot; the
	# virtio ports appear only in the system log (syslog format).
	mkdir -p "$ufs/var/log/system"
	grep -v -e '^em1:' -e '^vtnet' "$zfs/pfSense%var%log/dmesg.boot" | sed 's/^/[1] /' > "$ufs/var/log/dmesg.today"
	grep '^vtnet' "$zfs/pfSense%var%log/dmesg.boot" |
		sed 's/^/<13>1 2026-11-20T06:26:31+02:00 fw-lab.lab.example kernel - - [meta sequenceId="125"] <6>[1] /' \
		> "$ufs/var/log/system/latest.log"

	printf '%s\n' "/dev/sda3|zfs|/dev/sda|33283899392|$zfs" "/dev/sdb3|ufs|/dev/sdb|25496649728|$ufs" \
		"/dev/sdc2|ufs|/dev/sdc|1048576|$disk_dir/empty" > "$disk_dir/partitions"
	mkdir -p "$disk_dir/empty"

	installer_env "$disk_dir" env OWRT_FOREIGN_TEST_DISK_PARTITIONS="$disk_dir/partitions" \
		OWRT_FOREIGN_GRUB_FSTEST="$disk_dir/bin/grub-fstest" OWRT_FOREIGN_ZDB="$disk_dir/bin/zdb" \
		FAKE_TOOL_LOG="$disk_dir/tools.log" sh -eu -c '
		. "$1"
		INSTALL_LOG="$2/install.log"
		TARGET=/dev/sda
		FOREIGN_DISK_REQUEST=auto
		if foreign_import_prepare_requested; then exit 1; fi
		printf "auto: %s\n" "$FOREIGN_ERROR"
		cat "$FOREIGN_DISK_DIR/found"
		printf "menu: %s\n" "$(foreign_disk_describe 1)" "$(foreign_disk_describe 2)"
		FOREIGN_DISK_REQUEST=/dev/sda
		foreign_import_prepare_requested
		printf "zfs: label=%s level=%s product=%s host=%s\n" "$FOREIGN_SOURCE_LABEL" "$FOREIGN_MAPPING_LEVEL" \
			"$FOREIGN_PRODUCT" "$FOREIGN_HOSTNAME"
		cp "$FOREIGN_WORKDIR/out/mapping.txt" "$2/zfs-mapping.txt"
		FOREIGN_DISK_REQUEST=/dev/sdb3
		if foreign_import_prepare_requested; then exit 1; fi
		printf "ufs-strict: %s\n" "$FOREIGN_ERROR"
		FOREIGN_ACCEPT_INFERRED=1
		foreign_import_prepare_requested
		printf "ufs: label=%s level=%s product=%s\n" "$FOREIGN_SOURCE_LABEL" "$FOREIGN_MAPPING_LEVEL" "$FOREIGN_PRODUCT"
		cp "$FOREIGN_WORKDIR/out/mapping.txt" "$2/ufs-mapping.txt"
		FOREIGN_DISK_REQUEST=/dev/sdc
		if foreign_import_prepare_requested; then exit 1; fi
		printf "missing: %s\n" "$FOREIGN_ERROR"
		cleanup
	' sh "$INSTALLER" "$disk_dir" < /dev/null > "$disk_dir/requested.out" 2>&1 ||
		{ cat "$disk_dir/requested.out" >&2; fail "Disk import smoke failed"; }
	out="$disk_dir/requested.out"
	assert_contains "$out" 'auto: Several installed firewalls were found; name one with --import-foreign-disk DEVICE: /dev/sda3 /dev/sdb3'
	assert_contains "$out" '1|/dev/sda3|zfs|/dev/sda|pfsense|23.3|fw-lab|'
	assert_contains "$out" '|ZFS pool pfSense, pfSense/ROOT/default/cf:/conf/config.xml (rewound to the last consistent state)'
	assert_contains "$out" '2|/dev/sdb3|ufs|/dev/sdb|opnsense|'
	assert_contains "$out" 'menu: pfSense on /dev/sda (host fw-lab, saved '
	assert_contains "$out" 'menu: OPNsense on /dev/sdb (host fw-lab, saved 20'
	assert_contains "$out" 'zfs: label=/dev/sda3 :: ZFS pool pfSense, pfSense/ROOT/default/cf:/conf/config.xml (rewound to the last consistent state) level=exact product=pfsense host=fw-lab'
	assert_not_contains "$out" 'fw-older'
	assert_contains "$disk_dir/zfs-mapping.txt" 'igb0|wan|eth4|52:54:00:0d:00:01|igb|exact|'
	assert_contains "$disk_dir/zfs-mapping.txt" 'vtnet2|opt10|eth2|52:54:00:0d:00:0a|virtio_net|exact|'
	[ "$(grep -c '|exact|' "$disk_dir/zfs-mapping.txt")" = "10" ] || fail "Every ZFS-source port must map exactly"
	assert_contains "$out" 'ufs-strict: Inferred mapping needs --accept-inferred-mapping or --nic-map for every port: em1=52:54:00:0d:00:05'
	assert_contains "$out" 'ufs: label=/dev/sdb3 :: /conf/config.xml level=inferred product=opnsense'
	assert_contains "$disk_dir/ufs-mapping.txt" 'em1|opt3|eth9|52:54:00:0d:00:05|e1000|inferred|'
	assert_contains "$disk_dir/ufs-mapping.txt" 'em0|opt1|eth8|52:54:00:0d:00:03|e1000e|exact|'
	assert_contains "$disk_dir/ufs-mapping.txt" 'vtnet1|opt9|eth1|52:54:00:0d:00:09|virtio_net|exact|'
	assert_contains "$out" 'missing: No pfSense or OPNsense configuration was found on /dev/sdc.'
	# Read-only use of the tools: only label, listing, and copy commands ran.
	assert_not_contains "$disk_dir/tools.log" ' import'
	if grep -Ev '^(grub-fstest -n [0-9]+ .* cp \(loop0\)/|grub-fstest [^ ]+ ls \(loop0\)/|zdb -l |zdb -e -p .* (-X )?(-[dr]|-vvvv -O) )' "$disk_dir/tools.log" |
		grep . >/dev/null; then
		fail "Unexpected reader invocation: $(grep -Ev '^(grub-fstest -n|zdb -l |zdb -e -p )' "$disk_dir/tools.log" | head -n 1)"
	fi
	if find "$disk_dir" -maxdepth 1 -name 'owrt-foreign*' -print | grep . >/dev/null 2>&1; then
		fail "Cleanup left a foreign import workspace"
	fi

	# Interactive: the found firewall is the first installation type; the
	# review screen switches DHCP from Kea to dnsmasq, then continues.
	printf '%s\n' "/dev/sda3|zfs|/dev/sda|33283899392|$zfs" > "$disk_dir/partitions1"
	printf '%s\n' 1 1 1 12 3 11 '' '' > "$disk_dir/answers"
	installer_env "$disk_dir" env OWRT_FOREIGN_TEST_DISK_PARTITIONS="$disk_dir/partitions1" \
		OWRT_FOREIGN_GRUB_FSTEST="$disk_dir/bin/grub-fstest" OWRT_FOREIGN_ZDB="$disk_dir/bin/zdb" sh -eu -c '
		. "$1"
		INSTALL_LOG="$2/install.log"
		TARGET=/dev/sda
		scan_foreign_disks_for_menu
		select_installation_type
		printf "selected=%s\n" "$SELECTED_INSTALL_MODE"
		prepare_interactive_foreign_import "disk:${SELECTED_INSTALL_MODE#foreign-disk:}"
		printf "mode=%s level=%s dhcp=%s dns=%s\n" "$INSTALL_MODE" "$FOREIGN_MAPPING_LEVEL" \
			"$FOREIGN_DHCP_BACKEND" "$FOREIGN_DNS_BACKEND"
		foreign_import_summary_lines
		cleanup
	' sh "$INSTALLER" "$disk_dir" < "$disk_dir/answers" > "$disk_dir/interactive.out" 2>&1 ||
		{ sed -n '1,200p' "$disk_dir/interactive.out" >&2; fail "Interactive disk import failed"; }
	assert_contains "$disk_dir/interactive.out" 'Import pfSense on /dev/sda (host fw-lab, saved '
	assert_contains "$disk_dir/interactive.out" 'selected=foreign-disk:1'
	assert_contains "$disk_dir/interactive.out" 'DHCP server: Kea with luci-app-kea (as in the source)'
	assert_contains "$disk_dir/interactive.out" 'mode=foreign level=exact dhcp=dnsmasq dns=unbound'
	assert_contains "$disk_dir/interactive.out" 'DHCP server: dnsmasq instead of Kea'
	assert_contains "$disk_dir/interactive.out" 'DNS server: Unbound (as in the source)'
	assert_contains "$disk_dir/interactive.out" 'Saved configuration from 2026-11-18 '
	assert_contains "$disk_dir/interactive.out" 'This configuration can use unofficial packages: luci-app-kea (web pages for the Kea DHCP server); ha-cluster, luci-app-ha-cluster, owsync (high availability, HA); luci-app-mwan3, mwan3 (several uplinks).'
	assert_contains "$disk_dir/interactive.out" '[x] Use unofficial packages: ha-cluster luci-app-ha-cluster luci-app-kea luci-app-mwan3 mwan3 owsync'
	assert_contains "$disk_dir/interactive.out" 'Unofficial packages: ha-cluster luci-app-ha-cluster luci-app-mwan3 mwan3 owsync (upgrade only with a newer release of this installer)'

	# Declined: Kea stays without its web pages, and nothing external is left.
	printf '%s\n' 1 1 2 12 3 11 '' '' > "$disk_dir/answers-official"
	installer_env "$disk_dir" env OWRT_FOREIGN_TEST_DISK_PARTITIONS="$disk_dir/partitions1" \
		OWRT_FOREIGN_GRUB_FSTEST="$disk_dir/bin/grub-fstest" OWRT_FOREIGN_ZDB="$disk_dir/bin/zdb" sh -eu -c '
		. "$1"
		INSTALL_LOG="$2/install.log"
		TARGET=/dev/sda
		scan_foreign_disks_for_menu
		select_installation_type
		prepare_interactive_foreign_import "disk:${SELECTED_INSTALL_MODE#foreign-disk:}"
		printf "dhcp=%s luci=%s choice=%s external=%s\n" "$FOREIGN_DHCP_BACKEND" "$FOREIGN_LUCI_KEA" \
			"$FOREIGN_UNOFFICIAL_CHOICE" "$(foreign_import_unofficial_packages)"
		foreign_import_summary_lines
		cleanup
	' sh "$INSTALLER" "$disk_dir" < "$disk_dir/answers-official" > "$disk_dir/official.out" 2>&1 ||
		{ sed -n '1,200p' "$disk_dir/official.out" >&2; fail "Import without unofficial packages failed"; }
	assert_contains "$disk_dir/official.out" '[ ] Use unofficial packages'
	assert_contains "$disk_dir/official.out" 'dhcp=kea luci=no choice=no external='
	assert_contains "$disk_dir/official.out" 'Unofficial packages: none (declined)'

	# The same entries are offered when the target already has an OpenWrt.
	printf '%s\n' 5 > "$disk_dir/answers-existing"
	installer_env "$disk_dir" env OWRT_FOREIGN_TEST_DISK_PARTITIONS="$disk_dir/partitions1" \
		OWRT_FOREIGN_GRUB_FSTEST="$disk_dir/bin/grub-fstest" OWRT_FOREIGN_ZDB="$disk_dir/bin/zdb" sh -eu -c '
		. "$1"
		INSTALL_LOG="$2/install.log"
		TARGET=/dev/sdc
		STORAGE_EXISTING_FOUND=1
		STORAGE_EXISTING_VERSION=25.12.7
		STORAGE_EXISTING_TARGET=x86/64
		STORAGE_EXISTING_ROOT_PART=/dev/sdc2
		STORAGE_EXISTING_BOOT_PART=/dev/sdc1
		STORAGE_EXISTING_MANAGED=0
		STORAGE_EXISTING_MANAGED_REASON=test
		STORAGE_EXISTING_RESCUE_AVAILABLE=1
		scan_foreign_disks_for_menu
		select_existing_installation_action
		printf "selected=%s\n" "$SELECTED_INSTALL_MODE"
		cleanup
	' sh "$INSTALLER" "$disk_dir" < "$disk_dir/answers-existing" > "$disk_dir/existing.out" 2>&1 ||
		{ sed -n '1,200p' "$disk_dir/existing.out" >&2; fail "Import menu for an existing OpenWrt failed"; }
	assert_contains "$disk_dir/existing.out" 'Import pfSense on /dev/sda (host fw-lab, saved '
	assert_contains "$disk_dir/existing.out" 'Import pfSense/OPNsense configuration from USB'
	assert_contains "$disk_dir/existing.out" 'selected=foreign-disk:1'

	# A saved configuration from the history instead of the current one.
	printf '%s\n' 1 2 6 '' '' > "$disk_dir/answers2"
	installer_env "$disk_dir" env OWRT_FOREIGN_TEST_DISK_PARTITIONS="$disk_dir/partitions1" \
		OWRT_FOREIGN_GRUB_FSTEST="$disk_dir/bin/grub-fstest" OWRT_FOREIGN_ZDB="$disk_dir/bin/zdb" sh -eu -c '
		. "$1"
		INSTALL_LOG="$2/install.log"
		TARGET=/dev/sda
		scan_foreign_disks_for_menu
		select_installation_type
		prepare_interactive_foreign_import "disk:${SELECTED_INSTALL_MODE#foreign-disk:}"
		printf "host=%s label=%s\n" "$FOREIGN_HOSTNAME" "$FOREIGN_SOURCE_LABEL"
		cleanup
	' sh "$INSTALLER" "$disk_dir" < "$disk_dir/answers2" > "$disk_dir/history.out" 2>&1 ||
		{ sed -n '1,200p' "$disk_dir/history.out" >&2; fail "Saved configuration import failed"; }
	assert_contains "$disk_dir/history.out" 'host=fw-saved label=/dev/sda3 :: ZFS pool pfSense'
	assert_contains "$disk_dir/history.out" ', saved configuration config-1795000000.xml'
}

# Kea that starts before its VLAN exists still runs during the last ifup event
# and ends a few seconds later. The hotplug script has to start it again.
run_kea_hotplug_smoke() {
	kh_dir="$2"
	mkdir -p "$kh_dir/bin"
	sed -e "s|/etc/init.d/kea|$kh_dir/bin/kea-init|g" -e "s|/var/lock/|$kh_dir/|g" "$1" > "$kh_dir/hotplug"
	printf '#!/bin/sh\ncat "%s/disabled"\n' "$kh_dir" > "$kh_dir/bin/uci"
	# The process seen first ends after two checks; a restarted one stays.
	cat > "$kh_dir/bin/pidof" <<EOF
#!/bin/sh
echo check >> "$kh_dir/checks"
[ -e "$kh_dir/restarted" ] || [ "\$(wc -l < "$kh_dir/checks")" -le 2 ]
EOF
	cat > "$kh_dir/bin/kea-init" <<EOF
#!/bin/sh
[ "\$1" = restart ] || exit 0
echo restart >> "$kh_dir/restarts"
: > "$kh_dir/restarted"
EOF
	printf '#!/bin/sh\nexit 0\n' > "$kh_dir/bin/sleep"
	chmod +x "$kh_dir/bin/uci" "$kh_dir/bin/pidof" "$kh_dir/bin/kea-init" "$kh_dir/bin/sleep"
	: > "$kh_dir/checks"
	: > "$kh_dir/restarts"

	printf '1\n' > "$kh_dir/disabled"
	PATH="$kh_dir/bin:$PATH" ACTION=ifup sh "$kh_dir/hotplug"
	printf '0\n' > "$kh_dir/disabled.new"
	sleep 0.5
	mv "$kh_dir/disabled.new" "$kh_dir/disabled"
	PATH="$kh_dir/bin:$PATH" ACTION=ifdown sh "$kh_dir/hotplug"
	sleep 0.5
	[ ! -s "$kh_dir/checks" ] || fail "The Kea hotplug script must act only on ifup and an enabled Kea"

	PATH="$kh_dir/bin:$PATH" ACTION=ifup sh "$kh_dir/hotplug"
	kh_wait=0
	while [ "$(wc -l < "$kh_dir/checks")" -lt 8 ] && [ "$kh_wait" -lt 100 ]; do
		sleep 0.1
		kh_wait=$((kh_wait + 1))
	done
	sleep 0.5
	[ "$(cat "$kh_dir/restarts")" = restart ] ||
		fail "The hotplug script must start Kea once after it ended"
	[ "$(wc -l < "$kh_dir/checks")" -eq 8 ] || fail "The hotplug script must stop once Kea keeps running"
}

# Phase 3: virtual IPs and the four DHCP/DNS stacks on the mixed-c fixtures.
# Several devices with one reserved address, and one device with two of them:
# Kea and dnsmasq do not start with such entries as they are.
run_shared_reservation_smoke() {
	res_dir="$1/shared"
	mkdir -p "$res_dir"
	python3 -I - "$FIXTURES/pfsense-2.7.2-mixed-c.xml" "$res_dir/config.xml" <<'EOF'
import sys

text = open(sys.argv[1]).read()


def lease(mac, ip, host):
    return f"<staticmap><mac>{mac}</mac><ipaddr>{ip}</ipaddr><hostname>{host}</hostname></staticmap>"


leases = (lease("52:54:00:aa:bb:11", "192.168.1.60", "laptop")
          + lease("52:54:00:aa:bb:12", "192.168.1.60", "laptop-wifi")
          + lease("52:54:00:aa:bb:11", "192.168.1.61", "laptop-old"))
alias = ("<alias><name>BOTH</name><type>network</type><address>192.168.1.0/24 fd00:1::/64</address></alias>"
         "<alias><name>ONLY6</name><type>network</type><address>fd00:2::/64</address></alias>")
nat = "".join(f"<rule><source><network>{a}</network></source><destination><any></any></destination>"
              f"<interface>wan</interface><descr>nat {a}</descr><target></target></rule>" for a in ("BOTH", "ONLY6"))
start = text.index("<staticmap>")
text = text[:start] + leases + text[start:]
text = text.replace("</aliases>", alias + "</aliases>", 1)
begin = text.index("<outbound>")
end = text.index("</outbound>")
text = text[:begin] + "<outbound><mode>hybrid</mode>" + nat + text[end:]
open(sys.argv[2], "w").write(text)
EOF
	for stack in kea dnsmasq; do
		convert analyze --config "$res_dir/config.xml" --inventory "$1/inventory.txt" --out "$res_dir/$stack" \
			--dhcp "$stack" --dns dnsmasq || fail "Shared reservation conversion ($stack) failed"
		assert_contains "$res_dir/$stack/report.txt" 'Outbound NAT "nat ONLY6" on wan: it has no IPv4 address'
	done
	assert_contains "$res_dir/kea/report.txt" 'Reservation 52:54:00:aa:bb:11 -> 192.168.1.61: this device already has 192.168.1.60'
	assert_contains "$res_dir/dnsmasq/report.txt" 'Static lease 52:54:00:aa:bb:12 -> 192.168.1.60: shares one entry (laptop)'
	python3 -I - "$res_dir" <<'EOF' || fail "Shared reservations were converted wrongly"
import json
import sys


def ops(stack):
    return json.load(open(f"{sys.argv[1]}/{stack}/plan.json"))["ops"]


def check(condition, what):
    if not condition:
        raise SystemExit(what)


conf = next(json.loads(o["content"]) for o in ops("kea") if o.get("path") == "/etc/kea/kea-dhcp4.conf")["Dhcp4"]
check(conf["ip-reservations-unique"] is False, "kea: shared address")
for subnet in conf["subnet4"]:
    macs = [r["hw-address"] for r in subnet.get("reservations", [])]
    check(len(macs) == len(set(macs)), "kea: repeated device")
shared = [r["hw-address"] for s in conf["subnet4"] for r in s.get("reservations", []) if r["ip-address"] == "192.168.1.60"]
check(shared == ["52:54:00:aa:bb:11", "52:54:00:aa:bb:12"], "kea: both devices")

hosts = [o["values"] for o in ops("dnsmasq") if o["config"] == "dhcp" and o.get("type") == "host"]
ips = [h["ip"] for h in hosts]
check(len(ips) == len(set(ips)), "dnsmasq: repeated address")
check(next(h for h in hosts if h["ip"] == "192.168.1.60")["mac"] == shared, "dnsmasq: both devices")
names = [o["values"]["name"] for o in ops("dnsmasq") if o["config"] == "dhcp" and o.get("type") == "domain"]
check(any(n.startswith("laptop-wifi") for n in names), "dnsmasq: name of the second device")

for stack in ("kea", "dnsmasq"):
    nat = [o["values"] for o in ops(stack) if o.get("type") == "nat"]
    check([n["src_ip"] for n in nat if n["name"] == "nat BOTH"] == ["192.168.1.0/24"], "nat: IPv4 only")
EOF
}

run_phase3_dhcpdns_smoke() {
	p3_dir="$1/phase3-dhcpdns"
	mkdir -p "$p3_dir"
	write_inventory_c "$p3_dir/inventory.txt"
	write_zoneinfo "$p3_dir/zoneinfo.uc"
	run_shared_reservation_smoke "$p3_dir"

	for product in pfsense-2.7.2 opnsense-26.7; do
		for stack in default dnsmasq-dns dnsmasq-dhcp dnsmasq-both no-luci official; do
			case "$stack" in
				default) set -- ;;
				dnsmasq-dns) set -- --dns dnsmasq ;;
				dnsmasq-dhcp) set -- --dhcp dnsmasq ;;
				dnsmasq-both) set -- --dhcp dnsmasq --dns dnsmasq ;;
				no-luci) set -- --luci-kea no ;;
				official) set -- --unofficial no ;;
			esac
			convert analyze --config "$FIXTURES/$product-mixed-c.xml" --inventory "$p3_dir/inventory.txt" \
				--out "$p3_dir/$product-$stack" --zoneinfo "$p3_dir/zoneinfo.uc" "$@" ||
				fail "Phase 3 conversion ($stack) failed for $product"
		done
		out="$p3_dir/$product-default"
		assert_contains "$out/summary.txt" 'dhcp_source=kea'
		assert_contains "$out/summary.txt" 'dhcp_backend=kea'
		assert_contains "$out/summary.txt" 'luci_kea=yes'
		assert_contains "$out/summary.txt" 'dns_source=unbound'
		assert_contains "$out/summary.txt" 'dns_backend=unbound'
		assert_contains "$out/report.txt" 'Virtual IP 10.0.2.100/24 (ipalias, "printer public") -> additional address on wan.'
		assert_contains "$out/report.txt" 'Virtual IP 192.168.1.230/24 (carp, "lan carp") -> plain address on lan; CARP high availability (VHID 1) is not converted.'
		assert_contains "$out/report.txt" 'Virtual IP 192.168.1.231/32 (proxyarp, "proxy arp host") -> address 192.168.1.231/32 on lan'
		assert_contains "$out/report.txt" 'converted to DNAT and SNAT on the converted virtual IP 10.0.2.100.'
		assert_contains "$out/report.txt" 'DHCP server: Kea as in the source, with luci-app-kea.'
		assert_contains "$out/report.txt" 'DNS domain override corp.example -> Unbound forward zone to 10.99.0.53.'
		assert_contains "$out/report.txt" 'dnsmasq is disabled: Kea serves DHCP, Unbound DNS, and odhcpd router advertisements.'
		for pkg in kea-dhcp4 kea-uci kea-lfc unbound-daemon luci-app-unbound; do
			assert_contains "$out/packages.txt" "required|$pkg"
		done
		assert_contains "$out/packages.txt" 'external|luci-app-kea'
		# CARP: the high availability packages are installed disabled, with
		# Kea's HA hooks where Kea serves DHCP.
		for pkg in keepalived kea-hook-ha kea-hook-lease-cmds; do
			assert_contains "$out/packages.txt" "required|$pkg"
		done
		for pkg in ha-cluster owsync luci-app-ha-cluster; do
			assert_contains "$out/packages.txt" "external|$pkg"
			assert_contains "$p3_dir/$product-dnsmasq-both/packages.txt" "external|$pkg"
		done
		assert_contains "$p3_dir/$product-dnsmasq-both/packages.txt" 'required|keepalived'
		assert_contains "$out/report.txt" 'CARP / high availability: OpenWrt packages installed disabled, settings not converted [ha]'
		assert_contains "$out/report.txt" 'ha-cluster is installed disabled for a cluster set up under Services > High Availability.'
		assert_not_contains "$p3_dir/$product-no-luci/packages.txt" 'luci-app-kea'
		assert_contains "$p3_dir/$product-no-luci/summary.txt" 'luci_kea=no'
		# Without unofficial packages: Kea stays, what needs the others does not.
		assert_contains "$out/report.txt" 'Upgrade this system only with a newer'
		official="$p3_dir/$product-official"
		assert_not_contains "$official/packages.txt" 'external|'
		assert_not_contains "$official/packages.txt" 'keepalived'
		assert_contains "$official/packages.txt" 'required|kea-dhcp4'
		assert_contains "$official/summary.txt" 'dhcp_backend=kea'
		assert_contains "$official/summary.txt" 'luci_kea=no'
		assert_not_contains "$official/plan.json" 'mwan3'
		assert_not_contains "$official/report.txt" 'Upgrade this system only with a newer'
		assert_not_contains "$official/report.txt" '-> mwan3'
		assert_contains "$official/report.txt" 'they need mwan3, an unofficial package, which was declined.'
		assert_contains "$official/report.txt" 'CARP / high availability: not installed: it needs unofficial packages, which were declined [ha]'
		assert_contains "$p3_dir/$product-dnsmasq-both/summary.txt" 'dhcp_backend=dnsmasq'
		assert_contains "$p3_dir/$product-dnsmasq-both/summary.txt" 'dns_backend=dnsmasq'
		assert_not_contains "$p3_dir/$product-dnsmasq-both/packages.txt" 'kea'
		assert_not_contains "$p3_dir/$product-dnsmasq-both/packages.txt" 'unbound'
		assert_contains "$p3_dir/$product-dnsmasq-both/report.txt" 'DNS server: dnsmasq instead of Unbound (selected)'
		assert_contains "$p3_dir/$product-dnsmasq-dhcp/report.txt" 'DHCP server: dnsmasq instead of Kea (selected)'
		assert_contains "$p3_dir/$product-dnsmasq-dhcp/report.txt" 'dnsmasq serves DHCP only; Unbound answers DNS.'
		python3 -I - "$out/plan.json" "$product" > "$p3_dir/$product-kea.txt" <<'EOF' || fail "Kea plan check failed for $2"
import json, sys
plan = json.load(open(sys.argv[1]))
kea = [o for o in plan["ops"] if o.get("op") == "file" and o["path"] == "/etc/kea/kea-dhcp4.conf"]
assert len(kea) == 1 and kea[0]["subst"] is True
conf = json.loads(kea[0]["content"])["Dhcp4"]
for s in conf["subnet4"]:
    assert s["interface"], s
    print(s["subnet"], s["interface"], " ".join(p["pool"] for p in s["pools"]),
          " ".join(r["hw-address"] + "=" + r["ip-address"] for r in s.get("reservations", [])))
assert "name" not in conf["lease-database"]
assert conf["loggers"][0]["output-options"] == [{"output": "syslog"}]
ifc = conf["interfaces-config"]
# A LAN cable that is plugged in long after boot must still bring DHCP up,
# and the endless retries must not fill the log.
assert ifc["service-sockets-max-retries"] == 2147483647 and ifc["service-sockets-retry-wait-time"] == 5000, ifc
assert {l["name"]: l["severity"] for l in conf["loggers"]} == {"kea-dhcp4": "INFO", "kea-dhcp4.dhcpsrv": "ERROR"}
# One socket per device: Kea listens on the router's own address, not on
# every address (virtual IPs included) of the device.
assert all("/" in i for i in ifc["interfaces"]), ifc
print("listen", " ".join(ifc["interfaces"]))
svc = [o for o in plan["ops"] if o.get("op") == "service"]
print("service", " ".join(o["name"] + ":" + o["action"] for o in svc))
EOF
		assert_contains "$p3_dir/$product-kea.txt" '192.168.1.0/24 br-lan 192.168.1.100 - 192.168.1.199 52:54:00:aa:bb:01=192.168.1.50'
		assert_contains "$p3_dir/$product-kea.txt" '10.10.10.0/24 ${port:igb1}.10 10.10.10.100 - 10.10.10.150'
		assert_contains "$p3_dir/$product-kea.txt" 'service dnsmasq:disable'
		assert_contains "$p3_dir/$product-kea.txt" 'listen br-lan/192.168.1.1 ${port:igb1}.10/10.10.10.1'
		# Multi-WAN with mwan3.
		assert_contains "$out/report.txt" 'Gateway WAN_DHCP -> mwan3 interface wan: tracks 10.0.2.2 every 1 s, latency 200/500 ms, loss 10/20 %.'
		assert_contains "$out/report.txt" 'Gateway WAN2_DHCP -> mwan3 interface opt9: tracks 10.9.0.2'
		assert_contains "$out/report.txt" 'Gateway group WANFAILOVER (WAN then WAN2, trigger down) -> mwan3 policy wanfailover: 2 member(s) in 2 tier(s).'
		assert_contains "$out/report.txt" 'Gateway group WANBALANCE (WAN and WAN2 weighted, trigger downloss) -> mwan3 policy wanbalance: 2 member(s) in 1 tier(s).'
		assert_contains "$out/report.txt" 'Rule "Cloudflare via balance" gateway WANBALANCE -> mwan3 rule(s) from lan via policy wanbalance.'
		assert_contains "$out/report.txt" 'Rule "IOT via WAN2" gateway WAN2_DHCP -> mwan3 rule(s) from opt5 via policy opt9_only.'
		assert_contains "$out/packages.txt" 'external|mwan3'
		assert_contains "$out/packages.txt" 'external|luci-app-mwan3'
		assert_not_contains "$out/report.txt" 'policy routing via'
		# IPsec, SQM, and simple services.
		assert_contains "$out/report.txt" 'Rule "IPsec any" on enc0 -> 2 fw4 rule(s).'
		assert_contains "$out/report.txt" 'IPsec: IKE (UDP 500/4500) and ESP from 1 peer(s) are allowed'
		assert_contains "$out/report.txt" 'Bandwidth on wan -> SQM CAKE: download 50000 kbit/s, upload 10000 kbit/s.'
		assert_contains "$out/report.txt" 'LLDP -> lldpd on lan, opt6.'
		assert_contains "$out/report.txt" 'Wake-on-LAN entry 52:54:00:aa:bb:01 ("nas") -> etherwake target.'
		assert_contains "$out/report.txt" 'Remote syslog 192.168.1.60:514 (udp) -> system log forwarding.'
		assert_contains "$out/report.txt" 'mDNS reflection -> Avahi reflector between lan, opt5'
		for pkg in strongswan-swanctl strongswan-mod-openssl sqm-scripts kmod-sched-cake snmpd-nossl lldpd etherwake \
			avahi-nodbus-daemon; do
			assert_contains "$out/packages.txt" "required|$pkg"
		done
		assert_contains "$out/packages.txt" 'external-recommended|cake-autorate-rs'
		# The pre-shared key is stored in hexadecimal form only.
		assert_not_contains "$out/plan.json" 'fixture-psk-not-secret'
		assert_contains "$out/plan.json" '"pre_shared_key": "0x666978747572652d70736b2d6e6f742d736563726574"'
	done
	assert_contains "$p3_dir/pfsense-2.7.2-default/report.txt" 'IPsec "to opnsense" to 172.31.255.2 -> strongSwan remote r_to_opnsense (ikev2, pre-shared key, 1 tunnel(s)).'
	assert_contains "$p3_dir/pfsense-2.7.2-default/report.txt" 'child "bridge to opnsense": 10.70.0.0/24 <-> 10.71.0.0/24 (aes256-sha256-modp2048).'
	assert_contains "$p3_dir/opnsense-26.7-default/report.txt" 'IPsec "to pfsense" to 172.31.255.1 -> strongSwan remote r_to_pfsense (ikev2, pre-shared key, 1 tunnel(s)).'
	assert_contains "$p3_dir/pfsense-2.7.2-default/report.txt" 'SNMP -> snmpd on UDP:192.168.1.1:161'
	assert_contains "$p3_dir/opnsense-26.7-default/report.txt" 'SNMP -> snmpd on UDP:161,UDP6:161'
	assert_not_contains "$p3_dir/opnsense-26.7-default/report.txt" "ENC0"
	assert_contains "$p3_dir/pfsense-2.7.2-default/report.txt" 'Default gateway WANFAILOVER -> mwan3 default rule with policy wanfailover.'
	assert_contains "$p3_dir/opnsense-26.7-default/report.txt" 'Default gateway switching -> mwan3 policy default_switch ordered by gateway priority.'
	# Without groups or rules with a gateway there is no mwan3 configuration.
	assert_not_contains "$1/convert/pfsense-2.7.2/packages.txt" 'mwan3'

	# OPNsense: two pools in one subnet, DNS over TLS, no registration of names.
	assert_contains "$p3_dir/opnsense-26.7-kea.txt" '10.10.10.100 - 10.10.10.150 10.10.10.200 - 10.10.10.210'
	assert_contains "$p3_dir/opnsense-26.7-default/report.txt" 'DNS domain override secure.example -> Unbound forward zone to 9.9.9.9 over TLS (dns.quad9.net).'
	assert_contains "$p3_dir/opnsense-26.7-dnsmasq-dhcp/report.txt" 'DHCP 10.10.10.100-10.10.10.150 on opt5 -> start 100, limit 51.'
	assert_contains "$p3_dir/opnsense-26.7-dnsmasq-dhcp/report.txt" 'DHCP 10.10.10.200-10.10.10.210 on opt5: additional range ignored'
	assert_not_contains "$p3_dir/opnsense-26.7-dnsmasq-dhcp/report.txt" 'Kea DHCP: not converted'
	# pfSense registers static DHCP names: the reservation reaches DNS.
	assert_contains "$p3_dir/pfsense-2.7.2-default/report.txt" 'Unbound local data: 2 host record(s).'
	assert_contains "$p3_dir/opnsense-26.7-default/report.txt" 'Unbound local data: 1 host record(s).'
	assert_contains "$p3_dir/pfsense-2.7.2-dnsmasq-dns/report.txt" 'DHCP reservation name nas.lab.example -> 192.168.1.50 in local DNS.'
	assert_not_contains "$p3_dir/opnsense-26.7-dnsmasq-dns/report.txt" 'DHCP reservation name'
	# Static mappings reach dnsmasq DNS only where the source registered them.
	python3 -I -c 'import json,sys; ops=json.load(open(sys.argv[1]))["ops"]; print([o["values"].get("dns") for o in ops if o.get("type")=="host" and o.get("config")=="dhcp"])' \
		"$p3_dir/pfsense-2.7.2-dnsmasq-both/plan.json" > "$p3_dir/pf-hosts.txt"
	python3 -I -c 'import json,sys; ops=json.load(open(sys.argv[1]))["ops"]; print([o["values"].get("dns") for o in ops if o.get("type")=="host" and o.get("config")=="dhcp"])' \
		"$p3_dir/opnsense-26.7-dnsmasq-both/plan.json" > "$p3_dir/opn-hosts.txt"
	assert_contains "$p3_dir/pf-hosts.txt" "['1']"
	assert_contains "$p3_dir/opn-hosts.txt" "[None]"

	# Apply the default stack (Kea + Unbound) of the pfSense source.
	ap="$p3_dir/apply"
	mkdir -p "$ap/root/etc/config" "$ap/save" "$ap/state"
	cp "$FIXTURES/openwrt-defaults/network" "$FIXTURES/openwrt-defaults/dhcp" \
		"$FIXTURES/openwrt-defaults/firewall" "$FIXTURES/openwrt-defaults/system" "$ap/root/etc/config/"
	printf '%s\n' 'root:x:0:0:root:/root:/bin/ash' > "$ap/root/etc/passwd"
	printf '%s\n' 'root:::0:99999:7:::' > "$ap/root/etc/shadow"
	printf '%s\n' 'root:x:0:' > "$ap/root/etc/group"
	cp "$p3_dir/pfsense-2.7.2-default/plan.json" "$ap/state/"
	# shellcheck disable=SC2046 # One MAC per field.
	write_sysfs "$ap/sys" $(cut -d'|' -f2 "$FIXTURES/openwrt-25.12.5-mixed-c-sysfs-nics.txt")
	"$UCODE" -S -- "$FOREIGN_DIR/apply.uc" "$ap/state/plan.json" --confdir "$ap/root/etc/config" \
		--savedir "$ap/save" --sysfs "$ap/sys" --root "$ap/root" > "$ap/run.out" 2>&1 ||
		fail "Phase 3 applier failed"
	[ -f "$ap/state/applied" ] || { cat "$ap/run.out" >&2; fail "Phase 3 applier did not finish"; }
	assert_contains "$ap/run.out" 'service dnsmasq: disabled'
	assert_contains "$ap/root/etc/kea/kea-dhcp4.conf" '"interface": "br-lan"'
	assert_contains "$ap/root/etc/kea/kea-dhcp4.conf" '"eth5.10"'
	assert_not_contains "$ap/root/etc/kea/kea-dhcp4.conf" '${port:'
	[ "$(stat -c %a "$ap/root/etc/hotplug.d/iface/90-owrt-foreign-kea")" = "755" ] ||
		fail "The Kea hotplug script must be executable"
	assert_contains "$ap/root/etc/hotplug.d/iface/90-owrt-foreign-kea" '/etc/init.d/kea restart'
	run_kea_hotplug_smoke "$ap/root/etc/hotplug.d/iface/90-owrt-foreign-kea" "$ap/kea-hotplug"
	assert_contains "$ap/root/etc/unbound/unbound_srv.conf" 'local-data: "printer.lab.example. 300 IN A 192.168.1.60"'
	assert_contains "$ap/root/etc/unbound/unbound_srv.conf" 'local-data: "nas.lab.example. 300 IN A 192.168.1.50"'
	uci_show "$ap/root/etc/config" kea > "$ap/kea.out"
	assert_contains "$ap/kea.out" "kea.dhcp4.disabled='0'"
	uci_show "$ap/root/etc/config" unbound > "$ap/unbound.out"
	assert_contains "$ap/unbound.out" "dhcp_link='none'"
	assert_contains "$ap/unbound.out" "validator='1'"
	assert_contains "$ap/unbound.out" "zone_name='corp.example.'"
	uci_show "$ap/root/etc/config" mwan3 > "$ap/mwan3.out"
	assert_contains "$ap/mwan3.out" "mwan3.wan.track_ip='10.0.2.2'"
	assert_contains "$ap/mwan3.out" "mwan3.wanfailover.use_member='wan_m1_w3' 'opt9_m2_w2'"
	assert_contains "$ap/mwan3.out" "mwan3.wanbalance.use_member='wan_m1_w3' 'opt9_m1_w2'"
	assert_contains "$ap/mwan3.out" "mwan3.default_rule_v4.use_policy='wanfailover'"
	assert_contains "$ap/mwan3.out" "mwan3.r_Cloudflare.dest_ip='1.1.1.1'"
	assert_contains "$ap/mwan3.out" "mwan3.r_IOT_via_WA.src_iface='opt5'"
	uci_show "$ap/root/etc/config" ipsec > "$ap/ipsec.out"
	assert_contains "$ap/ipsec.out" "ipsec.r_to_opnsense.gateway='172.31.255.2'"
	assert_contains "$ap/ipsec.out" "ipsec.r_to_opnsense.local_ip='172.31.255.1'"
	assert_contains "$ap/ipsec.out" "ipsec.r_to_opnsense.tunnel='t_bridge_to_opnsense'"
	assert_contains "$ap/ipsec.out" "ipsec.t_bridge_to_opnsense.remote_subnet='10.71.0.0/24'"
	assert_contains "$ap/ipsec.out" "ipsec.p_aes256_sha256_prfsha256_modp2048.prf_algorithm='prfsha256'"
	uci_show "$ap/root/etc/config" sqm > "$ap/sqm.out"
	assert_contains "$ap/sqm.out" "sqm.wan.interface='eth4'"
	assert_contains "$ap/sqm.out" "sqm.wan.download='50000'"
	assert_contains "$ap/sqm.out" "sqm.wan.script='piece_of_cake.qos'"
	uci_show "$ap/root/etc/config" snmpd > "$ap/snmpd.out"
	assert_contains "$ap/snmpd.out" "snmpd.public.community='fixture-community'"
	assert_contains "$ap/snmpd.out" "agentaddress='UDP:192.168.1.1:161'"
	uci_show "$ap/root/etc/config" lldpd > "$ap/lldpd.out"
	assert_contains "$ap/lldpd.out" "interface='lan' 'opt6'"
	uci_show "$ap/root/etc/config" etherwake > "$ap/etherwake.out"
	assert_contains "$ap/etherwake.out" "mac='52:54:00:aa:bb:01'"
	assert_contains "$ap/etherwake.out" "interface='br-lan'"
	uci_show "$ap/root/etc/config" system > "$ap/system.out"
	assert_contains "$ap/system.out" "log_ip='192.168.1.60'"
	assert_contains "$ap/system.out" "system.ntp.enable_server='1'"
	assert_contains "$ap/system.out" "system.ntp.server='0.pool.ntp.org' '1.pool.ntp.org'"
	assert_contains "$ap/root/etc/avahi/avahi-daemon.conf" 'allow-interfaces=br-lan,eth5.10'
	assert_contains "$ap/root/etc/avahi/avahi-daemon.conf" 'enable-reflector=yes'
	uci_show "$ap/root/etc/config" network > "$ap/network.out"
	assert_contains "$ap/network.out" "network.lan.ipaddr='192.168.1.1/24' '192.168.1.231/32' '192.168.1.230/24'"
	assert_not_contains "$ap/network.out" "network.lan.netmask"
	assert_contains "$ap/network.out" "network.wan_vip.device='@wan'"
	assert_contains "$ap/network.out" "network.wan_vip.ipaddr='10.0.2.100/24'"
	uci_show "$ap/root/etc/config" dhcp > "$ap/dhcp.out"
	assert_contains "$ap/dhcp.out" "dhcp.lan.dhcpv4='disabled'"
	assert_contains "$ap/dhcp.out" "dhcp.lan.ra='server'"
	uci_show "$ap/root/etc/config" firewall > "$ap/firewall.out"
	assert_contains "$ap/firewall.out" "network='wan' 'wan6' 'wan_vip'"
	assert_contains "$ap/firewall.out" ".name='Allow-DHCP-opt5'"
	assert_contains "$ap/firewall.out" "firewall.@zone[0].name='ipsec'"
	assert_contains "$ap/firewall.out" "firewall.@zone[0].subnet='10.71.0.0/24'"
	assert_contains "$ap/firewall.out" ".name='Allow-IPsec-ESP'"
	assert_contains "$ap/firewall.out" ".name='IPsec-no-NAT'"
	# fw4 ignores nat and redirect sections with a list where it takes one value.
	for fw_plan in "$p3_dir"/*/plan.json; do
		python3 -I -c 'import json, sys
single = ("src", "src_ip", "src_dip", "src_port", "src_dport", "dest", "dest_ip", "dest_port", "snat_ip", "snat_port", "device")
for o in json.load(open(sys.argv[1]))["ops"]:
    if o.get("config") == "firewall" and o.get("type") in ("nat", "redirect"):
        for k in single:
            if isinstance(o["values"].get(k), list):
                raise SystemExit("%s %s: %s is a list" % (o["type"], o["values"].get("name"), k))' \
			"$fw_plan" || fail "fw4 would ignore a NAT section of $fw_plan"
	done
	for kept in /etc/hotplug.d/iface/90-owrt-foreign-kea /etc/owrt-installer/foreign/report.txt \
		/etc/owrt-installer/foreign/applied /etc/owrt-installer/foreign/packages-installed.txt /home/netops/.ssh; do
		grep -Fqx "$kept" "$ap/root/etc/sysupgrade.conf" || fail "sysupgrade would not keep $kept"
	done
	assert_not_contains "$ap/root/etc/sysupgrade.conf" "source-config.xml"
	assert_contains "$ap/firewall.out" ".name='Allow-mDNS-opt5'"
}

# The installer runs on OpenWrt's BusyBox, whose tr has no character
# classes. Run the text helpers with the target's own applets when an
# ImageBuilder root is available.
run_busybox_smoke() {
	bb_root="$(find "$BUILD_DIR/" -maxdepth 4 -type d -path '*/target-x86_64_musl/root-x86' 2>/dev/null | head -n 1)"
	if [ -z "$bb_root" ] || [ ! -x "$bb_root/bin/busybox" ] || [ ! -e "$bb_root/lib/ld-musl-x86_64.so.1" ]; then
		printf '%s\n' "SKIP: OpenWrt BusyBox root not built; BusyBox checks skipped" >&2
		return 0
	fi
	bb_dir="$1/busybox"
	mkdir -p "$bb_dir/bin"
	for applet in awk sed tr sort head grep cut wc cat; do
		printf '#!/bin/sh\nexec "%s" --library-path "%s" "%s" %s "$@"\n' "$bb_root/lib/ld-musl-x86_64.so.1" \
			"$bb_root/lib:$bb_root/usr/lib" "$bb_root/bin/busybox" "$applet" > "$bb_dir/bin/$applet"
		chmod 0755 "$bb_dir/bin/$applet"
	done
	printf '%s\n' 'echo config-1795029305.6599.xml config-1795150013.0492.xml backup.cache  config-1795149954.xml' \
		> "$bb_dir/bin/grub-fstest"
	printf '%s\n' '1|/dev/sdb1|vfat|a/config.xml|STICK|' '2|/dev/sdb3|vfat|foreign-config/z.xml|OWRT_CONFIG|' \
		'3|/dev/sdb1|vfat|b/config.xml|STICK|' '4|/dev/sdb3|vfat|foreign-config/a.xml|OWRT_CONFIG|' > "$bb_dir/files"
	chmod 0755 "$bb_dir/bin/grub-fstest"
	printf '%s\n' '[1] igb0: Ethernet address: 52:54:00:0C:00:01' \
		'<13>1 2026-11-20T06:26:31+02:00 fw kernel - - [meta sequenceId="1"] <6>[1] vtnet1: Ethernet address: 52:54:00:0c:00:09' \
		> "$bb_dir/boot.log"
	mkdir -p "$bb_dir/crypt"
	printf '%s\n' 'cipher=AES-256-CBC' 'hash=SHA512' 'pbkdf2=100000' > "$bb_dir/crypt/headers"
	PATH="$bb_dir/bin:$PATH" OWRT_FOREIGN_GRUB_FSTEST="$bb_dir/bin/grub-fstest" sh -eu -c '
		. "$1"
		foreign_disk_extract_macs "$2/boot.log"
		foreign_disk_ufs_list /dev/null conf/backup | foreign_disk_history_names | tr "\n" " "
		echo
		foreign_import_owrt_config_first "$2/files" | cut -d"|" -f1,4 | tr "\n" " "
		echo
		FOREIGN_CRYPT_DIR="$2/crypt"
		foreign_import_crypt_candidates
	' sh "$FOREIGN_LIB" "$bb_dir" > "$bb_dir/out" 2>&1 || { cat "$bb_dir/out" >&2; fail "BusyBox helper run failed"; }
	assert_contains "$bb_dir/out" 'igb0|52:54:00:0c:00:01'
	assert_contains "$bb_dir/out" 'vtnet1|52:54:00:0c:00:09'
	assert_contains "$bb_dir/out" '1795150013|config-1795150013.0492.xml 1795149954|config-1795149954.xml 1795029305|config-1795029305.6599.xml '
	assert_contains "$bb_dir/out" '1|foreign-config/z.xml 2|foreign-config/a.xml 3|a/config.xml 4|b/config.xml '
	assert_contains "$bb_dir/out" 'aes-256-cbc|sha512|100000'
}

write_inventory_c() {
	awk -F'|' '{ print $1 "|" $2 "|" $2 "|" $3 "|/sys/devices/" $6 "|" $5 "|1" }' \
		"$FIXTURES/openwrt-25.12.5-mixed-c-sysfs-nics.txt" > "$1"
}

run_util_smoke() {
	util_dir="$1/util"
	mkdir -p "$util_dir"
	cat > "$util_dir/check.uc" <<EOF
import { ident, unique_ident, int_in, port_list, addr_or_cidr } from '$FOREIGN_DIR/util.uc';
let used = {};
printf('%J\\n', [
	ident('WAN_DHCP gateway (primary)', 15), ident('1st-group', 15), ident('!!!', 15),
	unique_ident('wan_dhcp_gateway_group', 15, used), unique_ident('wan_dhcp_gateway_group', 15, used),
	unique_ident('', 15, used, 'gw'),
	int_in('10', 1, 256), int_in('0', 1, 256), int_in('x', 1, 2), int_in(300, 1, 256),
	port_list('80,443 8000:8080'), port_list('70000'), port_list('20-10'), port_list('1;flush'),
	addr_or_cidr('10.0.0.0/8', 'ipv4'), addr_or_cidr('10.0.0.0/8', 'ipv6'), addr_or_cidr('10.0.0.1;flush', null),
]);
EOF
	"$UCODE" -S -- "$util_dir/check.uc" > "$util_dir/run.out" 2>&1 || fail "Validation helper smoke failed"
	assert_contains "$util_dir/run.out" '[ "WAN_DHCP_gatewa", "st_group", "", "wan_dhcp_gatewa", "wan_dhcp_gate_2", "gw", 10, null, null, null, "80 443 8000-8080", null, null, null, "10.0.0.0/8", null, null ]'
}

# Every feature referenced by the package catalog must be defined, and every
# bundled feature must be one that the converter can need.
run_catalog_smoke() {
	cat_dir="$1/catalog"
	mkdir -p "$cat_dir"
	cat > "$cat_dir/check.uc" <<EOF
import { readfile, stat } from 'fs';
let c = json(readfile('$FOREIGN_DIR/catalog.json'));
let bad = [];
for (let f in c.bundle) if (!c.features[f]) push(bad, 'bundle:' + f);
for (let section in [ 'core', 'pfsense', 'opnsense' ])
	for (let name, e in c[section]) {
		if (!(e.status in keys(c.statuses))) push(bad, section + ':' + name + ':status');
		if (e.feature && !c.features[e.feature]) push(bad, section + ':' + name + ':' + e.feature);
	}
for (let f, e in c.features)
	for (let p in e.external ?? []) if (!c.external[p]) push(bad, 'external:' + p);
// Every patch that the catalog names must be in the tree.
for (let name, e in c.external)
	for (let p in e.patches ?? [])
		if (!stat('$PROJECT_DIR/packages/external-patches/' + name + '/' + p)) push(bad, 'patch:' + name + '/' + p);
// FOREIGN_PACKAGE_MAP.md is generated from the catalog and must list every entry.
let doc = readfile('$PROJECT_DIR/FOREIGN_PACKAGE_MAP.md') ?? '';
for (let section in [ 'pfsense', 'opnsense', 'external' ])
	for (let name in keys(c[section]))
		if (index(doc, '\`' + name + '\`') < 0) push(bad, 'doc:' + name);
print(length(bad) ? 'BAD ' + join(' ', bad) : 'catalog ok', '\n');
EOF
	"$UCODE" -S -- "$cat_dir/check.uc" > "$cat_dir/run.out" 2>&1 || fail "Catalog check failed"
	assert_contains "$cat_dir/run.out" 'catalog ok'
}

[ -r "$INSTALLER" ] || fail "Installer not found: $INSTALLER"
"$PROJECT_DIR/scripts/bootstrap-ucode-host.sh" || fail "Could not prepare the host ucode interpreter"
[ -x "$UCODE" ] || fail "Host ucode is missing: $UCODE"

suite_work_dir="$(mktemp -d "$TMPDIR/owrt-foreign-import-smoke.XXXXXX")"
trap 'rm -rf "$suite_work_dir"' EXIT INT TERM

run_parser_smoke "$suite_work_dir"
run_detect_smoke "$suite_work_dir"
run_convert_smoke "$suite_work_dir"
run_apply_smoke "$suite_work_dir"
run_util_smoke "$suite_work_dir"
run_catalog_smoke "$suite_work_dir"
run_phase2_convert_smoke "$suite_work_dir"
run_phase2_apply_smoke "$suite_work_dir"
run_packages_smoke "$suite_work_dir"
run_cli_smoke "$suite_work_dir"
run_installer_smoke "$suite_work_dir"
run_crypt_smoke "$suite_work_dir"
run_disk_smoke "$suite_work_dir"
run_phase3_dhcpdns_smoke "$suite_work_dir"
run_busybox_smoke "$suite_work_dir"
run_mode_switch_smoke "$suite_work_dir"

printf 'Foreign configuration import smoke tests passed.\n'
