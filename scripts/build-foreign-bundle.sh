#!/bin/sh
# Build the offline package bundle for pfSense/OPNsense imports.
#
# The installer installs only the packages that a converted configuration
# needs (for example WireGuard, OpenVPN, bonding, DDNS, or UPnP). Those
# packages and their dependencies are fetched here from the official
# OpenWrt feeds of the embedded release, together with each feed's signed
# packages.adb index, so that apk on the installer verifies them against the
# OpenWrt keys of the installed system. Nothing is downloaded at install time.
#
# Output: files-installer/usr/share/owrt-installer/foreign-packages/
#   <feed>/packages.adb      official signed index of that feed
#   <feed>/*.apk             packages needed by the bundled features
#   external/*.apk           project-built or pinned packages from outside
#                            the official feeds (scripts/build-external-packages.sh)
#   external/manifest.txt    name|file|sha256|official dependencies
#   bundle.txt               "openwrt_version=...", "feature=...", and
#                            "package=..." lines

set -eu

# shellcheck source=scripts/common.sh
. "$(dirname "$0")/common.sh"

require_cmd curl
require_cmd python3
require_cmd sha256sum

ensure_imagebuilder

catalog="$PROJECT_DIR/files-installer/usr/share/owrt-installer/foreign/catalog.json"
dest="$PROJECT_DIR/files-installer/usr/share/owrt-installer/foreign-packages"
work="$BUILD_DIR/foreign-bundle-work"
apk_bin="$IMAGEBUILDER_DIR/staging_dir/host/bin/apk"
keys_dir="$work/keys"
release_url="https://downloads.openwrt.org/releases/$OPENWRT_VERSION/"

[ -x "$apk_bin" ] || die "ImageBuilder apk is missing: $apk_bin"
[ -s "$catalog" ] || die "Package catalog is missing: $catalog"

features="$(python3 -I - "$catalog" <<'EOF'
import json
import sys

catalog = json.load(open(sys.argv[1]))
for feature in catalog["bundle"]:
    if feature not in catalog["features"]:
        raise SystemExit(f"bundle feature {feature} is not defined")
    print(feature)
EOF
)"
packages="$(python3 -I - "$catalog" <<'EOF'
import json
import sys

catalog = json.load(open(sys.argv[1]))
names = set()
for feature in catalog["bundle"]:
    names.update(catalog["features"][feature]["packages"])
print(" ".join(sorted(names)))
EOF
)"

externals="$(python3 -I - "$catalog" <<'EOF'
import json
import sys

catalog = json.load(open(sys.argv[1]))
names = set()
for feature in catalog["bundle"]:
    for name in catalog["features"][feature].get("external", []):
        if not catalog["external"].get(name, {}).get("build"):
            raise SystemExit(f"bundled external {name} has no build or release pin")
        names.add(name)
print(" ".join(sorted(names)))
EOF
)"

ext_src="$BUILD_DIR/external-packages"
ext_deps=""
if [ -n "$externals" ]; then
	[ -s "$ext_src/manifest.txt" ] ||
		die "External packages are missing. Run: scripts/build-external-packages.sh"
	for name in $externals; do
		grep -q "^$name|" "$ext_src/manifest.txt" ||
			die "External package $name is not in $ext_src/manifest.txt"
	done
	# Official dependencies of each external package, from its metadata. A
	# virtual dependency (one that several official packages provide, such
	# as "ip") is replaced by the provider that the catalog names for it in
	# "dep_providers", because apk installs no virtual name by itself.
	ext_deps_dir="$BUILD_DIR/foreign-bundle-extdeps"
	rm -rf "$ext_deps_dir"
	mkdir -p "$ext_deps_dir"
	for name in $externals; do
		file="$(awk -F'|' -v n="$name" '$1 == n { print $2 }' "$ext_src/manifest.txt")"
		"$IMAGEBUILDER_DIR/staging_dir/host/bin/apk" adbdump "$ext_src/$file" | python3 -I -c '
