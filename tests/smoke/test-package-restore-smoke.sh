#!/bin/sh
# The target image brings back the packages of an import after an upgrade.

set -eu

PROJECT_DIR="$(CDPATH='' cd -- "$(dirname "$0")/../.." && pwd)"
SCRIPT="$PROJECT_DIR/files-target/usr/libexec/owrt-installer-restore-packages"
INIT="$PROJECT_DIR/files-target/etc/init.d/owrt-installer-packages"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/owrt-restore.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT HUP INT TERM

fail() {
	printf 'FAIL: %s\n' "$*" >&2
	exit 1
}

# apk with one state directory. "add" is one transaction: an unknown name or an
# untrusted file without --allow-untrusted fails all of it.
cat > "$WORK/apk" <<'EOS'
#!/bin/sh
trusted=0 names="" verb=""
while [ "$#" -gt 0 ]; do
	case "$1" in
		--repositories-file|--repository) shift ;;
		--allow-untrusted) trusted=1 ;;
		info|add) verb="$1" ;;
		-*) ;;
		*) names="$names $1" ;;
	esac
	shift
done
if [ "$verb" = info ]; then
	for n in $names; do [ -e "$APK_STATE/installed/$n" ] || exit 1; done
	exit 0
fi
echo "add$names" >> "$APK_STATE/calls"
for n in $names; do
	case "$n" in
		/*) [ "$trusted" = 1 ] || exit 1 ;;
		*) [ -e "$APK_STATE/available/$n" ] || exit 1 ;;
	esac
done
for n in $names; do n="${n##*/}"; : > "$APK_STATE/installed/${n%-1.0-r1.apk}"; done
EOS
cat > "$WORK/reboot" <<'EOS'
#!/bin/sh
echo reboot >> "$APK_STATE/reboots"
EOS
chmod +x "$WORK/apk" "$WORK/reboot"

new_case() {
	c="$WORK/$1"
	mkdir -p "$c/state" "$c/bundle/feed" "$c/bundle/external" "$c/apk/installed" "$c/apk/available"
	printf 'openwrt_version=25.12.7\n' > "$c/bundle/bundle.txt"
	printf 'index\n' > "$c/bundle/feed/packages.adb"
	printf 'package\n' > "$c/bundle/external/luci-app-kea-1.0-r1.apk"
	printf 'luci-app-kea|luci-app-kea-1.0-r1.apk|%s|kea-dhcp4\n' \
		"$(sha256sum "$c/bundle/external/luci-app-kea-1.0-r1.apk" | awk '{ print $1 }')" \
		> "$c/bundle/external/manifest.txt"
	printf 'kea-dhcp4\nunbound-daemon\nluci-app-kea\n' > "$c/state/packages-installed.txt"
	: > "$c/state/packages-pending.txt"
	: > "$c/apk/available/kea-dhcp4"
	: > "$c/apk/available/unbound-daemon"
	: > "$c/apk/reboots"
	: > "$c/apk/calls"
	mkdir -p "$c/init.d"
}

restore() {
	APK_STATE="$c/apk" OWRT_RESTORE_STATE_DIR="$c/state" OWRT_RESTORE_BUNDLE_DIR="$c/bundle" \
		OWRT_RESTORE_MARKER="$c/marker" OWRT_RESTORE_APK="$WORK/apk" \
		OWRT_RESTORE_REBOOT="$WORK/reboot" OWRT_RESTORE_CONSOLE="$c/console" \
		OWRT_RESTORE_INIT_DIR="$c/init.d" sh "$SCRIPT" "$@"
}

reboots() {
	wc -l < "$c/apk/reboots" | tr -d ' '
}

new_case upgraded
# The import turned the sample service of the haproxy package off.
# shellcheck disable=SC2016 # The generated script expands $1.
printf '#!/bin/sh\necho "$1" >> "%s/haproxy-calls"\n' "$c" > "$c/init.d/haproxy"
cp "$c/init.d/haproxy" "$c/init.d/haproxy-advanced"
chmod +x "$c/init.d/haproxy" "$c/init.d/haproxy-advanced"
restore --check || fail "an upgraded system with an import must install its packages"
restore || fail "restoring the packages failed: $(cat "$c/state/packages-restore.log")"
for name in kea-dhcp4 unbound-daemon luci-app-kea; do
	[ -e "$c/apk/installed/$name" ] || fail "$name was not installed"
