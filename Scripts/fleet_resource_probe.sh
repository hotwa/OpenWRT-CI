#!/bin/sh
# Read-only resource telemetry probe for JDCloud OpenWrt fleet devices.
# Never modifies /etc, never restarts services, and never prints bearer tokens.
set -eu

DEVICE="${FLEET_DEVICE:-unknown}"
INTERVAL_SECS="${PROBE_INTERVAL_SECS:-1}"
MCP_URL="${OPENWRT_MCP_URL:-http://127.0.0.1:8730/mcp}"
MCP_TOKEN_FILE="${OPENWRT_MCP_TOKEN_FILE:-}"
RUN_PI_TASK=0
OUT_FILE=""

usage() {
	cat <<'EOF'
Usage: fleet_resource_probe.sh [options]
  --device <re-ss-01|re-cs-07|re-cs-02>   Device profile label
  --mcp-token-file <path>                  Optional 0600 bearer token file for minimal read-only ubus_list probe
  --mcp-url <url>                          Loopback MCP URL (default: http://127.0.0.1:8730/mcp)
  --interval <secs>                        Sampling interval in seconds (default: 1)
  --output <path>                          Optional output file path (stdout if omitted)
  --help                                   Show this help

This script is strictly read-only on router configuration (/etc is never written).
For RE-SS-01 (~800MB RAM), evaluate on-demand Pi launch, max_concurrent_tasks=1,
and RSS release after task completion.
EOF
}

while [ $# -gt 0 ]; do
	case "$1" in
		--device) DEVICE="$2"; shift 2 ;;
		--mcp-token-file) MCP_TOKEN_FILE="$2"; shift 2 ;;
		--mcp-url) MCP_URL="$2"; shift 2 ;;
		--interval) INTERVAL_SECS="$2"; shift 2 ;;
		--output) OUT_FILE="$2"; shift 2 ;;
		--help|-h) usage; exit 0 ;;
		*) echo "fleet_resource_probe: unknown option: $1" >&2; usage >&2; exit 2 ;;
	esac
done

case "$MCP_URL" in
	http://127.0.0.1:*|http://localhost:*|http://\[::1\]:*) ;;
	*) echo "fleet_resource_probe: refusing non-loopback MCP URL: $MCP_URL" >&2; exit 2 ;;
esac

read_rss_kb_by_pattern() {
	local pat="$1"
	local total=0
	local count=0
	local pid rss
	for pid in $(ps 2>/dev/null | grep -E "$pat" | grep -v grep | awk '{print $1}'); do
		if [ -r "/proc/$pid/status" ]; then
			rss="$(awk '/^VmRSS:/ {print $2}' "/proc/$pid/status" 2>/dev/null || echo 0)"
			[ -n "$rss" ] || rss=0
			total=$((total + rss))
			count=$((count + 1))
		fi
	done
	printf '%s:%s' "$count" "$total"
}

mem_available_kb() {
	awk '/^MemAvailable:/ {print $2}' /proc/meminfo 2>/dev/null || echo 0
}

proc_count() {
	find /proc -maxdepth 1 -type d -name '[0-9]*' 2>/dev/null | wc -l | tr -d ' '
}

oom_count() {
	if command -v logread >/dev/null 2>&1; then
		logread 2>/dev/null | grep -ciE 'out of memory|oom-killer|killed process' || echo 0
	else
		echo "0"
	fi
}

load_avg() {
	awk '{print $1" "$2" "$3}' /proc/loadavg 2>/dev/null || echo "0 0 0"
}

net_bytes_total() {
	awk -F'[: ]+' 'NR>2 && $2 != "lo" {rx+=$3; tx+=$11} END {printf "%d:%d", rx, tx}' /proc/net/dev 2>/dev/null || echo "0:0"
}

emit() {
	if [ -n "$OUT_FILE" ]; then
		printf '%s\n' "$*" >> "$OUT_FILE"
	else
		printf '%s\n' "$*"
	fi
}

[ -n "$OUT_FILE" ] && : > "$OUT_FILE"