import json
import re
import sys

externals = set(sys.argv[1].split())
providers = json.load(open(sys.argv[2]))["external"][sys.argv[3]].get("dep_providers", {})
NAME = re.compile(r"^[a-z0-9][a-z0-9._+-]*$")
for virtual, provider in providers.items():
    if not NAME.match(virtual) or not isinstance(provider, str) or not NAME.match(provider):
        raise SystemExit(f"invalid dep_providers entry of {sys.argv[3]}")
deps = set()
in_depends = False
for line in sys.stdin:
    if re.match(r"^  depends:", line):
        in_depends = True
        continue
    if in_depends:
        m = re.match(r"^    - (\S+)", line)
        if not m:
            in_depends = False
            continue
        dep = re.split(r"[<>=~]", m.group(1))[0]
        dep = providers.get(dep, dep)
        if dep and dep not in externals:
            deps.add(dep)
print(" ".join(sorted(deps)))
' "$externals" "$catalog" "$name" > "$ext_deps_dir/$name"
		ext_deps="$ext_deps $(cat "$ext_deps_dir/$name")"
	done
fi
all_packages="$(printf '%s %s\n' "$packages" "$ext_deps" | tr ' ' '\n' | sed '/^$/d' | sort -u | tr '\n' ' ')"

index="$(available_packages_file)"
for pkg in $all_packages; do
	package_exists "$pkg" "$index" ||
		die "Bundled package is unavailable for OpenWrt $OPENWRT_VERSION: $pkg"
done

log "Building offline package bundle for: $(printf '%s' "$features" | tr '\n' ' ')"
rm -rf "$work"
mkdir -p "$work/root" "$work/cache" "$work/fetch" "$keys_dir"

# apk picks the provider of a virtual package (such as "ip") from what else it
# installs: ip-full when an external package needs it, ip-tiny otherwise. So
# the bundle is resolved for each feature alone, for all features, and for all
# features with the external packages, and holds the files of every result.
sets="$work/sets.txt"
python3 -I - "$catalog" > "$sets" <<'EOF'
import json
import sys

catalog = json.load(open(sys.argv[1]))
for feature in catalog["bundle"]:
    names = catalog["features"][feature]["packages"]
    if names:
        print(feature, *names)
EOF
{
	printf 'official-features %s\n' "$packages"
	printf 'all-features %s\n' "$all_packages"
} >> "$sets"

# Only the public OpenWrt release key is trusted here; the ImageBuilder's
# local signing key pair is not used.
for key in "$IMAGEBUILDER_DIR"/keys/*.pem; do
	case "$(basename "$key")" in
		local-*) continue ;;
	esac
	cp "$key" "$keys_dir/"
done

apk() {
	"$apk_bin" --root "$work/root" --keys-dir "$keys_dir" --no-logfile \
		--repositories-file "$IMAGEBUILDER_DIR/repositories" --cache-dir "$work/cache" "$@"
}

apk add --usermode --arch x86_64 --initdb >/dev/null
apk update >/dev/null
while read -r _ set_packages; do
	# shellcheck disable=SC2086 # Package names are single words.
	apk fetch --recursive --url --simulate $set_packages </dev/null >> "$work/urls.all"
	# shellcheck disable=SC2086
	apk fetch --recursive --output "$work/fetch" $set_packages </dev/null >/dev/null
done < "$sets"
sort -u "$work/urls.all" > "$work/urls.txt"

rm -rf "$dest"
mkdir -p "$dest"

while read -r url; do
	case "$url" in
		"$release_url"*.apk) ;;
		*) die "Unexpected package URL: $url" ;;
	esac
	file="$(basename "$url")"
	feed_path="${url#"$release_url"}"
	feed_path="$(dirname "$feed_path")"
	feed="$(printf '%s' "$feed_path" | tr '/' '_')"
	[ -s "$work/fetch/$file" ] || die "Fetched package is missing: $file"
	if [ ! -d "$dest/$feed" ]; then
		mkdir -p "$dest/$feed"
		curl -fsSL --retry 3 -o "$dest/$feed/packages.adb" "$release_url$feed_path/packages.adb" ||
			die "Could not download the index of $feed_path"
	fi
	cp "$work/fetch/$file" "$dest/$feed/$file"
done < "$work/urls.txt"

if [ -n "$externals" ]; then
	mkdir -p "$dest/external"
	: > "$dest/external/manifest.txt"
	for name in $externals; do
		file="$(awk -F'|' -v n="$name" '$1 == n { print $2 }' "$ext_src/manifest.txt")"
		digest="$(awk -F'|' -v n="$name" '$1 == n { print $3 }' "$ext_src/manifest.txt")"
		printf '%s  %s\n' "$digest" "$ext_src/$file" | sha256sum -c - >/dev/null ||
			die "External package checksum mismatch: $file"
		cp "$ext_src/$file" "$dest/external/$file"
		printf '%s|%s|%s|%s\n' "$name" "$file" "$digest" "$(cat "$ext_deps_dir/$name")" \
			>> "$dest/external/manifest.txt"
	done
fi

# Prove that the bundle resolves offline against the signed indexes.
repos=""
for adb in "$dest"/*/packages.adb; do
	[ "$adb" != "$dest/external/packages.adb" ] || continue
	repos="$repos --repository $adb"
