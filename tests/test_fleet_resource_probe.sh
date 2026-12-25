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
printf '%s\n' "$out_ss01" | jq -e '.device == "re-ss-01" and .read_only == true and (.ress01_note | length > 0)' >/dev/null

out_cs07="$("$ROOT_DIR/Scripts/probe_re_cs_07.sh" --interval 0)"
printf '%s\n' "$out_cs07" | jq -e '.device == "re-cs-07" and .read_only == true' >/dev/null

out_cs02="$("$ROOT_DIR/Scripts/probe_re_cs_02.sh" --interval 0)"
printf '%s\n' "$out_cs02" | jq -e '.device == "re-cs-02" and .read_only == true' >/dev/null

# Regression: empty `logread` (0 OOM matches -> grep -c exit 1) and LXCFS-like
# NUL/multi-line /proc files must still emit RFC 8259 valid JSON with zero control chars.
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
mkdir -p "$TMP_DIR/bin" "$TMP_DIR/proc/123" "$TMP_DIR/proc/net"
cat > "$TMP_DIR/bin/logread" <<'EOF'
#!/bin/sh
printf 'daemon.info normal router log line without oom\n'
EOF
chmod +x "$TMP_DIR/bin/logread"

printf 'MemTotal:       1024000 kB\nMemAvailable:    512345 kB\r\n\000MemAvailable:    999999 kB\n' > "$TMP_DIR/proc/meminfo"
printf '0.42\t0.18 0.09 1/128 456\r\n\000\001extra-lxcfs-line\n' > "$TMP_DIR/proc/loadavg"
printf 'Inter-|   Receive                                                |  Transmit\n face |bytes    packets errs drop fifo frame compressed multicast|bytes    packets errs drop fifo colls carrier compressed\n  eth0: 1048576 100 0 0 0 0 0 0 2097152 200 0 0 0 0 0 0\n\000' > "$TMP_DIR/proc/net/dev"
printf 'Name:\tinit\nVmRSS:\t2048 kB\n' > "$TMP_DIR/proc/123/status"

out_sanitized="$(
  PATH="$TMP_DIR/bin:$PATH" \
  FLEET_PROC_DIR="$TMP_DIR/proc" \
  "$ROOT_DIR/Scripts/probe_re_ss_01.sh" --interval 0
)"
printf '%s\n' "$out_sanitized" | jq -e '
  .device == "re-ss-01"
  and .mem_available_kb == 512345
  and .load_avg == "0.42 0.18 0.09"
  and .oom_events == 0
  and .process_count == 1
' >/dev/null

echo "PASS: test_fleet_resource_probe.sh"
