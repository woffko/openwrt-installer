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

run_convert_smoke() {
	conv_dir="$1/convert"
	mkdir -p "$conv_dir"
	write_inventory "$conv_dir/inventory.txt"
	write_zoneinfo "$conv_dir/zoneinfo.uc"

	for product in pfsense-2.7.2 opnsense-26.7; do
		out="$conv_dir/$product"
		convert analyze --config "$FIXTURES/$product-mixed-a.xml" --inventory "$conv_dir/inventory.txt" \
			--out "$out" --zoneinfo "$conv_dir/zoneinfo.uc" --sha256 abc --source "$product.xml" ||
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
EOF
	OWRT_UI_MODE=line TERM=dumb TMPDIR="$cli_dir" sh "$INSTALLER" --help > "$cli_dir/help" 2>&1 ||
		fail "Installer --help failed"
	assert_contains "$cli_dir/help" '--import-foreign'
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
		assert_contains "$out/packages.txt" 'recommended|haproxy'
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
		"$pkg_dir/bundle/base" "$pkg_dir/bundle/kmods"
	printf 'adb\n' > "$pkg_dir/bundle/base/packages.adb"
	printf 'adb\n' > "$pkg_dir/bundle/kmods/packages.adb"
	printf '%s\n' 'required|kmod-wireguard' 'required|wireguard-tools' 'required|bad;name' \
		'required|not-bundled' 'recommended|haproxy' > "$pkg_dir/work/out/packages.txt"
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
	assert_contains "$pkg_dir/run.out" 'could not be installed offline: not-bundled'
	assert_contains "$pkg_dir/apk-calls" "IPKG_INSTROOT=$pkg_dir/root"
	assert_contains "$pkg_dir/apk-calls" "--repositories-file /dev/null --repository $pkg_dir/bundle/base/packages.adb --repository $pkg_dir/bundle/kmods/packages.adb --network=no --cache=no --preserve-env --force-no-chroot add"
	assert_not_contains "$pkg_dir/apk-calls" 'bad;name'
	assert_not_contains "$pkg_dir/apk-calls" 'haproxy'
	state="$pkg_dir/root/etc/owrt-installer/foreign"
	assert_contains "$state/packages-installed.txt" 'kmod-wireguard'
	assert_contains "$state/packages-installed.txt" 'wireguard-tools'
	assert_contains "$state/packages-pending.txt" 'not-bundled'
	assert_contains "$state/report.txt" 'NOT installed: not-bundled'
	assert_contains "$state/report.txt" 'apk update && apk add not-bundled'
}

# Every feature referenced by the package catalog must be defined, and every
# bundled feature must be one that the converter can need.
run_catalog_smoke() {
	cat_dir="$1/catalog"
	mkdir -p "$cat_dir"
	cat > "$cat_dir/check.uc" <<EOF
import { readfile } from 'fs';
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
run_catalog_smoke "$suite_work_dir"
run_phase2_convert_smoke "$suite_work_dir"
run_phase2_apply_smoke "$suite_work_dir"
run_packages_smoke "$suite_work_dir"
run_cli_smoke "$suite_work_dir"
run_installer_smoke "$suite_work_dir"
run_mode_switch_smoke "$suite_work_dir"

printf 'Foreign configuration import smoke tests passed.\n'
