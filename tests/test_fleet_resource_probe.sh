#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

for s in \
  "$ROOT_DIR/Scripts/fleet_resource_probe.sh" \
  "$ROOT_DIR/Scripts/probe_re_ss_01.sh" \
  "$ROOT_DIR/Scripts/probe_re_cs_07.sh" \
  "$ROOT_DIR/Scripts/probe_re_cs_02.sh" \
  "$ROOT_DIR/Scripts/fleet_acceptance_check.sh"; do
  sh -n "$s"
done

# Non-loopback MCP URL must be rejected
if "$ROOT_DIR/Scripts/probe_re_ss_01.sh" --mcp-url "http://192.168.11.1:8730/mcp" >/dev/null 2>&1; then
  echo "FAIL: resource probe accepted non-loopback MCP URL" >&2
  exit 1
fi

out_ss01="$("$ROOT_DIR/Scripts/probe_re_ss_01.sh" --interval 0)"
echo "$out_ss01" | jq -e '.device == "re-ss-01" and .read_only == true and (.ress01_note | length > 0)' >/dev/null

out_cs07="$("$ROOT_DIR/Scripts/probe_re_cs_07.sh" --interval 0)"
echo "$out_cs07" | jq -e '.device == "re-cs-07" and .read_only == true' >/dev/null

out_cs02="$("$ROOT_DIR/Scripts/probe_re_cs_02.sh" --interval 0)"
echo "$out_cs02" | jq -e '.device == "re-cs-02" and .read_only == true' >/dev/null

echo "PASS: test_fleet_resource_probe.sh"
