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
grep -q 'openwrt-mcp-bootstrap' "$PKG/Makefile"
grep -q 'picoclaw-config.lock' "$PKG/files/usr/libexec/openwrt-mcp-bootstrap"
grep -q 'flag: "wx"' "$PKG/files/usr/libexec/openwrt-mcp-bootstrap"
grep -q 'lstatSync(tokPath)' "$PKG/files/usr/libexec/openwrt-mcp-bootstrap"

for f in \
  "$PKG/files/etc/init.d/openwrt-mcp" \
  "$PKG/files/usr/bin/openwrt-mcp-ctl" \
  "$PKG/files/usr/libexec/openwrt-mcp-prepare" \
  "$PKG/files/usr/libexec/openwrt-mcp-bootstrap" \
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
grep -qx '/etc/config/openwrt-mcp' "$PKG/files/lib/upgrade/keep.d/openwrt-mcp"
! grep -q '^/data/' "$PKG/files/lib/upgrade/keep.d/openwrt-mcp" || { echo 'FAIL: separate eMMC agent state must not enter sysupgrade archives' >&2; exit 1; }

# Patch assertions
PATCH="$PKG/patches/001-audit-redaction-rollback-0600.patch"
grep -q '"code"' "$PATCH"
grep -q 'isSensitiveUCIValue' "$PATCH"
grep -q '0o600' "$PATCH"
grep -q 'os.Remove(snapshot)' "$PATCH"
PATCH2="$PKG/patches/002-ubus-list-not-found-empty.patch"
PATCH3="$PKG/patches/003-lan-topology-on-demand.patch"
[ -f "$PATCH2" ]
grep -q 'func ubusList(' "$PATCH2"
grep -q 'exitErr.ExitCode() == 4' "$PATCH2"
grep -q 'TestUbusListEmptyOnNotFoundPrefix' "$PATCH2"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

TEST_PATH="$PATH"
if [ "$(id -u)" -ne 0 ]; then
  mkdir -p "$TMP/bin"
  cat <<'MOCK' > "$TMP/bin/chown"
#!/bin/sh
exit 0
MOCK
  chmod +x "$TMP/bin/chown"
  TEST_PATH="$TMP/bin:$PATH"
fi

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

# Test bootstrap refuses non-loopback URL
if OPENWRT_MCP_HEALTH_URL="http://192.168.1.1:8730/health" \
   "$PKG/files/usr/libexec/openwrt-mcp-bootstrap" >/dev/null 2>&1; then
  echo "FAIL: bootstrap accepted non-loopback health url" >&2
  exit 1
fi

# Test bootstrap idempotently injects openwrt-mcp into PicoClaw config without leaking token or clobbering other servers
if command -v node >/dev/null 2>&1; then
  mkdir -p "$TMP/data/agents/picoclaw/config" "$TMP/data/pi/agent"
  printf '{"keep_field":"note mentions openwrt-mcp decoy","tools":{"mcp":{"enabled":false,"servers":{"other":{"type":"stdio","command":"/bin/true"}}}}}\n' > "$TMP/data/agents/picoclaw/config/config.json"
  touch "$TMP/mock-picoclaw-bin" && chmod +x "$TMP/mock-picoclaw-bin"
  cat <<'MOCK' > "$TMP/mock-curl"
#!/bin/sh
exit 0
MOCK
  cat <<'MOCK' > "$TMP/mock-ctl"
#!/bin/sh
if [ "$1" = "clients" ]; then
  cat "${CLIENTS_FILE:-/dev/null}" 2>/dev/null || true
elif [ "$1" = "pair" ]; then
  echo "$2" >> "${CLIENTS_FILE:?}"
  echo "MOCKTOK_123456789012345678901234567890123456"
