#!/bin/sh

set -eu

# shellcheck source=scripts/common.sh
. "$(dirname "$0")/common.sh"

require_cmd curl
require_cmd gzip
require_cmd make
require_cmd sha256sum

ensure_imagebuilder
mkdir -p "$OUTPUT_DIR"

packages="$(resolve_packages target \
	"$PROJECT_DIR/profiles/packages-target.txt" \
	"$PROJECT_DIR/profiles/optional-packages.txt")"

# An upgrade to this image has to bring back the packages of an import without a
# network, so the image carries the same offline bundle as the installer.
"$PROJECT_DIR/scripts/build-external-packages.sh"
"$PROJECT_DIR/scripts/build-foreign-bundle.sh"
overlay="$BUILD_DIR/target-overlay"
rm -rf "$overlay"
mkdir -p "$overlay"
cp -a "$PROJECT_DIR/files-target/." "$overlay/"
mkdir -p "$overlay/usr/share/owrt-installer"
cp -a "$PROJECT_DIR/files-installer/usr/share/owrt-installer/foreign-packages" \
	"$overlay/usr/share/owrt-installer/foreign-packages"

log "Building installed target image"
clean_imagebuilder_output
make -C "$IMAGEBUILDER_DIR" image \
	PROFILE="$PROFILE" \
	PACKAGES="$packages" \
	FILES="$overlay" \
	ROOTFS_PARTSIZE="${TARGET_ROOTFS_PARTSIZE:-256}"

artifact="$(find_imagebuilder_artifact)"
bios_artifact="$(find "$IMAGEBUILDER_DIR/bin/targets/x86/64" -type f \
	-name "*-${PROFILE}-ext4-combined.img.gz" 2>/dev/null | head -n 1)"
[ -n "$bios_artifact" ] || die "ImageBuilder did not produce ${PROFILE}-ext4-combined.img.gz"
cp "$artifact" "$OUTPUT_DIR/openwrt-x86-64-target.img.gz"
cp "$bios_artifact" "$OUTPUT_DIR/openwrt-x86-64-target-bios.img.gz"
printf '%s\n' "$OPENWRT_VERSION" > "$OUTPUT_DIR/openwrt-x86-64-target.version"
sha256sum "$OUTPUT_DIR/openwrt-x86-64-target.img.gz" > \
	"$OUTPUT_DIR/openwrt-x86-64-target.img.gz.sha256"
sha256sum "$OUTPUT_DIR/openwrt-x86-64-target-bios.img.gz" > \
	"$OUTPUT_DIR/openwrt-x86-64-target-bios.img.gz.sha256"
update_output_checksums

log "Target image ready: $OUTPUT_DIR/openwrt-x86-64-target.img.gz"
log "BIOS target image ready: $OUTPUT_DIR/openwrt-x86-64-target-bios.img.gz"
