#!/bin/sh
# Build the read-only FreeBSD file system readers that the installer uses to
# take the configuration of an installed pfSense or OPNsense from its disk:
#   grub2-fstest   GRUB 2.12 grub-fstest (UFS2), packages/grub2-fstest
#   openzfs-zdb    OpenZFS zdb (ZFS), packages/openzfs-zdb
# Both are built with the SDK of the embedded release from pinned sources
# (PKG_HASH) and added to the ImageBuilder package directory.

set -eu

# shellcheck source=scripts/common.sh
. "$(dirname "$0")/common.sh"

CUSTOM_PACKAGE_DIR="$BUILD_DIR/custom-packages"
IMAGEBUILDER_PACKAGE_DIR="$IMAGEBUILDER_DIR/packages"
log_dir="$BUILD_DIR/foreign-readers"

ensure_imagebuilder
mkdir -p "$CUSTOM_PACKAGE_DIR" "$IMAGEBUILDER_PACKAGE_DIR" "$log_dir"

# The packages depend only on their Makefiles (sources are pinned there) and
# the SDK release; reuse an earlier build of the same inputs.
stamp="$( { printf '%s\n' "$SDK_SHA256"; cat "$PROJECT_DIR/packages/grub2-fstest/Makefile" \
	"$PROJECT_DIR/packages/openzfs-zdb/Makefile"; } | sha256sum | awk '{ print $1 }')"
if [ "$(cat "$log_dir/inputs.sha256" 2>/dev/null)" = "$stamp" ] &&
	ls "$CUSTOM_PACKAGE_DIR"/grub2-fstest-[0-9]*.apk "$CUSTOM_PACKAGE_DIR"/openzfs-zdb-[0-9]*.apk >/dev/null 2>&1; then
	for name in grub2-fstest openzfs-zdb; do
		rm -f "$IMAGEBUILDER_PACKAGE_DIR/$name-"[0-9]*.apk
		cp "$CUSTOM_PACKAGE_DIR/$name-"[0-9]*.apk "$IMAGEBUILDER_PACKAGE_DIR/"
	done
	log "FreeBSD file system readers are up to date"
	exit 0
fi

ensure_sdk

log "Building the FreeBSD file system readers (grub-fstest, zdb)"
# errexit stays active inside the subshell only when its status is not tested.
set +e
(
	set -e
	cd "$SDK_DIR"
	./scripts/feeds update base packages
	./scripts/feeds install libtirpc util-linux zlib openssl
	ln -sfn "$PROJECT_DIR/packages/grub2-fstest" package/owrt-grub2-fstest
	ln -sfn "$PROJECT_DIR/packages/openzfs-zdb" package/owrt-openzfs-zdb
	printf '%s\n' 'CONFIG_PACKAGE_grub2-fstest=m' 'CONFIG_PACKAGE_openzfs-zdb=m' > .config
	make defconfig
	make package/owrt-grub2-fstest/clean package/owrt-openzfs-zdb/clean
	make package/owrt-grub2-fstest/compile V=s
	make package/owrt-openzfs-zdb/compile V=s
) > "$log_dir/sdk-build.log" 2>&1
build_status=$?
set -e
[ "$build_status" -eq 0 ] || die "Reader build failed; see $log_dir/sdk-build.log"

for name in grub2-fstest openzfs-zdb; do
	built="$(find "$SDK_DIR/bin/packages" -type f -name "$name-[0-9]*.apk" | head -n 1)"
	[ -s "$built" ] || die "Expected package $name was not built"
	rm -f "$CUSTOM_PACKAGE_DIR/$name-"[0-9]*.apk "$IMAGEBUILDER_PACKAGE_DIR/$name-"[0-9]*.apk
	cp "$built" "$CUSTOM_PACKAGE_DIR/"
	cp "$built" "$IMAGEBUILDER_PACKAGE_DIR/"
	sha256sum "$CUSTOM_PACKAGE_DIR/$(basename "$built")"
done
printf '%s\n' "$stamp" > "$log_dir/inputs.sha256"
log "FreeBSD file system readers are ready"
