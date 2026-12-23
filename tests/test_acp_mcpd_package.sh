#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PKG="$ROOT_DIR/package/acp-mcpd"

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

# 1) Packaging and per-device boundaries (never pollute Config/GENERAL.txt)
grep -qx 'PKG_VERSION:=0.1.2' "$PKG/Makefile"
grep -q 'golang-package.mk' "$PKG/Makefile"
grep -q 'acp-mcpd-prepare' "$PKG/Makefile"
grep -q 'acp-mcpd-ctl' "$PKG/Makefile"
grep -q 'keep.d/acp-mcpd' "$PKG/Makefile"
grep -qx 'GO_PKG_BUILD_PKG:=github.com/hotwa/acp-mcpd/cmd/acp-mcpd' "$PKG/Makefile"
grep -q 'GoPackage/Package/Install/Bin' "$PKG/Makefile"
! grep -q 'acp-mcpd' "$ROOT_DIR/Config/GENERAL.txt" || fail 'acp-mcpd leaked into Config/GENERAL.txt'
grep -qx 'CONFIG_PACKAGE_acp-mcpd=y' "$ROOT_DIR/Config/IPQ60XX-RE-CS-02.txt"
grep -qx '# CONFIG_PACKAGE_acp-mcpd is not set' "$ROOT_DIR/Config/IPQ60XX-RE-SS-01.txt"
grep -qx '# CONFIG_PACKAGE_acp-mcpd is not set' "$ROOT_DIR/Config/IPQ60XX-RE-CS-07-NOWIFI.txt"

grep -qx "/etc/config/acp-mcpd" "$PKG/files/lib/upgrade/keep.d/acp-mcpd"
! grep -q "^/data/" "$PKG/files/lib/upgrade/keep.d/acp-mcpd" || fail "separate eMMC agent state must not enter sysupgrade archives"

# 2) Shell syntax checks
for f in \
  "$PKG/files/etc/init.d/acp-mcpd" \
  "$PKG/files/usr/libexec/acp-mcpd-prepare" \
  "$PKG/files/usr/bin/acp-mcpd-ctl"; do
  sh -n "$f"
done

# 3) Defaults stay safe/disabled until explicitly enabled
grep -q "option enabled '0'" "$PKG/files/etc/config/acp-mcpd"
grep -q "option listen '127.0.0.1:18791'" "$PKG/files/etc/config/acp-mcpd"
grep -q "option enable_command_code '0'" "$PKG/files/etc/config/acp-mcpd"
grep -q 'github.com/modelcontextprotocol/go-sdk v1.9.1' "$PKG/src/go.mod"
grep -q 'github.com/coder/acp-go-sdk v0.20.0' "$PKG/src/go.mod"
grep -q 'MemoryPeakBytes' "$PKG/src/internal/acpclient/client.go"
grep -q 'cgroup_attach_failed' "$PKG/src/internal/acpclient/client.go"
grep -q '"OPENCODE_CONFIG"' "$PKG/src/internal/security/security.go"
grep -q '"OPENCODE_TEST_MANAGED_CONFIG_DIR"' "$PKG/src/internal/security/security.go"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# 4) Unmounted /data must fail closed and never write overlay
: > "$TMP/mounts.empty"
if ACP_MCPD_DATA_ROOT="$TMP/data" \
   ACP_MCPD_PROC_MOUNTS="$TMP/mounts.empty" \
   ACP_MCPD_MOUNT_WAIT=0 \
   "$PKG/files/usr/libexec/acp-mcpd-prepare" >/dev/null 2>&1; then
  fail 'acp-mcpd-prepare succeeded without mounted /data'
fi
[ ! -e "$TMP/data/agents/acp-mcpd" ]

# 5) Non-loopback listen must be refused
printf '/dev/mmcblk0p27 %s/data ext4 rw,noatime 0 0\n' "$TMP" > "$TMP/mounts.ok"
if ACP_MCPD_DATA_ROOT="$TMP/data" \
   ACP_MCPD_PROC_MOUNTS="$TMP/mounts.ok" \
   ACP_MCPD_LISTEN="0.0.0.0:18791" \
   ACP_MCPD_MOUNT_WAIT=0 \
   "$PKG/files/usr/libexec/acp-mcpd-prepare" >/dev/null 2>&1; then
  fail 'acp-mcpd-prepare accepted non-loopback listen'
fi

# 6) Mounted /data provisions 0700 dirs, 0600 token & valid strict JSON config, idempotently
ACP_MCPD_DATA_ROOT="$TMP/data" \
  ACP_MCPD_PROC_MOUNTS="$TMP/mounts.ok" \
  ACP_MCPD_MOUNT_WAIT=0 \
  "$PKG/files/usr/libexec/acp-mcpd-prepare"
