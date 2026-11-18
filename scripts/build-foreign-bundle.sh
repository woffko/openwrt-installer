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
#   bundle.txt               "openwrt_version=..." and "feature=..." lines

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

index="$(available_packages_file)"
for pkg in $packages; do
	package_exists "$pkg" "$index" ||
		die "Bundled package is unavailable for OpenWrt $OPENWRT_VERSION: $pkg"
done

log "Building offline package bundle for: $(printf '%s' "$features" | tr '\n' ' ')"
rm -rf "$work"
mkdir -p "$work/root" "$work/cache" "$work/fetch" "$keys_dir"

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
# shellcheck disable=SC2086 # Package names are single words.
apk fetch --recursive --url --simulate $packages > "$work/urls.txt"
# shellcheck disable=SC2086
apk fetch --recursive --output "$work/fetch" $packages >/dev/null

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

# Prove that the bundle resolves offline against the signed indexes.
repos=""
for adb in "$dest"/*/packages.adb; do
	repos="$repos --repository $adb"
done
rm -rf "$work/verify"
mkdir -p "$work/verify"
"$apk_bin" --root "$work/verify" --keys-dir "$keys_dir" --no-logfile \
	--repositories-file /dev/null add --usermode --arch x86_64 --initdb >/dev/null
# shellcheck disable=SC2086
"$apk_bin" --root "$work/verify" --keys-dir "$keys_dir" --no-logfile \
	--repositories-file /dev/null $repos --network=no --cache=no \
	add --usermode --simulate $packages > "$work/verify.log" 2>&1 ||
	die "The offline package bundle does not resolve: $(tail -n 3 "$work/verify.log")"

{
	printf 'openwrt_version=%s\n' "$OPENWRT_VERSION"
	for feature in $features; do
		printf 'feature=%s\n' "$feature"
	done
} > "$dest/bundle.txt"

count="$(find "$dest" -name '*.apk' | wc -l | tr -d ' ')"
size="$(du -sh "$dest" | awk '{ print $1 }')"
log "Offline package bundle ready: $count packages, $size"