fi
MOCK
  chmod +x "$TMP/mock-curl" "$TMP/mock-ctl"
  export CLIENTS_FILE="$TMP/clients.txt"
  : > "$CLIENTS_FILE"
  mkdir -p "$TMP/pico-cfg.lock"
  printf "999999\n" > "$TMP/pico-cfg.lock/pid"
  out="$(PATH="$TEST_PATH" OPENWRT_MCP_DATA_ROOT="$TMP/data" \
    OPENWRT_MCP_PROC_MOUNTS="$TMP/mounts.ok" \
    OPENWRT_MCP_ETC_DIR="$TMP/etc" \
    OPENWRT_MCP_CTL_BIN="$TMP/mock-ctl" \
    OPENWRT_MCP_CURL_BIN="$TMP/mock-curl" \
    OPENWRT_MCP_PICOCLAW_BIN="$TMP/mock-picoclaw-bin" \
    OPENWRT_MCP_PICOCLAW_CONF="$TMP/data/agents/picoclaw/config/config.json" \
    OPENWRT_MCP_PI_AGENT_DIR="$TMP/data/pi/agent" \
    OPENWRT_MCP_AUTO_PAIR_PI=0 \
    OPENWRT_MCP_AUTO_PAIR_PICOCLAW=1 \
    OPENWRT_MCP_RESTART_PICOCLAW=0 \
    OPENWRT_MCP_PICOCLAW_LOCK="$TMP/pico-cfg.lock" \
    OPENWRT_MCP_HEALTH_WAIT=0 \
    "$PKG/files/usr/libexec/openwrt-mcp-bootstrap" 2>&1)"
  ! printf '%s' "$out" | grep -q 'MOCKTOK_'
  [ "$(stat -c '%a' "$TMP/data/agents/openwrt-mcp/credentials/picoclaw.token")" = "600" ]
  [ "$(stat -c '%a' "$TMP/data/agents/picoclaw/config/config.json")" = "600" ]
  jq -e '.keep_field == "note mentions openwrt-mcp decoy" and .tools.mcp.enabled == true and .tools.mcp.servers.other.command == "/bin/true" and .tools.mcp.servers["openwrt-mcp"].type == "http" and (.tools.mcp.servers["openwrt-mcp"].headers.Authorization | startswith("Bearer MOCKTOK_"))' \
    "$TMP/data/agents/picoclaw/config/config.json" >/dev/null
  # Re-run must not mint a second pairing
  PATH="$TEST_PATH" OPENWRT_MCP_DATA_ROOT="$TMP/data" \
    OPENWRT_MCP_PROC_MOUNTS="$TMP/mounts.ok" \
    OPENWRT_MCP_ETC_DIR="$TMP/etc" \
    OPENWRT_MCP_CTL_BIN="$TMP/mock-ctl" \
    OPENWRT_MCP_CURL_BIN="$TMP/mock-curl" \
    OPENWRT_MCP_PICOCLAW_BIN="$TMP/mock-picoclaw-bin" \
    OPENWRT_MCP_PICOCLAW_CONF="$TMP/data/agents/picoclaw/config/config.json" \
    OPENWRT_MCP_PI_AGENT_DIR="$TMP/data/pi/agent" \
    OPENWRT_MCP_AUTO_PAIR_PI=0 \
    OPENWRT_MCP_AUTO_PAIR_PICOCLAW=1 \
    OPENWRT_MCP_RESTART_PICOCLAW=0 \
    OPENWRT_MCP_PICOCLAW_LOCK="$TMP/pico-cfg.lock" \
    OPENWRT_MCP_HEALTH_WAIT=0 \
    "$PKG/files/usr/libexec/openwrt-mcp-bootstrap"
  [ "$(grep -c '^picoclaw$' "$CLIENTS_FILE")" -eq 1 ]
fi

# Patch replay against cached tarball when present
if [ -f /tmp/pico-upstream/tarballs/openwrt-mcp-v0.5.0.tar.gz ]; then
  mkdir -p "$TMP/src"
  tar -xzf /tmp/pico-upstream/tarballs/openwrt-mcp-v0.5.0.tar.gz -C "$TMP/src"
  patch -p1 -i "$PATCH" -d "$TMP/src/openwrt-mcp-0.5.0" >/dev/null
  patch -p1 -i "$PATCH2" -d "$TMP/src/openwrt-mcp-0.5.0" >/dev/null
  patch -p1 -i "$PATCH3" -d "$TMP/src/openwrt-mcp-0.5.0" >/dev/null
  if [ -x /tmp/go1.26/go/bin/go ]; then
    (cd "$TMP/src/openwrt-mcp-0.5.0" && /tmp/go1.26/go/bin/go test ./...)
  fi
fi

test -f "$PKG/patches/003-lan-topology-on-demand.patch"
grep -Fq "PKG_RELEASE:=2" "$PKG/Makefile"
for tok in "lan_topology" "lan_devices" "lan_ports" "topologyCacheTTL" "0o600" "ubus_hostapd" "ip6_neigh"; do
  grep -Fq "$tok" "$PKG/patches/003-lan-topology-on-demand.patch" || { echo "FAIL: missing $tok in 003 patch" >&2; exit 1; }
done
if grep -Fq "refresh-lan-topology" "$PKG/patches/003-lan-topology-on-demand.patch"; then
  echo "FAIL: 003 patch must not install a periodic refresh-lan-topology cron" >&2
  exit 1
fi

echo "PASS: test_openwrt_mcp_package.sh"