CFG="$TMP/data/agents/acp-mcpd/config/config.json"
TOK="$TMP/data/agents/acp-mcpd/credentials/picoclaw.token"
[ "$(stat -c '%a' "$CFG")" = "600" ]
[ "$(stat -c '%a' "$TOK")" = "600" ]
[ "$(stat -c '%a' "$TMP/data/agents/acp-mcpd/audit")" = "700" ]
jq -e --arg home "$TMP/data/agents/acp-mcpd" '
  .server.listen == "127.0.0.1:18791" and
  .jobs.max_concurrency == 1 and
  .jobs.max_queue == 0 and
  .security.permission_policy == "deny" and
  .security.allow_always == false and
  .security.client_filesystem == false and
  .security.client_terminal == false and
  .security.inject_mcp_servers == false and
  .security.inherit_environment == false and
  .agents.opencode.enabled == true and
  .agents.opencode.args == ["acp", "--pure"] and
  .agents.opencode.env.OPENCODE_CONFIG == ($home + "/homes/opencode/config/opencode/opencode.json") and
  .agents.opencode.env.OPENCODE_TEST_MANAGED_CONFIG_DIR == ($home + "/homes/opencode/managed") and
  .security.credential_mode == "isolated" and
  .agents.omp.enabled == true and
  .agents.omp.env.OMP_HOME == ($home + "/homes/omp/.omp") and
  .agents["command-code"].enabled == false
' "$CFG" >/dev/null
OC_CONF="$TMP/data/agents/acp-mcpd/homes/opencode/config/opencode/opencode.json"
OMP_MODELS="$TMP/data/agents/acp-mcpd/homes/omp/.omp/agent/models.yml"
CC_PROV="$TMP/data/agents/acp-mcpd/homes/command-code/.commandcode/providers.json"
CC_CONF="$TMP/data/agents/acp-mcpd/homes/command-code/.commandcode/config.json"
CC_AUTH="$TMP/data/agents/acp-mcpd/homes/command-code/.commandcode/auth.json"
[ "$(stat -c '%a' "$CC_PROV")" = "600" ]
[ "$(stat -c '%a' "$CC_CONF")" = "600" ]
[ "$(stat -c '%a' "$CC_AUTH")" = "600" ]
jq -e '.provider.magpie.baseURL == "http://127.0.0.1:3425/v1" and .provider.magpie.apiKey == false' "$CC_PROV" >/dev/null
jq -e '.provider == "magpie" and .model == "magpie/group/automodel"' "$CC_CONF" >/dev/null
jq -e '.apiKey == "local-no-key"' "$CC_AUTH" >/dev/null
[ "$(stat -c '%a' "$OC_CONF")" = "600" ]
[ "$(stat -c '%a' "$OMP_MODELS")" = "600" ]
jq -e '.model == "magpie/group/automodel" and .small_model == "magpie/group/automodel" and .provider.magpie.options.baseURL == "http://127.0.0.1:3425/v1" and .provider.magpie.options.apiKey == "local-no-key"' "$OC_CONF" >/dev/null
grep -Fq 'http://127.0.0.1:3425/v1' "$OMP_MODELS"
grep -Fq 'apiKey: local-no-key' "$OMP_MODELS"
S_CFG="$(sha256sum "$CFG" | awk '{print $1}')"
S_TOK="$(sha256sum "$TOK" | awk '{print $1}')"
S_OC="$(sha256sum "$OC_CONF" | awk '{print $1}')"
S_OMP="$(sha256sum "$OMP_MODELS" | awk '{print $1}')"
S_CC="$(sha256sum "$CC_PROV" | awk '{print $1}')"
ACP_MCPD_DATA_ROOT="$TMP/data" \
  ACP_MCPD_PROC_MOUNTS="$TMP/mounts.ok" \
  ACP_MCPD_MOUNT_WAIT=0 \
  "$PKG/files/usr/libexec/acp-mcpd-prepare"
[ "$(sha256sum "$CFG" | awk '{print $1}')" = "$S_CFG" ] || fail 'prepare overwrote config'
[ "$(sha256sum "$TOK" | awk '{print $1}')" = "$S_TOK" ] || fail 'prepare overwrote token'
[ "$(sha256sum "$OC_CONF" | awk '{print $1}')" = "$S_OC" ] || fail 'prepare overwrote opencode.json'
[ "$(sha256sum "$OMP_MODELS" | awk '{print $1}')" = "$S_OMP" ] || fail 'prepare overwrote models.yml'
[ "$(sha256sum "$CC_PROV" | awk '{print $1}')" = "$S_CC" ] || fail 'prepare overwrote command-code providers.json'

# 7) Run Go tests when Go >= 1.26 is available in the environment
if command -v go >/dev/null 2>&1; then
  GOVER="$(go version | awk '{print $3}' | sed 's/^go//')"
  if python3 -c 'import sys; v=[int(x) for x in sys.argv[1].split(".")[:2]]; sys.exit(0 if v >= [1,26] else 1)' "$GOVER"; then
    (cd "$PKG/src" && go test ./...)
  fi
fi

echo 'PASS: test_acp_mcpd_package.sh'
