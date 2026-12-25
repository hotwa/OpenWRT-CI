#!/bin/sh
# Read-only resource telemetry probe for JDCloud OpenWrt fleet devices.
# Never modifies /etc, never restarts services, and never prints bearer tokens.
set -eu

DEVICE="${FLEET_DEVICE:-unknown}"
INTERVAL_SECS="${PROBE_INTERVAL_SECS:-1}"
MCP_URL="${OPENWRT_MCP_URL:-http://127.0.0.1:8730/mcp}"
MCP_TOKEN_FILE="${OPENWRT_MCP_TOKEN_FILE:-}"
PROC_DIR="${FLEET_PROC_DIR:-/proc}"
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

sanitize_uint() {
	printf '%s\n' "${1:-0}" | LC_ALL=C tr -d '\000-\011\013-\037\177' | awk '
		match($0, /[0-9]+/) { print substr($0, RSTART, RLENGTH); found=1; exit }
		END { if (!found) print "0" }
	'
}

sanitize_int() {
	printf '%s\n' "${1:-0}" | LC_ALL=C tr -d '\000-\011\013-\037\177' | awk '
		match($0, /-?[0-9]+/) { print substr($0, RSTART, RLENGTH); found=1; exit }
		END { if (!found) print "0" }
	'
}

sanitize_json_str() {
	printf '%s' "${1:-}" \
		| LC_ALL=C tr '\011\012\015' '   ' \
		| LC_ALL=C tr -d '\000-\037\177' \
		| sed 's/\\/\\\\/g; s/"/\\"/g; s/  */ /g; s/^ //; s/ $//'
}

read_rss_kb_by_pattern() {
	pat="$1"
	total=0
	count=0
	for pid in $(ps 2>/dev/null | grep -E "$pat" | grep -v grep | awk '{print $1}'); do
		pid_clean="$(sanitize_uint "$pid")"
		if [ "$pid_clean" != "0" ] && [ -r "$PROC_DIR/$pid_clean/status" ]; then
			raw_rss="$(LC_ALL=C tr -d '\000' < "$PROC_DIR/$pid_clean/status" 2>/dev/null | awk '/^VmRSS:/ {print $2; exit}' || true)"
			rss="$(sanitize_uint "$raw_rss")"
			total=$((total + rss))
			count=$((count + 1))
		fi
	done
	printf '%s:%s' "$count" "$total"
}

mem_available_kb() {
	if [ -r "$PROC_DIR/meminfo" ]; then
		raw_mem="$(LC_ALL=C tr -d '\000' < "$PROC_DIR/meminfo" 2>/dev/null | awk '/^MemAvailable:/ {print $2; exit}' || true)"
		sanitize_uint "$raw_mem"
	else
		printf '0'
	fi
}

proc_count() {
	raw_procs="$(find "$PROC_DIR" -maxdepth 1 -type d -name '[0-9]*' 2>/dev/null | wc -l || true)"
	sanitize_uint "$raw_procs"
}

oom_count() {
	if command -v logread >/dev/null 2>&1; then
		raw_oom="$(logread 2>/dev/null | grep -ciE 'out of memory|oom-killer|killed process' || true)"
		sanitize_uint "$raw_oom"
	else
		printf '0'
	fi
}

load_avg() {
	raw_load=""
	if [ -r "$PROC_DIR/loadavg" ]; then
		raw_load="$(LC_ALL=C tr -d '\000' < "$PROC_DIR/loadavg" 2>/dev/null | awk 'NR==1 && NF>=3 {printf "%s %s %s", $1, $2, $3; exit}' || true)"
	fi
	clean_load="$(sanitize_json_str "$raw_load")"
	if [ -n "$clean_load" ]; then
		printf '%s' "$clean_load"
	else
		printf '0 0 0'
	fi
}