done
rm -rf "$work/verify"
mkdir -p "$work/verify"
"$apk_bin" --root "$work/verify" --keys-dir "$keys_dir" --no-logfile \
	--repositories-file /dev/null add --usermode --arch x86_64 --initdb >/dev/null
# A simulation reads only the indexes, so the files are compared as well.
find "$dest" -name '*.apk' -exec basename {} \; | sort > "$work/files.txt"
while read -r set_name set_packages; do
	# shellcheck disable=SC2086
	"$apk_bin" --root "$work/verify" --keys-dir "$keys_dir" --no-logfile \
		--repositories-file /dev/null $repos --network=no --cache=no \
		add --usermode --simulate $set_packages > "$work/verify.log" 2>&1 </dev/null ||
		die "The offline package bundle does not resolve for $set_name: $(tail -n 3 "$work/verify.log")"
	sed -n 's/^([0-9]*\/[0-9]*) Installing \([^ ]*\) (\([^ ]*\))$/\1-\2.apk/p' "$work/verify.log" |
		sort > "$work/needed.txt"
	[ -s "$work/needed.txt" ] || die "Could not read the package list of $set_name"
	missing="$(comm -13 "$work/files.txt" "$work/needed.txt" | tr '\n' ' ')"
	[ -z "$missing" ] || die "The offline package bundle lacks files for $set_name: $missing"
done < "$sets"
if [ -n "$externals" ]; then
	# shellcheck disable=SC2086
	"$apk_bin" --root "$work/verify" --keys-dir "$keys_dir" --no-logfile \
		--repositories-file /dev/null $repos --network=no --cache=no --allow-untrusted \
		add --usermode --simulate $all_packages "$dest"/external/*.apk > "$work/verify-external.log" 2>&1 ||
		die "External packages do not resolve offline: $(tail -n 3 "$work/verify-external.log")"
fi

{
	printf 'openwrt_version=%s\n' "$OPENWRT_VERSION"
	for feature in $features; do
		printf 'feature=%s\n' "$feature"
	done
	# The wizard downloads these when it installs a newer official release. It
	# installs no external packages there, so their dependencies are left out.
	for pkg in $packages; do
		printf 'package=%s\n' "$pkg"
	done
} > "$dest/bundle.txt"

count="$(find "$dest" -name '*.apk' | wc -l | tr -d ' ')"
size="$(du -sh "$dest" | awk '{ print $1 }')"
log "Offline package bundle ready: $count packages, $size"
