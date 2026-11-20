# zdb from OpenZFS, built for the target as a user-space program. The
# installer uses `zdb -e -p DIR -r DATASET PATH DEST` to copy files out of
# the ZFS pool of an installed pfSense (or OPNsense on ZFS). zdb opens the
# pool read-only in user space: no kernel module, no pool import, no writes.

include $(TOPDIR)/rules.mk

PKG_NAME:=openzfs-zdb
PKG_VERSION:=2.4.4
PKG_RELEASE:=1

PKG_SOURCE:=zfs-$(PKG_VERSION).tar.gz
PKG_SOURCE_URL:=https://github.com/openzfs/zfs/releases/download/zfs-$(PKG_VERSION)
PKG_HASH:=2a3c70d55a37cc71618a95a60e81ad66530201eb118d37741dc92efcf848c8b1
PKG_BUILD_DIR:=$(BUILD_DIR)/zfs-$(PKG_VERSION)

PKG_LICENSE:=CDDL-1.0
PKG_LICENSE_FILES:=LICENSE
PKG_CPE_ID:=cpe:/a:openzfs:openzfs
PKG_BUILD_PARALLEL:=1

include $(INCLUDE_DIR)/package.mk

define Package/openzfs-zdb
  SECTION:=utils
  CATEGORY:=Utilities
  TITLE:=OpenZFS pool debugger (zdb), read-only file copy
  URL:=https://openzfs.org/
  DEPENDS:=+libtirpc +libblkid +libuuid +zlib +libopenssl
endef

define Package/openzfs-zdb/description
 zdb from OpenZFS $(PKG_VERSION), linked against the OpenZFS libraries
 statically. It reads ZFS pools in user space without importing them.
endef

CONFIGURE_ARGS += \
	--with-config=user \
	--with-tirpc \
	--disable-pyzfs \
	--disable-sysvinit \
	--disable-systemd \
	--enable-static \
	--disable-shared \
	--with-udevdir=/lib/udev \
	--with-mounthelperdir=/sbin

define Build/Compile
	+$(MAKE) $(PKG_JOBS) -C $(PKG_BUILD_DIR) zdb
endef

define Package/openzfs-zdb/install
	$(INSTALL_DIR) $(1)/usr/sbin
	$(INSTALL_BIN) $(PKG_BUILD_DIR)/zdb $(1)/usr/sbin/zdb
endef

$(eval $(call BuildPackage,openzfs-zdb))
