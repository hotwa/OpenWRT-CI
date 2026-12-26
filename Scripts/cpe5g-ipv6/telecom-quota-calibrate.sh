#!/bin/sh
# Fail-soft, zero-resident-RAM China Telecom traffic calibration helper for CPE-5G.
# Queries a Tailnet-only ChinaTelecomMonitor /summary endpoint (hosted on cs02-11
# or an external host) and records carrier-reported usage without ever risking a
# cellular disconnect on API failure, timeout, captcha, or schema drift.
set -eu

CONFIG_FILE="${CPE_TELECOM_CONFIG:-/data/cpe5g-quota/telecom-calibrate.json}"
STATUS_FILE="${CPE_TELECOM_STATUS:-/var/run/cpe5g-ipv6/telecom-calibration.json}"
MAX_TIMEOUT="${CPE_TELECOM_TIMEOUT:-10}"

log_msg() {
	level="$1"
	shift
	if command -v logger >/dev/null 2>&1; then
		logger -t cpe5g-telecom-calibrate -p "daemon.$level" "$*" 2>/dev/null || true
	fi
	printf 'cpe5g-telecom-calibrate [%s]: %s\n' "$level" "$*" >&2
}

json_get() {
	file="$1"
	expr="$2"
	if command -v jsonfilter >/dev/null 2>&1; then
		jsonfilter -i "$file" -e "$expr" 2>/dev/null || true
	elif command -v jq >/dev/null 2>&1; then
		jq_expr="$(printf '%s' "$expr" | sed 's/^@//')"
		jq -r "($jq_expr) // empty" "$file" 2>/dev/null || true
	fi
}

write_status_atomic() {
	payload="$1"
	dir="$(dirname "$STATUS_FILE")"
	mkdir -p -m 700 "$dir" 2>/dev/null || true
	tmp="$STATUS_FILE.$$.tmp"
	printf '%s\n' "$payload" >"$tmp"
	chmod 600 "$tmp" 2>/dev/null || true
	mv "$tmp" "$STATUS_FILE"
}

write_error_preserve_last() {
	detail="$1"
	now_ts="$(date +%s 2>/dev/null || echo 0)"
	log_msg warning "calibration skipped (fail-soft): $detail"
	if [ -s "$STATUS_FILE" ]; then
		return 0
	fi
	write_status_atomic "{\"ok\":false,\"detail\":\"$detail\",\"updated\":$now_ts}"
}

is_allowed_url() {
	url="$1"
	case "$url" in
		http://*|https://*) ;;
		*) return 1 ;;
	esac
	host="${url#*://}"
	host="${host%%/*}"
	host="${host%%:*}"
	case "$host" in
		100.64.*|100.65.*|100.66.*|100.67.*|100.68.*|100.69.*|100.7[0-9].*|100.8[0-9].*|100.9[0-9].*|100.1[01][0-9].*|100.12[0-7].*) return 0 ;;
		192.168.*|10.*|127.0.0.1|*.hs.jmsu.top|*.ts.net) return 0 ;;
		*) return 1 ;;
	esac
}

# Convert values like "12.34GB", "12.34", "512MB", "1024KB", "123456" into MiB integer.
parse_to_mib() {
	raw="$(printf '%s' "$1" | tr -d '[:space:]' | tr 'a-z' 'A-Z')"
	[ -n "$raw" ] || return 1
	awk -v s="$raw" '
		BEGIN {
			if (match(s, /^([0-9]+(\.[0-9]+)?)(B|KB|KIB|MB|MIB|GB|GIB|TB|TIB)?$/)) {
				num = s
				unit = ""
				if (match(s, /(KIB|MIB|GIB|TIB|KB|MB|GB|TB|B)$/)) {
					unit = substr(s, RSTART, RLENGTH)
					num = substr(s, 1, RSTART - 1)
				}
				v = num + 0
				if (unit == "" || unit == "GB" || unit == "GIB") mib = v * 1024
				else if (unit == "TB" || unit == "TIB") mib = v * 1024 * 1024
				else if (unit == "MB" || unit == "MIB") mib = v
				else if (unit == "KB" || unit == "KIB") mib = v / 1024
				else if (unit == "B") mib = v / (1024 * 1024)
				else exit 1
				printf "%d\n", int(mib + 0.5)
				exit 0
			}
			exit 1
		}'
}

