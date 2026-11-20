#!/bin/sh

set -eu

# shellcheck source=scripts/common.sh
. "$(dirname "$0")/common.sh"

CUSTOM_PACKAGE_DIR="$BUILD_DIR/custom-packages"
IMAGEBUILDER_PACKAGE_DIR="$IMAGEBUILDER_DIR/packages"

ensure_imagebuilder
ensure_sdk
mkdir -p "$CUSTOM_PACKAGE_DIR" "$IMAGEBUILDER_PACKAGE_DIR"

log "Synchronizing pinned SDK feeds"
(
	cd "$SDK_DIR"
	./scripts/feeds update base packages
	./scripts/feeds install popt slang2
	[ ! -L package/feeds/packages/newt ] || unlink package/feeds/packages/newt
	ln -sfn "$PROJECT_DIR/packages/newt-gpm" package/owrt-newt-gpm
	ln -sfn "$PROJECT_DIR/packages/gpm-daemon" package/owrt-gpm-daemon
	ln -sfn "$PROJECT_DIR/packages/input-mousedev" package/owrt-input-mousedev
	cp "$PROJECT_DIR/profiles/sdk-mouse-packages.config" .config
	make defconfig
	for disabled in slsh libslang2-modules libslang2-mod-base64 \
		libslang2-mod-chksum libslang2-mod-csv libslang2-mod-fcntl \
		libslang2-mod-fork libslang2-mod-histogram libslang2-mod-iconv \
		libslang2-mod-json libslang2-mod-onig libslang2-mod-png \
		libslang2-mod-rand libslang2-mod-select libslang2-mod-slsmg \
		libslang2-mod-socket libslang2-mod-stats libslang2-mod-sysconf \
		libslang2-mod-termios libslang2-mod-varray libslang2-mod-zlib
	do
		if grep -Eq "^CONFIG_PACKAGE_${disabled}=[my]" .config; then
			die "Unexpected S-Lang companion package enabled: $disabled"
		fi
		done
	make package/owrt-newt-gpm/clean package/owrt-gpm-daemon/clean
	make package/owrt-input-mousedev/clean NO_DEPS=1
	make package/owrt-newt-gpm/compile V=sc
	make package/owrt-gpm-daemon/compile V=sc
	# The SDK already ships the prepared target kernel. Avoid repackaging every
	# unrelated kmod while compiling this single out-of-tree module.
	make package/owrt-input-mousedev/compile NO_DEPS=1 V=sc
)

newt_apk="$(find "$SDK_DIR/bin/packages" -type f -name 'libnewt-0.52.24-r4.apk' | head -n 1)"
whiptail_apk="$(find "$SDK_DIR/bin/packages" -type f -name 'whiptail-0.52.24-r4.apk' | head -n 1)"
gpm_apk="$(find "$SDK_DIR/bin/packages" -type f -name 'gpm-daemon-1.20.7-r5.apk' | head -n 1)"
mousedev_apk="$(find "$SDK_DIR/bin" -type f -name 'kmod-input-mousedev-*.apk' | head -n 1)"

rm -f "$CUSTOM_PACKAGE_DIR/libnewt-"*.apk \
	"$CUSTOM_PACKAGE_DIR/whiptail-"*.apk \
	"$CUSTOM_PACKAGE_DIR/gpm-daemon-"*.apk \
	"$CUSTOM_PACKAGE_DIR/kmod-input-mousedev-"*.apk \
	"$IMAGEBUILDER_PACKAGE_DIR/libnewt-"*.apk \
	"$IMAGEBUILDER_PACKAGE_DIR/whiptail-"*.apk \
	"$IMAGEBUILDER_PACKAGE_DIR/gpm-daemon-"*.apk \
	"$IMAGEBUILDER_PACKAGE_DIR/kmod-input-mousedev-"*.apk

for package_file in "$newt_apk" "$whiptail_apk" "$gpm_apk" "$mousedev_apk"; do
	[ -s "$package_file" ] || die "Expected custom mouse package was not built"
	cp "$package_file" "$CUSTOM_PACKAGE_DIR/"
	cp "$package_file" "$IMAGEBUILDER_PACKAGE_DIR/"
done

sha256sum \
	"$CUSTOM_PACKAGE_DIR/$(basename "$newt_apk")" \
	"$CUSTOM_PACKAGE_DIR/$(basename "$whiptail_apk")" \
	"$CUSTOM_PACKAGE_DIR/$(basename "$gpm_apk")" \
	"$CUSTOM_PACKAGE_DIR/$(basename "$mousedev_apk")"
log "Custom local-console mouse packages are ready"
