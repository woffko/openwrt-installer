#!/bin/sh

set -eu

# ImageBuilder preserves the caller's umask in generated rootfs archives.
# Keep service users and packaged executables usable across build runners.
umask 022

PROJECT_DIR="$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)"
BUILD_DIR="${BUILD_DIR:-$PROJECT_DIR/build}"
OUTPUT_DIR="${OUTPUT_DIR:-$PROJECT_DIR/output}"
# Do not leak WSL Windows PATH entries into ImageBuilder. Some contain spaces
# and make GNU find reject -execdir during rootfs preparation.
PATH="$BUILD_DIR/host-tools/usr/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
export PATH
OPENWRT_VERSION="${OPENWRT_VERSION:-25.12.7}"
INSTALLER_VERSION="${INSTALLER_VERSION:-v1.0-beta.4}"
PROFILE="generic"
IMAGE_TYPE="ext4-combined-efi"
IMAGEBUILDER_ARCHIVE="openwrt-imagebuilder-${OPENWRT_VERSION}-x86-64.Linux-x86_64.tar.zst"
IMAGEBUILDER_DIR="$BUILD_DIR/openwrt-imagebuilder-${OPENWRT_VERSION}-x86-64.Linux-x86_64"
# shellcheck disable=SC2034 # Used by scripts that source this file.
IMAGEBUILDER_URL="https://downloads.openwrt.org/releases/${OPENWRT_VERSION}/targets/x86/64/${IMAGEBUILDER_ARCHIVE}"
# shellcheck disable=SC2034 # Used by scripts that source this file.
IMAGEBUILDER_SHA256_25_12_5="313221253d9bac534e4a4ee6492a4941b4ba0f43200eceb8d16a4785470ae9df"
# shellcheck disable=SC2034 # Used by scripts that source this file.
IMAGEBUILDER_SHA256_25_12_6="a792e29bd2233cda67a0823030bfb53c0b61fbb3836b2063e88adf89730d563b"
# shellcheck disable=SC2034 # Used by scripts that source this file.
IMAGEBUILDER_SHA256_25_12_7="84464235e60b2da69131508881e353946ec9d4d9c2003cd5bad32094c69e271c"
# OpenWrt SDK of the embedded release, used for project-built packages.
SDK_NAME="openwrt-sdk-${OPENWRT_VERSION}-x86-64_gcc-14.3.0_musl.Linux-x86_64"
SDK_ARCHIVE="$BUILD_DIR/cache/$SDK_NAME.tar.zst"
SDK_DIR="$BUILD_DIR/$SDK_NAME"
SDK_URL="https://downloads.openwrt.org/releases/${OPENWRT_VERSION}/targets/x86/64/$SDK_NAME.tar.zst"
SDK_SHA256_25_12_6="1864152619092e781fa36a401960c8e9ae42d6a364c44ee5f0b197ca5f3c0fcc"
SDK_SHA256_25_12_7="361302a2b1b006e4391155ad604f14f394f6e2d7ce6e196a959c786158e5dde7"
case "$OPENWRT_VERSION" in
	25.12.6) SDK_SHA256="$SDK_SHA256_25_12_6" ;;
	25.12.7) SDK_SHA256="$SDK_SHA256_25_12_7" ;;
	*) SDK_SHA256="" ;;
esac

log() {
	printf '[owrt-installer] %s\n' "$*" >&2
}

die() {
	printf '[owrt-installer] ERROR: %s\n' "$*" >&2
	exit 1
}

require_cmd() {
	command -v "$1" >/dev/null 2>&1 || die "Required host command not found: $1"
}

read_package_file() {
	awk '
		/^[[:space:]]*#/ { next }
		/^[[:space:]]*$/ { next }
		{ print $1 }
	' "$1"
}

imagebuilder_ready() {
	[ -f "$IMAGEBUILDER_DIR/Makefile" ] &&
		[ -f "$IMAGEBUILDER_DIR/repositories" ] &&
		[ -x "$IMAGEBUILDER_DIR/staging_dir/host/bin/apk" ]
}

