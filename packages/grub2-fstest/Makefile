# grub-fstest from GRUB 2.12, built for the target. The installer uses it to
# read files from the UFS2 file system of an installed OPNsense (or pfSense
# on UFS) without mounting anything: GRUB's file system drivers only read.
# Same source, hash, patches, and configure options as the GRUB tools of the
# OpenWrt base feed (package grub2, variant none).

include $(TOPDIR)/rules.mk

PKG_NAME:=grub2-fstest
PKG_VERSION:=2.12
PKG_RELEASE:=1

PKG_SOURCE:=grub-$(PKG_VERSION).tar.xz
PKG_SOURCE_URL:=@GNU/grub
PKG_HASH:=f3c97391f7c4eaa677a78e090c7e97e6dc47b16f655f04683ebd37bef7fe0faa
PKG_BUILD_DIR:=$(BUILD_DIR)/grub-fstest-$(PKG_VERSION)

PKG_LICENSE:=GPL-3.0-or-later
PKG_LICENSE_FILES:=COPYING
PKG_CPE_ID:=cpe:/a:gnu:grub2
PKG_BUILD_PARALLEL:=1
PKG_BUILD_FLAGS:=no-gc-sections no-lto no-mold
PATCH_DIR:=$(TOPDIR)/feeds/base/boot/grub2/patches

include $(INCLUDE_DIR)/package.mk

# The archive unpacks to grub-2.12; unpack it straight into PKG_BUILD_DIR.
TAR_OPTIONS+= --strip-components 1
TAR_CMD=$(HOST_TAR) -C $(1) $(TAR_OPTIONS)

define Package/grub2-fstest
  CATEGORY:=Utilities
  SECTION:=utils
  SUBMENU:=Boot Loaders
  TITLE:=GRUB file system reader (grub-fstest)
  URL:=https://www.gnu.org/software/grub/
  DEPENDS:=@TARGET_x86
endef

define Package/grub2-fstest/description
 grub-fstest runs GRUB's read-only file system drivers in user space. It
 lists and copies files from file systems that Linux does not mount by
 default, such as FreeBSD UFS2.
endef

CONFIGURE_VARS += \
	grub_build_mkfont_excuse="don't want fonts"

CONFIGURE_ARGS += \
	--target=$(REAL_GNU_TARGET_NAME) \
	--disable-werror \
	--disable-nls \
	--disable-device-mapper \
	--disable-libzfs \
	--disable-liblzma \
	--disable-grub-mkfont \
	--with-platform=none

# The utilities are built as in the feed's grub2 "none" variant (gnulib is a
# separate subdirectory); only grub-fstest is packaged.
define Package/grub2-fstest/install
	$(INSTALL_DIR) $(1)/usr/sbin
	$(INSTALL_BIN) $(PKG_BUILD_DIR)/grub-fstest $(1)/usr/sbin/
endef

$(eval $(call BuildPackage,grub2-fstest))