if [ ! -r "$CONFIG_FILE" ]; then
	exit 0
fi

enabled="$(json_get "$CONFIG_FILE" '@.enabled')"
case "$enabled" in
	true|1) ;;
	*) exit 0 ;;
esac

endpoint="$(json_get "$CONFIG_FILE" '@.endpoint')"
if [ -z "$endpoint" ]; then
	write_error_preserve_last "missing-endpoint"
	exit 0
fi
if ! is_allowed_url "$endpoint"; then
	write_error_preserve_last "endpoint-not-tailnet-or-rfc1918"
	exit 0
fi

limit_gib="$(json_get "$CONFIG_FILE" '@.limit_gib')"
[ -n "$limit_gib" ] || limit_gib=40
case "$limit_gib" in ''|*[!0-9]*) limit_gib=40 ;; esac
[ "$limit_gib" -gt 0 ] || limit_gib=40

tmp_resp="$(mktemp 2>/dev/null || printf '/tmp/cpe-telecom.%s' "$$")"
trap 'rm -f "$tmp_resp"' EXIT

if ! command -v curl >/dev/null 2>&1; then
	write_error_preserve_last "curl-unavailable"
	exit 0
fi

if ! curl -fsS --connect-timeout 5 --max-time "$MAX_TIMEOUT" "$endpoint" -o "$tmp_resp" 2>/dev/null; then
	write_error_preserve_last "api-request-failed"
	exit 0
fi

# Prefer ChinaTelecomMonitor commonUse/commonTotal (general mobile data); fallback to flowUse/flowTotal.
used_raw=""
total_raw=""
for expr in '@.commonUse' '@.data.commonUse' '@.summary.commonUse' '@.flowUse' '@.data.flowUse' '@.summary.flowUse'; do
	v="$(json_get "$tmp_resp" "$expr")"
	if [ -n "$v" ]; then
		used_raw="$v"
		break
	fi
done
for expr in '@.commonTotal' '@.data.commonTotal' '@.summary.commonTotal' '@.flowTotal' '@.data.flowTotal' '@.summary.flowTotal'; do
	v="$(json_get "$tmp_resp" "$expr")"
	if [ -n "$v" ]; then
		total_raw="$v"
		break
	fi
done

used_mib="$(parse_to_mib "$used_raw" || true)"
if [ -z "$used_mib" ]; then
	write_error_preserve_last "unrecognized-usage-field"
	exit 0
fi
total_mib="$(parse_to_mib "$total_raw" || true)"
limit_mib=$(( limit_gib * 1024 ))
denom_mib="$limit_mib"
if [ -n "$total_mib" ] && [ "$total_mib" -gt 0 ] && [ "$total_mib" -lt "$limit_mib" ]; then
	denom_mib="$total_mib"
fi
pct=$(( used_mib * 100 / denom_mib ))
used_bytes=$(( used_mib * 1048576 ))
total_bytes=$(( denom_mib * 1048576 ))

alert_level="ok"
if [ "$pct" -ge 100 ]; then
	alert_level="over_100"
	log_msg warning "carrier usage ${used_mib}MiB/${denom_mib}MiB (${pct}%) reached/exceeded cap!"
elif [ "$pct" -ge 90 ]; then
	alert_level="crit_90"
	log_msg warning "carrier usage ${used_mib}MiB/${denom_mib}MiB (${pct}%) >= 90%"
elif [ "$pct" -ge 80 ]; then
	alert_level="warn_80"
	log_msg notice "carrier usage ${used_mib}MiB/${denom_mib}MiB (${pct}%) >= 80%"
fi

now_ts="$(date +%s 2>/dev/null || echo 0)"
write_status_atomic "{\"ok\":true,\"source\":\"china-telecom-monitor\",\"used_mib\":$used_mib,\"used_bytes\":$used_bytes,\"total_mib\":$denom_mib,\"total_bytes\":$total_bytes,\"ratio_pct\":$pct,\"alert_level\":\"$alert_level\",\"updated\":$now_ts}"
exit 0