net_bytes_total() {
	if [ -r "$PROC_DIR/net/dev" ]; then
		raw_net="$(LC_ALL=C tr -d '\000' < "$PROC_DIR/net/dev" 2>/dev/null | awk -F'[: ]+' 'NR>2 && $2 != "lo" {rx+=$3; tx+=$11} END {printf "%.0f:%.0f", rx+0, tx+0}' || true)"
		rx_clean="$(sanitize_uint "${raw_net%%:*}")"
		tx_clean="$(sanitize_uint "${raw_net#*:}")"
		printf '%s:%s' "$rx_clean" "$tx_clean"
	else
		printf '0:0'
	fi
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

mcp_peak_rss="$(sanitize_uint "${mcp_idle#*:}")"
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
			cur_rss="$(sanitize_uint "${cur#*:}")"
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
mem_avail="$(sanitize_uint "$(mem_available_kb)")"
procs="$(sanitize_uint "$(proc_count)")"
ooms="$(sanitize_uint "$(oom_count)")"
load="$(load_avg)"
pi_after="$(read_rss_kb_by_pattern 'pi-coding-agent|/usr/sbin/multica-pi-cli|(^|/)pi( |$)')"

rx_b="$(sanitize_uint "${net_before%%:*}")"; tx_b="$(sanitize_uint "${net_before#*:}")"
rx_a="$(sanitize_uint "${net_after%%:*}")"; tx_a="$(sanitize_uint "${net_after#*:}")"
rx_delta="$(sanitize_int "$((rx_a - rx_b))")"
tx_delta="$(sanitize_int "$((tx_a - tx_b))")"

device_json="$(sanitize_json_str "$DEVICE")"
ts_raw="$(date -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || printf 'unknown')"
ts_json="$(sanitize_json_str "$ts_raw")"
[ -n "$ts_json" ] || ts_json="unknown"
mcp_status_json="$(sanitize_json_str "$mcp_probe_status")"

mcp_idle_cnt="$(sanitize_uint "${mcp_idle%%:*}")"
mcp_idle_rss="$(sanitize_uint "${mcp_idle#*:}")"
pi_idle_cnt="$(sanitize_uint "${pi_idle%%:*}")"
pi_idle_rss="$(sanitize_uint "${pi_idle#*:}")"
pi_post_cnt="$(sanitize_uint "${pi_after%%:*}")"
pi_post_rss="$(sanitize_uint "${pi_after#*:}")"
multica_cnt="$(sanitize_uint "${multica_stat%%:*}")"
multica_rss="$(sanitize_uint "${multica_stat#*:}")"
pico_cnt="$(sanitize_uint "${pico_idle%%:*}")"
pico_rss="$(sanitize_uint "${pico_idle#*:}")"

emit "{"
emit "  \"device\": \"$device_json\","
emit "  \"timestamp\": \"$ts_json\","
emit "  \"read_only\": true,"
emit "  \"mem_available_kb\": $mem_avail,"
emit "  \"load_avg\": \"$load\","
emit "  \"process_count\": $procs,"
emit "  \"oom_events\": $ooms,"
emit "  \"net_rx_delta_bytes\": $rx_delta,"
emit "  \"net_tx_delta_bytes\": $tx_delta,"
emit "  \"openwrt_mcp_idle_count\": $mcp_idle_cnt,"
emit "  \"openwrt_mcp_idle_rss_kb\": $mcp_idle_rss,"
emit "  \"openwrt_mcp_peak_rss_kb\": $mcp_peak_rss,"
emit "  \"openwrt_mcp_probe_status\": \"$mcp_status_json\","
emit "  \"pi_idle_count\": $pi_idle_cnt,"
emit "  \"pi_idle_rss_kb\": $pi_idle_rss,"
emit "  \"pi_post_count\": $pi_post_cnt,"
emit "  \"pi_post_rss_kb\": $pi_post_rss,"
emit "  \"multica_count\": $multica_cnt,"
emit "  \"multica_rss_kb\": $multica_rss,"
emit "  \"picoclaw_count\": $pico_cnt,"
emit "  \"picoclaw_rss_kb\": $pico_rss"
if [ "$device_json" = "re-ss-01" ]; then
	emit "  ,\"ress01_note\": \"Verify on-demand Pi launch, single-task concurrency (max_concurrent_tasks=1), and RSS release post-task\""
fi
emit "}"