ensure_sdk() {
	sdk_zstd="$BUILD_DIR/host-tools/usr/bin/zstd"
	require_cmd curl
	require_cmd sha256sum
	require_cmd tar
	[ -x "$sdk_zstd" ] || die "Local zstd is missing. Run: make iso-host-tools"
	[ -n "$SDK_SHA256" ] || die "No pinned SDK checksum for OpenWrt $OPENWRT_VERSION"
	mkdir -p "$BUILD_DIR/cache"
	if [ ! -s "$SDK_ARCHIVE" ]; then
		log "Downloading OpenWrt SDK $OPENWRT_VERSION"
		curl -fL --continue-at - "$SDK_URL" -o "$SDK_ARCHIVE"
	fi
	printf '%s  %s\n' "$SDK_SHA256" "$SDK_ARCHIVE" | sha256sum -c - >/dev/null ||
		die "OpenWrt SDK checksum mismatch: $SDK_ARCHIVE"
	if [ ! -f "$SDK_DIR/Makefile" ]; then
		log "Extracting OpenWrt SDK"
		tar -I "$sdk_zstd" -xf "$SDK_ARCHIVE" -C "$BUILD_DIR"
	fi
}

ensure_imagebuilder() {
	if ! imagebuilder_ready; then
		"$PROJECT_DIR/scripts/download-openwrt.sh"
	fi
	imagebuilder_ready || die "ImageBuilder is incomplete after extraction: $IMAGEBUILDER_DIR"
}

refresh_available_packages() {
	cache="$BUILD_DIR/available-packages-${OPENWRT_VERSION}.txt"
	tmp="$cache.tmp"
	repos="$IMAGEBUILDER_DIR/repositories"
	apk="$IMAGEBUILDER_DIR/staging_dir/host/bin/apk"
	apk_root="$BUILD_DIR/package-index-root"
	apk_cache="$BUILD_DIR/package-index-cache"

	[ -f "$repos" ] || die "ImageBuilder repositories file not found: $repos"
	[ -x "$apk" ] || die "ImageBuilder apk tool not found: $apk"
	mkdir -p "$BUILD_DIR"
	mkdir -p "$apk_root/etc/apk" "$apk_root/var/cache/apk" "$apk_cache"

	log "Refreshing package index"
	if [ ! -f "$apk_root/lib/apk/db/installed" ]; then
		"$apk" --root "$apk_root" --initdb --usermode --allow-untrusted add >/dev/null
	fi
	"$apk" \
		--root "$apk_root" \
		--keys-dir "$IMAGEBUILDER_DIR/keys" \
		--repositories-file "$repos" \
		--cache-dir "$apk_cache" \
		--allow-untrusted \
		update >/dev/null
	"$apk" \
		--root "$apk_root" \
		--keys-dir "$IMAGEBUILDER_DIR/keys" \
		--repositories-file "$repos" \
		--cache-dir "$apk_cache" \
		--allow-untrusted \
		query --from repositories --fields name '*' |
		sed -n 's/^Name: //p' > "$tmp"

	sort -u "$tmp" > "$cache"
	rm -f "$tmp"
	printf '%s\n' "$cache"
}

available_packages_file() {
	cache="$BUILD_DIR/available-packages-${OPENWRT_VERSION}.txt"
	if [ ! -s "$cache" ]; then
		refresh_available_packages
	else
		printf '%s\n' "$cache"
	fi
}

package_exists() {
	pkg="$1"
	index="$2"
	grep -Fx "$pkg" "$index" >/dev/null 2>&1 && return 0
	find "$IMAGEBUILDER_DIR/packages" -maxdepth 1 -type f \
		-name "$pkg-*.apk" -print -quit 2>/dev/null | grep -q .
}

resolve_packages() {
	scope="$1"
	required_file="$2"
	optional_file="$3"
	index="$(available_packages_file)"
	result=""

	for pkg in $(read_package_file "$required_file"); do
		package_exists "$pkg" "$index" ||
			die "Required package is unavailable for OpenWrt $OPENWRT_VERSION: $pkg"
		result="$result $pkg"
	done

	while read -r pkg_scope pkg extra; do
		case "$pkg_scope" in
			""|\#*) continue ;;
		esac
		[ -z "${extra:-}" ] || die "Invalid optional package entry: $pkg_scope $pkg $extra"
		case "$pkg_scope" in
			all|"$scope") ;;
			target|installer) continue ;;
			*) die "Invalid optional package scope: $pkg_scope" ;;
		esac
		if package_exists "$pkg" "$index"; then
			result="$result $pkg"
		else
			log "Optional package unavailable, skipping: $pkg"
		fi
	done < "$optional_file"

	printf '%s\n' "$result"
}

clean_imagebuilder_output() {
	rm -rf "$IMAGEBUILDER_DIR/bin/targets/x86/64"
}

# FAT32 partition on the installer media for files that users add after
# writing the image: pfSense/OPNsense backups in foreign-config/.
CONFIG_PARTITION_LABEL="OWRT_CONFIG"
CONFIG_PARTITION_MIB=40
CONFIG_PARTITION_GPT_TYPE="ebd0a0a2-b9e5-4433-87c0-68b6b72699c7"

