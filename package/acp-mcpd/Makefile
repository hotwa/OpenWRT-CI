include $(TOPDIR)/rules.mk

PKG_NAME:=acp-mcpd
PKG_VERSION:=0.1.0
PKG_RELEASE:=1
PKG_LICENSE:=Apache-2.0
PKG_MAINTAINER:=OpenWRT-CI fleet maintainers

PKG_BUILD_DEPENDS:=golang/host
PKG_BUILD_PARALLEL:=1
PKG_USE_MIPS16:=0

GO_PKG:=github.com/hotwa/acp-mcpd
GO_PKG_BUILD_PKG:=github.com/hotwa/acp-mcpd/cmd/acp-mcpd
GO_PKG_BUILD_IN_SRC:=1
GO_PKG_LDFLAGS:=-s -w

PKG_BUILD_DIR:=$(BUILD_DIR)/$(PKG_NAME)-$(PKG_VERSION)

include $(INCLUDE_DIR)/package.mk
include $(TOPDIR)/feeds/packages/lang/golang/golang-package.mk

define Package/acp-mcpd
  SECTION:=utils
  CATEGORY:=Utilities
  TITLE:=Bounded Streamable HTTP MCP to ACP bridge daemon
  DEPENDS:=$(GO_ARCH_DEPENDS) +ca-bundle +jsonfilter
endef

define Package/acp-mcpd/description
  Small Go daemon bridging Streamable HTTP MCP (with Bearer auth) to stdio
  Agent Client Protocol (ACP) coding agents under strict single-concurrency,
  deny-by-default permissions, environment allowlisting, process-group and
  cgroup v2 lifecycle control.  Persistent state lives under /data/agents/acp-mcpd
  and the service stays disabled until explicitly enabled.
endef

define Package/acp-mcpd/conffiles
/etc/config/acp-mcpd
endef

define Build/Prepare
	mkdir -p $(PKG_BUILD_DIR)
	$(CP) ./src/* $(PKG_BUILD_DIR)/
endef

define Build/Compile
	$(call GoPackage/Build/Compile)
endef

define Package/acp-mcpd/install
	$(INSTALL_DIR) $(1)/usr/bin
	$(call GoPackage/Package/Install/Bin,$(1))
	$(INSTALL_BIN) ./files/usr/bin/acp-mcpd-ctl $(1)/usr/bin/acp-mcpd-ctl

	$(INSTALL_DIR) $(1)/usr/libexec
	$(INSTALL_BIN) ./files/usr/libexec/acp-mcpd-prepare $(1)/usr/libexec/acp-mcpd-prepare

	$(INSTALL_DIR) $(1)/etc/init.d
	$(INSTALL_BIN) ./files/etc/init.d/acp-mcpd $(1)/etc/init.d/acp-mcpd

	$(INSTALL_DIR) $(1)/etc/config
	$(INSTALL_CONF) ./files/etc/config/acp-mcpd $(1)/etc/config/acp-mcpd

	$(INSTALL_DIR) $(1)/lib/upgrade/keep.d
	$(INSTALL_DATA) ./files/lib/upgrade/keep.d/acp-mcpd $(1)/lib/upgrade/keep.d/acp-mcpd
endef

$(eval $(call BuildPackage,acp-mcpd))
