#!/bin/sh
# Build or fetch the packages that the pfSense/OPNsense import needs from
# outside the official OpenWrt feeds.
#
# The pins live in files-installer/usr/share/owrt-installer/foreign/catalog.json
# under "external":
#   build "sdk"       source archive (repository, commit, SHA-256) built as a
#                     package with the OpenWrt SDK of the embedded release;
#   build "sdk-luci"  the same for a LuCI application, built inside the
#                     SDK's LuCI feed so that its luci.mk include resolves;
#   build "release"   a released package file pinned by SHA-256.
# Entries without "build" are recommendations only and are skipped.
#
# Output: build/external-packages/
#   *.apk                    the packages
#   sources/*.tar.gz         the source archives of built packages
#   manifest.txt             name|file|sha256|repo|ref|license|build

set -eu

# shellcheck source=scripts/common.sh
. "$(dirname "$0")/common.sh"

require_cmd python3

catalog="$PROJECT_DIR/files-installer/usr/share/owrt-installer/foreign/catalog.json"
out="$BUILD_DIR/external-packages"
cache="$BUILD_DIR/cache/external"

ensure_sdk
mkdir -p "$cache"

entries="$(python3 -I - "$catalog" <<'EOF'
import json
import re
import sys

catalog = json.load(open(sys.argv[1]))
NAME = re.compile(r'^[a-z0-9][a-z0-9._+-]*$')
HEX64 = re.compile(r'^[0-9a-f]{64}$')
HEX40 = re.compile(r'^[0-9a-f]{40}$')
REPO = re.compile(r'^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$')
ASSET = re.compile(r'^[A-Za-z0-9._+-]+\.apk$')
for name, e in sorted(catalog["external"].items()):
    build = e.get("build")
    if not build:
        continue
    if not NAME.match(name) or not REPO.match(e.get("repo", "")) or not ASSET.match(e.get("asset", "")):
        raise SystemExit(f"invalid external entry {name}")
    if build in ("sdk", "sdk-luci"):
        if not HEX40.match(e.get("commit", "")) or not HEX64.match(e.get("source_sha256", "")):
            raise SystemExit(f"external {name} needs commit and source_sha256")
        ref, digest = e["commit"], e["source_sha256"]
    elif build == "release":
        if not HEX64.match(e.get("sha256", "")) or not e.get("tag"):
            raise SystemExit(f"external {name} needs tag and sha256")
        ref, digest = e["tag"], e["sha256"]
    else:
        raise SystemExit(f"external {name} has unknown build {build}")
    print("|".join([name, build, e["repo"], ref, digest, e["asset"], e.get("license", "unknown")]))
EOF
)"

[ -n "$entries" ] || die "The catalog lists no external packages to build"

rm -rf "$out"
mkdir -p "$out/sources"
: > "$out/manifest.txt"

need_luci=0
sdk_entries=""
while IFS='|' read -r name build repo ref digest asset license; do
	case "$build" in
		sdk|sdk-luci)
			archive="$cache/$name-$ref.tar.gz"
			if [ ! -s "$archive" ]; then
				log "Fetching $repo at $ref"
				curl -fsSL --retry 3 -o "$archive.part" "https://github.com/$repo/archive/$ref.tar.gz"
				mv "$archive.part" "$archive"
			fi
			printf '%s  %s\n' "$digest" "$archive" | sha256sum -c - >/dev/null ||
				die "Source archive checksum mismatch for $name: $archive"
			cp "$archive" "$out/sources/"
			[ "$build" != "sdk-luci" ] || need_luci=1
			sdk_entries="$sdk_entries $name:$build"
			;;
		release)
			tag="$ref"
			file="$cache/$asset"
			if [ ! -s "$file" ]; then
				log "Fetching $repo release $tag asset $asset"
				curl -fsSL --retry 3 -o "$file.part" "https://github.com/$repo/releases/download/$tag/$asset"
				mv "$file.part" "$file"
			fi
			printf '%s  %s\n' "$digest" "$file" | sha256sum -c - >/dev/null ||
				die "Release asset checksum mismatch for $name: $file"
			cp "$file" "$out/$asset"
			printf '%s|%s|%s|%s|%s|%s|%s\n' "$name" "$asset" "$digest" "$repo" "$tag" "$license" "$build" \
				>> "$out/manifest.txt"
			;;
	esac
