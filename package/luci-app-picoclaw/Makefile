include $(TOPDIR)/rules.mk

PKG_NAME:=luci-app-picoclaw
PKG_VERSION:=1.2.1
PKG_RELEASE:=1
PKG_SOURCE_VERSION:=aefe9b58fe4210b28a0e6f87e584dbcc0e912992
PKG_SOURCE:=v$(PKG_VERSION).tar.gz
PKG_SOURCE_URL:=https://github.com/GennKann/luci-app-picoclaw/archive/refs/tags
PKG_HASH:=51aa3518a16c41942c750345b942b4810093535cc65f950ecebb9f5f122968e1
PKG_LICENSE:=MIT
PKG_LICENSE_FILES:=LICENSE
PKG_MAINTAINER:=OpenWRT-CI fleet maintainers
PKGARCH:=all

PKG_BUILD_DIR:=$(BUILD_DIR)/$(PKG_NAME)-$(PKG_VERSION)

include $(INCLUDE_DIR)/package.mk

define Package/luci-app-picoclaw
  SECTION:=luci
  CATEGORY:=LuCI
  SUBMENU:=3. Applications
  TITLE:=LuCI support for PicoClaw AI Assistant (hardened firmware edition)
  URL:=https://github.com/GennKann/luci-app-picoclaw
  DEPENDS:=+luci-compat +luci-lua-runtime +luci-lib-nixio +luci-lib-jsonc +picoclaw
endef

define Package/luci-app-picoclaw/description
  Hardened LuCI interface based on GennKann/luci-app-picoclaw v1.2.1.
  Installs only the Lua controller and view template; omits iStore/desktop
  wrappers and preset skills.  Web binary downloads, uploads, in-place updates
  and external skill installation are disabled.  All mutable state lives under
  /data/agents/picoclaw with CSRF enforcement, secret masking and spool-based
  unprivileged chat execution.
endef

define Build/Compile
	true
endef

define Package/luci-app-picoclaw/install
	$(INSTALL_DIR) $(1)/usr/lib/lua/luci/controller
	$(INSTALL_DATA) $(PKG_BUILD_DIR)/luci/controller/picoclaw.lua $(1)/usr/lib/lua/luci/controller/picoclaw.lua

	$(INSTALL_DIR) $(1)/usr/lib/lua/luci/view/picoclaw
	$(INSTALL_DATA) $(PKG_BUILD_DIR)/luci/view/picoclaw/main.htm $(1)/usr/lib/lua/luci/view/picoclaw/main.htm
endef

define Package/luci-app-picoclaw/postinst
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] && exit 0
rm -f /tmp/luci-indexcache.*
rm -rf /tmp/luci-modulecache/
exit 0
endef

$(eval $(call BuildPackage,luci-app-picoclaw))
