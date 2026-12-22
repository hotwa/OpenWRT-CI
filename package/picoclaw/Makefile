include $(TOPDIR)/rules.mk

# PicoClaw is a prebuilt static Go binary.  Keep the version, commit and
# tarball SHA-256 pinned: firmware builds must be reproducible and must never
# fetch a floating release during compilation.
PKG_NAME:=picoclaw
PKG_VERSION:=0.3.1
PKG_RELEASE:=1
PKG_SOURCE_VERSION:=2cf030d2fd3b871d7ec17e3be34c24688aac76da
PKG_SOURCE:=picoclaw_Linux_arm64.tar.gz
PKG_SOURCE_URL:=https://github.com/sipeed/picoclaw/releases/download/v$(PKG_VERSION)/
PKG_HASH:=e78ab0de05d000698ff8b32458e71cb3134e52e9eaf540e3323a72e9914de060
PKG_LICENSE:=MIT
PKG_LICENSE_FILES:=LICENSE
PKG_MAINTAINER:=OpenWRT-CI fleet maintainers
PKGARCH:=aarch64_cortex-a53

PKG_BUILD_DIR:=$(BUILD_DIR)/$(PKG_NAME)-$(PKG_VERSION)
RSTRIP:=:

include $(INCLUDE_DIR)/package.mk

define Package/picoclaw
  SECTION:=utils
  CATEGORY:=Utilities
  TITLE:=PicoClaw lightweight AI agent gateway (static AArch64 binary)
  URL:=https://github.com/sipeed/picoclaw
  DEPENDS:=+ca-bundle
endef

define Package/picoclaw/description
  PicoClaw v0.3.1 pinned upstream release.  Installs only the static
  /usr/bin/picoclaw gateway binary; the launcher binary and bundled archive
  contents are intentionally not installed.  Mutable state lives under
  /data/agents/picoclaw and the procd service runs as the unprivileged
  picoclaw account on loopback only.  luci-app-picoclaw is optional and
  openwrt-mcp is not a dependency of this package.
endef

define Package/picoclaw/conffiles
/etc/config/picoclaw
endef

define Build/Prepare
	rm -rf $(PKG_BUILD_DIR)
	mkdir -p $(PKG_BUILD_DIR)
	$(TAR) -xzf $(DL_DIR)/$(PKG_SOURCE) -C $(PKG_BUILD_DIR)
endef

define Build/Compile
	true
endef

define Package/picoclaw/install
	$(INSTALL_DIR) $(1)/usr/bin
	$(INSTALL_BIN) $(PKG_BUILD_DIR)/picoclaw $(1)/usr/bin/picoclaw

	$(INSTALL_DIR) $(1)/usr/libexec
	$(INSTALL_BIN) ./files/usr/libexec/picoclaw-prepare $(1)/usr/libexec/picoclaw-prepare
	$(INSTALL_BIN) ./files/usr/libexec/picoclaw-chat-worker $(1)/usr/libexec/picoclaw-chat-worker
	$(INSTALL_BIN) ./files/usr/libexec/picoclaw-magpie-sync $(1)/usr/libexec/picoclaw-magpie-sync

	$(INSTALL_DIR) $(1)/etc/init.d
	$(INSTALL_BIN) ./files/etc/init.d/picoclaw $(1)/etc/init.d/picoclaw

	$(INSTALL_DIR) $(1)/etc/config
	$(INSTALL_CONF) ./files/etc/config/picoclaw $(1)/etc/config/picoclaw

	$(INSTALL_DIR) $(1)/etc/uci-defaults
	$(INSTALL_BIN) ./files/etc/uci-defaults/99-picoclaw-magpie-cron $(1)/etc/uci-defaults/99-picoclaw-magpie-cron

	$(INSTALL_DIR) $(1)/etc/profile.d
	$(INSTALL_DATA) ./files/etc/profile.d/26-picoclaw.sh $(1)/etc/profile.d/26-picoclaw.sh

	$(INSTALL_DIR) $(1)/usr/share/picoclaw
	$(INSTALL_DATA) ./files/usr/share/picoclaw/config.template.json $(1)/usr/share/picoclaw/config.template.json

	$(INSTALL_DIR) $(1)/usr/share/picoclaw/workspace
	$(INSTALL_DATA) ./files/usr/share/picoclaw/workspace/AGENTS.md $(1)/usr/share/picoclaw/workspace/AGENTS.md

	$(INSTALL_DIR) $(1)/lib/upgrade/keep.d
	$(INSTALL_DATA) ./files/lib/upgrade/keep.d/picoclaw $(1)/lib/upgrade/keep.d/picoclaw
endef

define Package/picoclaw/postinst
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] && exit 0
/usr/libexec/picoclaw-prepare --account-only || {
	echo "picoclaw: warning: could not provision picoclaw account yet (will retry at service start)" >&2
}
exit 0
endef

$(eval $(call BuildPackage,picoclaw))