done <<EOF
$entries
EOF

if [ -n "$sdk_entries" ]; then
	log "Preparing the SDK for external packages"
	# errexit stays active inside the subshell only when its status is not tested.
	set +e
	(
		set -e
		cd "$SDK_DIR"
		# Undo replacements of a previous run before the feeds are synchronized.
		for item in $sdk_entries; do
			name="${item%%:*}"
			if [ -d "feeds/luci/.git" ] && [ "${item#*:}" = "sdk-luci" ]; then
				rm -rf "feeds/luci/applications/$name"
				git -C feeds/luci checkout -q -- "applications/$name" 2>/dev/null || :
			fi
			rm -rf "package/owrt-ext-$name"
		done
		if [ "$need_luci" = "1" ]; then
			./scripts/feeds update base packages luci
		else
			./scripts/feeds update base packages
		fi
		./scripts/feeds install libnetfilter-conntrack libmnl libnfnetlink
		[ "$need_luci" = "0" ] || ./scripts/feeds install luci-base

		for item in $sdk_entries; do
			name="${item%%:*}"
			build="${item#*:}"
			archive="$(find "$out/sources" -name "$name-*.tar.gz" | head -n 1)"
			case "$build" in
				sdk)
					mkdir -p "package/owrt-ext-$name"
					tar -xzf "$archive" -C "package/owrt-ext-$name" --strip-components=1
					;;
				sdk-luci)
					rm -rf "feeds/luci/applications/$name"
					mkdir -p "feeds/luci/applications/$name"
					tar -xzf "$archive" -C "feeds/luci/applications/$name" --strip-components=1
					;;
			esac
		done
		if [ "$need_luci" = "1" ]; then
			./scripts/feeds update -i luci
			for item in $sdk_entries; do
				[ "${item#*:}" = "sdk-luci" ] || continue
				./scripts/feeds install -p luci "${item%%:*}"
			done
		fi

		: > .config
		for item in $sdk_entries; do
			printf 'CONFIG_PACKAGE_%s=m\n' "${item%%:*}" >> .config
		done
		make defconfig >/dev/null

		# Build the libraries and host tools the packages compile against,
		# then the packages without their runtime dependencies: those are
		# kernel modules and official packages that the SDK would otherwise
		# repackage on every run.
		make package/feeds/base/libmnl/compile NO_DEPS=1 V=s
		make package/feeds/base/libnfnetlink/compile NO_DEPS=1 V=s
		make package/feeds/base/libnetfilter-conntrack/compile NO_DEPS=1 V=s
		[ "$need_luci" = "0" ] || make package/feeds/luci/luci-base/host/compile V=s
		for item in $sdk_entries; do
			name="${item%%:*}"
			case "${item#*:}" in
				sdk) make "package/owrt-ext-$name/compile" NO_DEPS=1 V=s ;;
				# Upstream derives the LuCI version from the build year; pin it.
				sdk-luci) make "package/feeds/luci/$name/compile" PKG_SRC_PREFIX=26.999 NO_DEPS=1 V=s ;;
			esac
		done
	) > "$out/sdk-build.log" 2>&1
	build_status=$?
	set -e
	[ "$build_status" -eq 0 ] || die "External package build failed; see $out/sdk-build.log"

	while IFS='|' read -r name build repo ref digest asset license; do
		case "$build" in sdk|sdk-luci) ;; *) continue ;; esac
		built="$(find "$SDK_DIR/bin" -type f -name "$asset" | head -n 1)"
		[ -s "$built" ] || die "Expected package $asset was not built for $name"
		cp "$built" "$out/$asset"
		printf '%s|%s|%s|%s|%s|%s|%s\n' "$name" "$asset" "$(sha256sum "$out/$asset" | awk '{ print $1 }')" \
			"$repo" "$ref" "$license" "$build" >> "$out/manifest.txt"
	done <<EOF
$entries
EOF
fi

log "External packages ready: $(wc -l < "$out/manifest.txt" | tr -d ' ') in $out"
