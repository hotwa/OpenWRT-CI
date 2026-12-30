include $(TOPDIR)/rules.mk

PKG_NAME:=openwrt-mcp
PKG_VERSION:=0.5.0
PKG_RELEASE:=2
PKG_SOURCE_VERSION:=e6da35333a4fe64d41fbe62879fc159dee7a9f11
PKG_SOURCE:=v$(PKG_VERSION).tar.gz
PKG_SOURCE_URL:=https://github.com/GlassOnTin/openwrt-mcp/archive/refs/tags
PKG_HASH:=807e2af5776a000d223a501485c6c3717f9afa3b9ebcf7ef097400dba62b9c41
PKG_LICENSE:=MIT
PKG_LICENSE_FILES:=LICENSE
PKG_MAINTAINER:=OpenWRT-CI fleet maintainers

PKG_BUILD_DEPENDS:=golang/host
PKG_BUILD_PARALLEL:=1
PKG_USE_MIPS16:=0

GO_PKG:=github.com/GlassOnTin/openwrt-mcp
GO_PKG_BUILD_IN_SRC:=1
GO_PKG_LDFLAGS:=-s -w

PKG_BUILD_DIR:=$(BUILD_DIR)/$(PKG_NAME)-$(PKG_VERSION)

include $(INCLUDE_DIR)/package.mk
include $(TOPDIR)/feeds/packages/lang/golang/golang-package.mk

define Package/openwrt-mcp
  SECTION:=net
  CATEGORY:=Network
  TITLE:=Loopback-only MCP server for OpenWrt (static Go)
  URL:=https://github.com/GlassOnTin/openwrt-mcp
  DEPENDS:=$(GO_ARCH_DEPENDS) +ubus +ubox +uci
endef

define Package/openwrt-mcp/description
  OpenWrt-MCP v0.5.0 pinned upstream source with security patches for
  audit redaction (TOTP code and sensitive UCI values) and 0600 rollback
  snapshots.  Static Go binary, procd-managed, loopback 127.0.0.1:8730 only.
  Includes on-demand passive LAN topology MCP tools (lan_topology,
  lan_devices, lan_ports) with 60s singleflight caching and change-only
  0600 snapshots under /data/agents/openwrt-mcp/topology/.
  Zero-policy/zero-token by default; independent of picoclaw, Node.js,
  Python, Docker, Pi and Multica.
endef

define Package/openwrt-mcp/conffiles
/etc/config/openwrt-mcp
endef

define Build/Compile
	$(call GoPackage/Build/Compile)
endef

define Package/openwrt-mcp/install
	$(INSTALL_DIR) $(1)/usr/bin
	$(call GoPackage/Package/Install/Bin,$(1))
	$(INSTALL_BIN) ./files/usr/bin/openwrt-mcp-ctl $(1)/usr/bin/openwrt-mcp-ctl

	$(INSTALL_DIR) $(1)/usr/libexec
	$(INSTALL_BIN) ./files/usr/libexec/openwrt-mcp-prepare $(1)/usr/libexec/openwrt-mcp-prepare
	$(INSTALL_BIN) ./files/usr/libexec/openwrt-mcp-bootstrap $(1)/usr/libexec/openwrt-mcp-bootstrap

	$(INSTALL_DIR) $(1)/usr/sbin
	$(INSTALL_BIN) ./files/usr/sbin/openwrt-mcp-pi-pair $(1)/usr/sbin/openwrt-mcp-pi-pair

	$(INSTALL_DIR) $(1)/etc/init.d
	$(INSTALL_BIN) ./files/etc/init.d/openwrt-mcp $(1)/etc/init.d/openwrt-mcp

	$(INSTALL_DIR) $(1)/etc/config
	$(INSTALL_CONF) ./files/etc/config/openwrt-mcp $(1)/etc/config/openwrt-mcp

	$(INSTALL_DIR) $(1)/lib/upgrade/keep.d
	$(INSTALL_DATA) ./files/lib/upgrade/keep.d/openwrt-mcp $(1)/lib/upgrade/keep.d/openwrt-mcp
endef

define Package/openwrt-mcp/postinst
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] && exit 0
/usr/libexec/openwrt-mcp-prepare --account-only || true
exit 0
endef

$(eval $(call BuildPackage,openwrt-mcp))