net_before="$(net_bytes_total)"
mcp_idle="$(read_rss_kb_by_pattern 'openwrt-mcp.*serve')"
pi_idle="$(read_rss_kb_by_pattern 'pi-coding-agent|/usr/sbin/multica-pi-cli|(^|/)pi( |$)')"
multica_stat="$(read_rss_kb_by_pattern 'multica')"
pico_idle="$(read_rss_kb_by_pattern 'picoclaw gateway')"

mcp_peak_rss="${mcp_idle#*:}"
mcp_probe_status="skipped_no_token"

if [ -n "$MCP_TOKEN_FILE" ]; then
	if [ -r "$MCP_TOKEN_FILE" ] && command -v curl >/dev/null 2>&1; then
		# Pass token via stdin curl config so it never appears in process argv/logs.
		payload='{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"ubus_list","arguments":{}}}'
		(
			printf 'header = "Authorization: Bearer %s"\n' "$(cat "$MCP_TOKEN_FILE")"
			printf 'header = "Content-Type: application/json"\n'
			printf 'header = "Accept: application/json, text/event-stream"\n'
		) | curl -fsS --max-time 10 -K - -X POST -d "$payload" "$MCP_URL" >/dev/null 2>&1 &
		c_pid=$!
		while kill -0 "$c_pid" 2>/dev/null; do
			cur="$(read_rss_kb_by_pattern 'openwrt-mcp.*serve')"
			cur_rss="${cur#*:}"
			[ "$cur_rss" -gt "$mcp_peak_rss" ] && mcp_peak_rss="$cur_rss"
			sleep 0.1 2>/dev/null || sleep 1
		done
		if wait "$c_pid"; then
			mcp_probe_status="ok"
		else
			mcp_probe_status="error"
		fi
	else
		mcp_probe_status="token_unreadable_or_no_curl"
	fi
fi

sleep "$INTERVAL_SECS" 2>/dev/null || true
net_after="$(net_bytes_total)"
mem_avail="$(mem_available_kb)"
procs="$(proc_count)"
ooms="$(oom_count)"
load="$(load_avg)"
pi_after="$(read_rss_kb_by_pattern 'pi-coding-agent|/usr/sbin/multica-pi-cli|(^|/)pi( |$)')"

rx_b="${net_before%%:*}"; tx_b="${net_before#*:}"
rx_a="${net_after%%:*}"; tx_a="${net_after#*:}"
rx_delta=$((rx_a - rx_b))
tx_delta=$((tx_a - tx_b))

emit "{"
emit "  \"device\": \"$DEVICE\","
emit "  \"timestamp\": \"$(date -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || echo unknown)\","
emit "  \"read_only\": true,"
emit "  \"mem_available_kb\": $mem_avail,"
emit "  \"load_avg\": \"$load\","
emit "  \"process_count\": $procs,"
emit "  \"oom_events\": $ooms,"
emit "  \"net_rx_delta_bytes\": $rx_delta,"
emit "  \"net_tx_delta_bytes\": $tx_delta,"
emit "  \"openwrt_mcp_idle_count\": ${mcp_idle%%:*},"
emit "  \"openwrt_mcp_idle_rss_kb\": ${mcp_idle#*:},"
emit "  \"openwrt_mcp_peak_rss_kb\": $mcp_peak_rss,"
emit "  \"openwrt_mcp_probe_status\": \"$mcp_probe_status\","
emit "  \"pi_idle_count\": ${pi_idle%%:*},"
emit "  \"pi_idle_rss_kb\": ${pi_idle#*:},"
emit "  \"pi_post_count\": ${pi_after%%:*},"
emit "  \"pi_post_rss_kb\": ${pi_after#*:},"
emit "  \"multica_count\": ${multica_stat%%:*},"
emit "  \"multica_rss_kb\": ${multica_stat#*:},"
emit "  \"picoclaw_count\": ${pico_idle%%:*},"
emit "  \"picoclaw_rss_kb\": ${pico_idle#*:}"
if [ "$DEVICE" = "re-ss-01" ]; then
	emit "  ,\"ress01_note\": \"Verify on-demand Pi launch, single-task concurrency (max_concurrent_tasks=1), and RSS release post-task\""
fi
emit "}"