done
[ "$(wc -l < "$c/apk/calls")" -eq 2 ] || fail "expected one official and one external transaction"
[ "$(reboots)" = 1 ] || fail "the router must restart once after the installation"
[ "$(cat "$c/haproxy-calls")" = disable ] || fail "the sample service of haproxy must be off again"
[ ! -s "$c/state/packages-pending.txt" ] || fail "no package may be pending"
grep -q 'restarting' "$c/console" || fail "the console does not say what happens"
restore --check && fail "the next boot must not install or restart again"

# A package that the user removes later stays removed until the next upgrade.
rm "$c/apk/installed/unbound-daemon"
restore --check && fail "a removed package came back without an upgrade"

new_case fresh
for name in kea-dhcp4 unbound-daemon luci-app-kea; do : > "$c/apk/installed/$name"; done
restore --check && fail "a new installation has nothing to restore"
[ -e "$c/marker" ] || fail "the first boot of a new installation must be recorded"

# A package that the previous image did not have is tried again.
new_case formerly-pending
: > "$c/apk/installed/kea-dhcp4"
: > "$c/apk/installed/luci-app-kea"
printf 'kea-dhcp4\nluci-app-kea\n' > "$c/state/packages-installed.txt"
printf 'unbound-daemon\n' > "$c/state/packages-pending.txt"
restore --check || fail "a pending package must be tried with a new image"
restore || fail "the pending package was not installed"
[ ! -s "$c/state/packages-pending.txt" ] || fail "an installed package stayed pending"
[ "$(tr '\n' ' ' < "$c/state/packages-installed.txt")" = "kea-dhcp4 luci-app-kea unbound-daemon " ] ||
	fail "the package list is wrong: $(cat "$c/state/packages-installed.txt")"

new_case unavailable
rm "$c/apk/available/unbound-daemon"
restore || fail "one missing package must not stop the others"
for name in kea-dhcp4 luci-app-kea; do
	[ -e "$c/apk/installed/$name" ] || fail "$name was not installed"
done
[ "$(cat "$c/state/packages-pending.txt")" = unbound-daemon ] || fail "the missing package is not reported"
[ "$(reboots)" = 1 ] || fail "a partial installation must restart once"
restore --check && fail "a partial installation must not repeat at every boot"

new_case damaged
printf 'changed\n' >> "$c/bundle/external/luci-app-kea-1.0-r1.apk"
restore || fail "a damaged external package must not stop the others"
[ ! -e "$c/apk/installed/luci-app-kea" ] || fail "a package with a wrong checksum was installed"

new_case nothing-works
rm "$c/apk/available/"*
rm "$c/bundle/external/luci-app-kea-1.0-r1.apk"
restore && fail "a failed restore must report an error"
[ "$(reboots)" = 0 ] || fail "a failed restore must not restart the router"
restore --check && fail "a failed restore must not repeat at every boot"

new_case read-only
c_marker_dir="$c/missing-directory"
APK_STATE="$c/apk" OWRT_RESTORE_STATE_DIR="$c/state" OWRT_RESTORE_BUNDLE_DIR="$c/bundle" \
	OWRT_RESTORE_MARKER="$c_marker_dir/marker" OWRT_RESTORE_APK="$WORK/apk" \
	OWRT_RESTORE_REBOOT="$WORK/reboot" OWRT_RESTORE_CONSOLE="$c/console" \
		OWRT_RESTORE_INIT_DIR="$c/init.d" sh "$SCRIPT" &&
	fail "a result that cannot be recorded must be an error"
[ "$(reboots)" = 0 ] || fail "without a record a restart could repeat forever"
grep -q 'could not record' "$c/console" || fail "the console does not name the missing record"

new_case no-import
rm "$c/state/packages-installed.txt"
restore --check && fail "a system without an import needs no packages"
[ ! -s "$c/apk/calls" ] || fail "a system without an import must not call apk"

new_case bad-name
printf '%s\n' '--root=/x' 'a b;c' >> "$c/state/packages-installed.txt"
restore || fail "invalid names must be skipped"
grep -q -e '--root\|;c' "$c/apk/calls" && fail "an invalid package name reached apk"

grep -q '^START=99$' "$INIT" || fail "the service must start after all others"
grep -q -- '--check' "$INIT" || fail "the service must check before it installs"
grep -F "cp -a \"\$PROJECT_DIR/files-installer/usr/share/owrt-installer/foreign-packages\"" \
	"$PROJECT_DIR/scripts/build-target.sh" >/dev/null || fail "the target image has no package bundle"

printf 'Package restore smoke tests passed.\n'
