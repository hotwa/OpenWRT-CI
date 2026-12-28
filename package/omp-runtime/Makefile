include $(TOPDIR)/rules.mk

# oh-my-pi (omp CLI) musl arm64 single binary is ~306 MiB, so firmware only
# ships this tiny /data-backed installer wrapper (matching opencode-runtime).
# Version, asset name and SHA-256 are pinned; never tracks floating latest.
PKG_NAME:=omp-runtime
PKG_VERSION:=19.8.15
PKG_RELEASE:=1
PKG_LICENSE:=MIT
PKG_MAINTAINER:=OpenWRT-CI fleet maintainers
PKGARCH:=all

include $(INCLUDE_DIR)/package.mk

define Package/omp-runtime
  SECTION:=utils
  CATEGORY:=Utilities
  TITLE:=oh-my-pi (omp) /data-backed runtime manager and wrapper
  URL:=https://github.com/can1357/oh-my-pi
  DEPENDS:=+libstdcpp +libgcc +ca-bundle +curl
endef

define Package/omp-runtime/description
  Installs the pinned oh-my-pi (omp v19.8.6) linux-musl-arm64 binary into
  /data/omp/versions/<version>/ with SHA-256 verification and keeps all config,
  sessions and agent state under /data/omp/agent via /root/.omp symlink.
  Never writes under an unmounted /data or into /data/node.
endef

define Package/omp-runtime/conffiles
/etc/config/omp-runtime
/etc/omp/models.yml
endef

define Build/Prepare
	mkdir -p $(PKG_BUILD_DIR)
endef

define Build/Compile
	true
endef

define Package/omp-runtime/install
	$(INSTALL_DIR) $(1)/usr/sbin
	$(INSTALL_BIN) ./files/usr/sbin/omp-runtime $(1)/usr/sbin/omp-runtime

	$(INSTALL_DIR) $(1)/usr/bin
	$(INSTALL_BIN) ./files/usr/bin/omp $(1)/usr/bin/omp

	$(INSTALL_DIR) $(1)/etc/init.d
	$(INSTALL_BIN) ./files/etc/init.d/omp-runtime $(1)/etc/init.d/omp-runtime

	$(INSTALL_DIR) $(1)/etc/config
	$(INSTALL_CONF) ./files/etc/config/omp-runtime $(1)/etc/config/omp-runtime

	$(INSTALL_DIR) $(1)/etc/omp
	$(INSTALL_CONF) ./files/etc/omp/models.yml $(1)/etc/omp/models.yml

	$(INSTALL_DIR) $(1)/etc/profile.d
	$(INSTALL_DATA) ./files/etc/profile.d/27-omp.sh $(1)/etc/profile.d/27-omp.sh

	$(INSTALL_DIR) $(1)/lib/upgrade/keep.d
	$(INSTALL_DATA) ./files/lib/upgrade/keep.d/omp-runtime $(1)/lib/upgrade/keep.d/omp-runtime
endef

$(eval $(call BuildPackage,omp-runtime))
