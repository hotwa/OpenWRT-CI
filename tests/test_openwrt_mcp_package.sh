#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PKG="$ROOT_DIR/package/openwrt-mcp"

grep -qx 'PKG_VERSION:=0.5.0' "$PKG/Makefile"
grep -qx 'PKG_SOURCE_VERSION:=e6da35333a4fe64d41fbe62879fc159dee7a9f11' "$PKG/Makefile"
! grep -q 'PENDING_' "$PKG/Makefile"
grep -Eq '^PKG_HASH:=[0-9a-f]{64}$' "$PKG/Makefile"
grep -q 'GoPackage/Package/Install/Bin' "$PKG/Makefile"
grep -q 'GO_ARCH_DEPENDS' "$PKG/Makefile"
grep -q '+ubus +ubox +uci' "$PKG/Makefile"

for f in \
  "$PKG/files/etc/init.d/openwrt-mcp" \
  "$PKG/files/usr/bin/openwrt-mcp-ctl" \
  "$PKG/files/usr/libexec/openwrt-mcp-prepare" \
  "$PKG/files/usr/sbin/openwrt-mcp-pi-pair"; do
  sh -n "$f"
done

# Verify pi-pair uses [ -x ... ] instead of command -v on a full path
grep -q '\[ ! -x /usr/bin/openwrt-mcp-ctl \]' "$PKG/files/usr/sbin/openwrt-mcp-pi-pair"
# Verify default config stays loopback-only and zero-policy
grep -q "option listen '127.0.0.1:8730'" "$PKG/files/etc/config/openwrt-mcp"
! grep -Eq '^[[:space:]]*config policy' "$PKG/files/etc/config/openwrt-mcp"
# Verify root residual risk is honestly documented in init script
grep -q 'procd_set_param user root' "$PKG/files/etc/init.d/openwrt-mcp"
grep -q '/data/agents/openwrt-mcp' "$PKG/files/lib/upgrade/keep.d/openwrt-mcp"

# Patch assertions
PATCH="$PKG/patches/001-audit-redaction-rollback-0600.patch"
grep -q '"code"' "$PATCH"
grep -q 'isSensitiveUCIValue' "$PATCH"
grep -q '0o600' "$PATCH"
grep -q 'os.Remove(snapshot)' "$PATCH"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# Test prepare refuses unmounted /data
: > "$TMP/mounts.empty"
if OPENWRT_MCP_DATA_ROOT="$TMP/data" \
   OPENWRT_MCP_PROC_MOUNTS="$TMP/mounts.empty" \
   OPENWRT_MCP_ETC_DIR="$TMP/etc" \
   OPENWRT_MCP_SEED_CONFIG="$PKG/files/etc/config/openwrt-mcp" \
   OPENWRT_MCP_MOUNT_WAIT=0 \
   "$PKG/files/usr/libexec/openwrt-mcp-prepare" >/dev/null 2>&1; then
  echo "FAIL: openwrt-mcp-prepare succeeded without mounted /data" >&2
  exit 1
fi
[ ! -e "$TMP/data/agents/openwrt-mcp/config/openwrt-mcp" ]

# Test prepare initializes idempotently when mounted
printf '/dev/mmcblk0p5 %s ext4 rw,relatime 0 0\n' "$TMP/data" > "$TMP/mounts.ok"
OPENWRT_MCP_DATA_ROOT="$TMP/data" \
  OPENWRT_MCP_PROC_MOUNTS="$TMP/mounts.ok" \
  OPENWRT_MCP_ETC_DIR="$TMP/etc" \
  OPENWRT_MCP_SEED_CONFIG="$PKG/files/etc/config/openwrt-mcp" \
  OPENWRT_MCP_MOUNT_WAIT=0 \
  "$PKG/files/usr/libexec/openwrt-mcp-prepare"
grep -qx 'openwrt-mcp:x:65531:' "$TMP/etc/group"
[ "$(stat -c '%a' "$TMP/data/agents/openwrt-mcp/config/openwrt-mcp")" = "600" ]
[ "$(stat -c '%a' "$TMP/data/agents/openwrt-mcp/credentials")" = "700" ]
[ "$(stat -c '%a' "$TMP/data/agents/openwrt-mcp/state")" = "700" ]

printf '# sentinel-keep\n' >> "$TMP/data/agents/openwrt-mcp/config/openwrt-mcp"
OPENWRT_MCP_DATA_ROOT="$TMP/data" \
  OPENWRT_MCP_PROC_MOUNTS="$TMP/mounts.ok" \
  OPENWRT_MCP_ETC_DIR="$TMP/etc" \
  OPENWRT_MCP_SEED_CONFIG="$PKG/files/etc/config/openwrt-mcp" \
  OPENWRT_MCP_MOUNT_WAIT=0 \
  "$PKG/files/usr/libexec/openwrt-mcp-prepare"
grep -q 'sentinel-keep' "$TMP/data/agents/openwrt-mcp/config/openwrt-mcp"
[ "$(grep -c '^openwrt-mcp:' "$TMP/etc/passwd")" -eq 1 ]

# Patch replay against cached tarball when present
if [ -f /tmp/pico-upstream/tarballs/openwrt-mcp-v0.5.0.tar.gz ]; then
  mkdir -p "$TMP/src"
  tar -xzf /tmp/pico-upstream/tarballs/openwrt-mcp-v0.5.0.tar.gz -C "$TMP/src"
  patch -p1 -i "$PATCH" -d "$TMP/src/openwrt-mcp-0.5.0" >/dev/null
  # Run real go test if Go 1.26 is installed
  if [ -x /tmp/go1.26/go/bin/go ]; then
    (cd "$TMP/src/openwrt-mcp-0.5.0" && /tmp/go1.26/go/bin/go test ./...)
  fi
fi

echo "PASS: test_openwrt_mcp_package.sh"