make_config_partition_image() {
	config_image="$1"
	config_tools="$IMAGEBUILDER_DIR/staging_dir/host/bin"
	config_files="$PROJECT_DIR/files-media/owrt-config"
	for config_tool in mkfs.fat mmd mcopy; do
		[ -x "$config_tools/$config_tool" ] || die "ImageBuilder $config_tool tool is missing"
	done
	rm -f "$config_image"
	# 512-byte clusters keep FAT32 (at least 65525 clusters) in 40 MiB.
	"$config_tools/mkfs.fat" --invariant -F 32 -s 1 -n "$CONFIG_PARTITION_LABEL" \
		-C "$config_image" "$((CONFIG_PARTITION_MIB * 1024))" >/dev/null
	"$config_tools/mmd" -i "$config_image" ::/foreign-config
	"$config_tools/mcopy" -m -i "$config_image" "$config_files/README.txt" ::/README.txt
	"$config_tools/mcopy" -m -i "$config_image" "$config_files/foreign-config/README.txt" \
		::/foreign-config/README.txt
}

# Append the OWRT_CONFIG partition (number 3) to a gzip-compressed GPT disk
# image, on the next MiB boundary after the existing partitions.
append_config_partition() {
	config_gz="$1"
	config_work="$BUILD_DIR/config-partition"
	require_cmd sgdisk
	rm -rf "$config_work"
	mkdir -p "$config_work"
	gzip -dc "$config_gz" > "$config_work/disk.img"
	make_config_partition_image "$config_work/config.img"
	config_size="$(stat -c '%s' "$config_work/disk.img")"
	config_start_mib=$(((config_size + 1048575) / 1048576))
	config_start=$((config_start_mib * 2048))
	# One MiB after the partition holds the backup GPT.
	truncate -s "$((config_start * 512 + (CONFIG_PARTITION_MIB + 1) * 1048576))" "$config_work/disk.img"
	# The backup GPT is still at the old end of the image; -e moves it.
	sgdisk -e "$config_work/disk.img" >/dev/null 2>&1
	sgdisk -n "3:$config_start:+${CONFIG_PARTITION_MIB}M" -t "3:$CONFIG_PARTITION_GPT_TYPE" \
		-c "3:$CONFIG_PARTITION_LABEL" "$config_work/disk.img" >/dev/null
	dd if="$config_work/config.img" of="$config_work/disk.img" bs=1M seek="$config_start_mib" \
		conv=notrunc status=none
	sgdisk -v "$config_work/disk.img" | grep -q 'No problems found' ||
		die "The partition table with $CONFIG_PARTITION_LABEL does not verify"
	gzip -9n < "$config_work/disk.img" > "$config_gz.tmp"
	mv "$config_gz.tmp" "$config_gz"
	rm -rf "$config_work"
}

find_imagebuilder_artifact() {
	artifact="$(find "$IMAGEBUILDER_DIR/bin/targets/x86/64" -type f \
		-name "*-${PROFILE}-${IMAGE_TYPE}.img.gz" 2>/dev/null | head -n 1)"
	[ -n "$artifact" ] || die "ImageBuilder did not produce ${PROFILE}-${IMAGE_TYPE}.img.gz"
	printf '%s\n' "$artifact"
}

# The disk GUID, 16 bytes at offset 56 of the GPT header, in raw byte order.
image_disk_guid() {
	gzip -dc "$1" 2>/dev/null | dd bs=1 skip=568 count=16 2>/dev/null | od -An -tx1 | tr -d ' \n'
}

write_sidecar_checksum() {
	file="$1"
	dir="$(dirname "$file")"
	name="$(basename "$file")"
	(
		cd "$dir"
		sha256sum "$name"
	) > "$file.sha256"
}

update_output_checksums() {
	mkdir -p "$OUTPUT_DIR"
	tmp="$OUTPUT_DIR/sha256sums.txt.tmp"
	(
		cd "$OUTPUT_DIR"
		for file in \
			openwrt-x86-64-target.img.gz \
			openwrt-x86-64-target-bios.img.gz \
			openwrt-x86-64-installer.img.gz \
			openwrt-x86-64-installer-hybrid.iso \
			manifest.json
		do
			if [ -f "$file" ]; then
				sha256sum "$file"
			fi
		done
	) > "$tmp"
	mv "$tmp" "$OUTPUT_DIR/sha256sums.txt"
}
