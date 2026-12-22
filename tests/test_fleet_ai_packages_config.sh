#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# 1) Never pollute Config/GENERAL.txt
for pkg in openwrt-mcp picoclaw luci-app-picoclaw acp-mcpd; do
  if grep -q "$pkg" "$ROOT_DIR/Config/GENERAL.txt"; then
    echo "FAIL: $pkg must not be in Config/GENERAL.txt" >&2
    exit 1
  fi
done

# 2) RE-CS-02: all three enabled + PER_DEVICE_ROOTFS
grep -qx 'CONFIG_TARGET_PER_DEVICE_ROOTFS=y' "$ROOT_DIR/Config/IPQ60XX-RE-CS-02.txt"
grep -qx 'CONFIG_PACKAGE_openwrt-mcp=y' "$ROOT_DIR/Config/IPQ60XX-RE-CS-02.txt"
grep -qx 'CONFIG_PACKAGE_picoclaw=y' "$ROOT_DIR/Config/IPQ60XX-RE-CS-02.txt"
grep -qx 'CONFIG_PACKAGE_luci-app-picoclaw=y' "$ROOT_DIR/Config/IPQ60XX-RE-CS-02.txt"
grep -qx 'CONFIG_PACKAGE_omp-runtime=y' "$ROOT_DIR/Config/IPQ60XX-RE-CS-02.txt"
grep -qx 'CONFIG_PACKAGE_acp-mcpd=y' "$ROOT_DIR/Config/IPQ60XX-RE-CS-02.txt"

# 3) RE-SS-01 & RE-CS-07: openwrt-mcp=y, picoclaw & luci-app-picoclaw disabled + PER_DEVICE_ROOTFS
for cfg in Config/IPQ60XX-RE-SS-01.txt Config/IPQ60XX-RE-CS-07-NOWIFI.txt; do
  grep -qx 'CONFIG_TARGET_PER_DEVICE_ROOTFS=y' "$ROOT_DIR/$cfg"
  grep -qx 'CONFIG_PACKAGE_openwrt-mcp=y' "$ROOT_DIR/$cfg"
  grep -qx '# CONFIG_PACKAGE_picoclaw is not set' "$ROOT_DIR/$cfg"
  grep -qx '# CONFIG_PACKAGE_luci-app-picoclaw is not set' "$ROOT_DIR/$cfg"
  grep -qx '# CONFIG_PACKAGE_omp-runtime is not set' "$ROOT_DIR/$cfg"
  grep -qx '# CONFIG_PACKAGE_acp-mcpd is not set' "$ROOT_DIR/$cfg"
done

# 4) Role card updated away from outdated "Pi 没有内置 MCP"
! grep -q 'Pi 没有内置 MCP' "$ROOT_DIR/files/etc/multica/openwrt-agent.md"
grep -q 'builtin:mcp' "$ROOT_DIR/files/etc/multica/openwrt-agent.md"

# 5) Required docs exist
test -s "$ROOT_DIR/docs/openwrt-mcp-pi-multica-guide.md"
test -s "$ROOT_DIR/docs/ai-agent-packages-autoupdate.md"

# 6) Bump workflow syntax & guardrails
WF="$ROOT_DIR/.github/workflows/AI-Agent-Packages-Bump.yml"
test -f "$WF"
grep -q 'gh pr create' "$WF"
! grep -q 'gh pr merge' "$WF"
python3 - "$WF" <<'PY'
import sys
try:
    import yaml
except ImportError:
    print("PyYAML not installed; skipping strict YAML parse")
    sys.exit(0)
data = yaml.safe_load(open(sys.argv[1], encoding="utf-8"))
assert "jobs" in data and "check-and-validate" in data["jobs"]
PY

echo "PASS: test_fleet_ai_packages_config.sh"
