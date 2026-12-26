#!/bin/sh
# Fail-soft, zero-resident-RAM China Telecom 10001 SMS traffic calibrator for CPE-5G S13.
# Sends free "108" query SMS via UDX710 oFono MessageManager over locked USB ADB,
# polls 6677.db for the official reply, parses total/carryover/used/remaining GB,
# and persists redacted status JSON (never logs phone numbers or account details).
set -eu

QUOTA_DIR="${CPE_QUOTA_DIR:-/data/cpe5g-quota}"
STATUS_FILE="${CPE_SMS_STATUS_FILE:-/var/run/cpe5g-ipv6/sms-calibration.json}"
LAST_FILE="${CPE_SMS_LAST_FILE:-$QUOTA_DIR/sms-calibration-last.json}"
CONFIG_FILE="${CPE_SMS_CONFIG_FILE:-$QUOTA_DIR/sms-calibrate.json}"
USB_ADB_PY="${CPE_USB_ADB_PY:-/usr/libexec/cpe5g-ipv6/usb-adb-shell.py}"
PYTHON_BIN="${CPE_PYTHON_BIN:-python3}"
LOCK_DIR="${CPE_SMS_LOCK_DIR:-/var/run/cpe5g-sms-calibrate.lock}"

MODE="auto"
for arg in "$@"; do
	case "$arg" in
		--send) MODE="send" ;;
		--parse-latest) MODE="parse-latest" ;;
		--dry-run) MODE="dry-run" ;;
		-h|--help)
			echo "usage: $0 [--send|--parse-latest|--dry-run]"
			exit 0
			;;
		*) echo "unknown option: $arg" >&2; exit 1 ;;
	esac
done

log_msg() {
	level="$1"
	shift
	if command -v logger >/dev/null 2>&1; then
		logger -t cpe5g-sms-calibrate -p "daemon.$level" -- "$*" 2>/dev/null || true
	fi
	printf 'cpe5g-sms-calibrate [%s]: %s\n' "$level" "$*" >&2
}

release_lock() {
	rmdir "$LOCK_DIR" 2>/dev/null || true
}

write_json_atomic() {
	target="$1"
	payload="$2"
	dir="$(dirname "$target")"
	mkdir -p -m 700 "$dir"
	tmp="$target.$$.tmp"
	printf '%s\n' "$payload" >"$tmp"
	chmod 600 "$tmp"
	mv "$tmp" "$target"
}

run_adb() {
	"$PYTHON_BIN" "$USB_ADB_PY" "$1"
}

parse_sms_reply() {
	SMS_TEXT="$1" "$PYTHON_BIN" - "${2:-}" "${3:-}" <<'PYEOF'
import json, os, re, sys, time

text = os.environ.get("SMS_TEXT", "")
sms_id = sys.argv[1] if len(sys.argv) > 1 else ""
sms_ts = sys.argv[2] if len(sys.argv) > 2 else ""

def to_gb(val, unit):
    v = float(val)
    u = unit.upper()
    if u in ("TB", "T"):
        return v * 1024.0
    if u in ("MB", "M"):
        return v / 1024.0
    if u in ("KB", "K"):
        return v / (1024.0 * 1024.0)
    return v

total_gb = None
carryover_gb = None
used_gb = None
remaining_gb = None

# Format 1 (Hubei Telecom verified 2026-12-26):
# 国内上网流量94.29G(含上月结转31.29G),已使用72.94G
m_total = re.search(r'(?:国内上网流量|国内通用流量|通用流量|上网流量|总流量)[^\d]{0,8}([0-9]+(?:\.[0-9]+)?)\s*(TB|GB|MB|KB|T|G|M|K)', text, re.I)
if m_total:
    total_gb = to_gb(m_total.group(1), m_total.group(2))

m_carry = re.search(r'结转[^\d]{0,6}([0-9]+(?:\.[0-9]+)?)\s*(TB|GB|MB|KB|T|G|M|K)', text, re.I)
if m_carry:
    carryover_gb = to_gb(m_carry.group(1), m_carry.group(2))

m_used = re.search(r'(?:已使用|已用)(?:流量)?[^\d]{0,6}([0-9]+(?:\.[0-9]+)?)\s*(TB|GB|MB|KB|T|G|M|K)', text, re.I)
if m_used:
    used_gb = to_gb(m_used.group(1), m_used.group(2))

m_rem = re.search(r'(?:剩余|可用)(?:流量)?[^\d]{0,6}([0-9]+(?:\.[0-9]+)?)\s*(TB|GB|MB|KB|T|G|M|K)', text, re.I)
if m_rem:
    remaining_gb = to_gb(m_rem.group(1), m_rem.group(2))

# Reject non-traffic SMS (e.g. promotional messages)
if total_gb is None and used_gb is None and remaining_gb is None:
    sys.exit(2)

# Infer missing field if two are present
if remaining_gb is None and total_gb is not None and used_gb is not None:
    remaining_gb = max(0.0, round(total_gb - used_gb, 3))
if used_gb is None and total_gb is not None and remaining_gb is not None:
    used_gb = max(0.0, round(total_gb - remaining_gb, 3))
if total_gb is None and used_gb is not None and remaining_gb is not None:
    total_gb = round(used_gb + remaining_gb, 3)

if used_gb is None or total_gb is None or total_gb <= 0:
    sys.exit(2)

ratio_pct = round((used_gb * 100.0) / total_gb, 2)
if ratio_pct >= 100:
    alert = "over_100"
elif ratio_pct >= 90:
    alert = "crit_90"
elif ratio_pct >= 80:
    alert = "warn_80"
else:
    alert = "ok"

m_asof = re.search(r'截至([^\n，,。！!]+)', text)
as_of = m_asof.group(1).strip() if m_asof else ""

out = {
    "ok": True,
    "source": "china-telecom-10001-sms",
    "sms_id": int(sms_id) if sms_id.isdigit() else None,
    "sms_timestamp": int(sms_ts) if sms_ts.isdigit() else None,
    "as_of": as_of,
    "total_gb": round(total_gb, 3),
    "carryover_gb": round(carryover_gb, 3) if carryover_gb is not None else None,
    "used_gb": round(used_gb, 3),
    "remaining_gb": round(remaining_gb, 3) if remaining_gb is not None else None,
    "ratio_pct": ratio_pct,
    "alert_level": alert,
    "updated": int(time.time()),
}
print(json.dumps(out, ensure_ascii=False))
PYEOF
}

mkdir "$LOCK_DIR" 2>/dev/null || {
	log_msg notice "another sms-quota-calibrate holds $LOCK_DIR; exiting"
	exit 0
}
trap release_lock EXIT HUP INT TERM

# Determine adaptive interval for mode=auto
if [ "$MODE" = "auto" ]; then
	if [ -r "$CONFIG_FILE" ] && "$PYTHON_BIN" -c 'import json,sys; d=json.load(open(sys.argv[1])); sys.exit(0 if d.get("enabled", True) else 1)' "$CONFIG_FILE" 2>/dev/null; then
		:
	elif [ -r "$CONFIG_FILE" ]; then
		log_msg notice "disabled via $CONFIG_FILE"
		exit 0
	fi
	if [ -r "$LAST_FILE" ]; then
		should_send="$("$PYTHON_BIN" - "$LAST_FILE" <<'PYEOF' 2>/dev/null || echo 1
import json, sys, time
try:
    d = json.load(open(sys.argv[1]))
    pct = float(d.get("ratio_pct", 0) or 0)
    updated = int(d.get("updated", 0) or 0)
except Exception:
    print(1); sys.exit(0)
# Adaptive cadence: >=80% -> 6h, >=50% -> 24h, <50% -> 72h
if pct >= 80:
    interval = 6 * 3600
elif pct >= 50:
    interval = 24 * 3600
else:
    interval = 72 * 3600
print(1 if (time.time() - updated) >= interval else 0)
PYEOF
)"
		if [ "$should_send" = "0" ]; then
			log_msg notice "adaptive cadence not due yet; keeping cached reading"
			exit 0
		fi
	fi
	MODE="send"
fi

if [ "$MODE" = "dry-run" ]; then
	printf '{"ok":true,"dry_run":true,"target":"10001","query":"108","adb_helper":"%s"}\n' "$USB_ADB_PY"
	exit 0
fi

if [ "$MODE" = "parse-latest" ]; then
	latest="$(run_adb "sqlite3 /home/root/6677/6677.db \"SELECT id,timestamp,content FROM sms WHERE sender LIKE '%10001%' AND (content LIKE '%流量%' OR content LIKE '%已使用%' OR content LIKE '%已用%') ORDER BY id DESC LIMIT 1;\"" 2>/dev/null | tr -d '\r' || true)"
	if [ -z "$latest" ]; then
		log_msg warning "no 10001 traffic SMS found (fail-soft)"
		exit 0
	fi
	sms_id="$(printf '%s' "$latest" | cut -d'|' -f1)"
	sms_ts="$(printf '%s' "$latest" | cut -d'|' -f2)"
	sms_body="$(printf '%s' "$latest" | cut -d'|' -f3-)"
	if parsed="$(parse_sms_reply "$sms_body" "$sms_id" "$sms_ts")"; then
		write_json_atomic "$STATUS_FILE" "$parsed"
		write_json_atomic "$LAST_FILE" "$parsed"
		printf '%s\n' "$parsed"
		exit 0
	fi
	log_msg warning "failed to parse latest 10001 SMS (fail-soft)"
	exit 0
fi

# MODE == send
before_id="$(run_adb "sqlite3 /home/root/6677/6677.db \"SELECT coalesce(max(id),0) FROM sms;\"" 2>/dev/null | tr -d '\r\n' || echo "")"
case "$before_id" in ''|*[!0-9]*)
	log_msg warning "cannot read 6677.db sms max(id) (fail-soft)"
	exit 0
	;;
esac

if ! run_adb 'dbus-send --system --print-reply --dest=org.ofono /ril_0 org.ofono.MessageManager.SendMessage string:"10001" string:"108"' >/dev/null 2>&1; then
	log_msg warning "oFono SendMessage failed (fail-soft)"
	exit 0
fi

i=0
while [ "$i" -lt 12 ]; do
	sleep 3
	reply="$(run_adb "sqlite3 /home/root/6677/6677.db \"SELECT id,timestamp,content FROM sms WHERE id > ${before_id} AND sender LIKE '%10001%' ORDER BY id DESC LIMIT 1;\"" 2>/dev/null | tr -d '\r' || true)"
	if [ -n "$reply" ]; then
		sms_id="$(printf '%s' "$reply" | cut -d'|' -f1)"
		sms_ts="$(printf '%s' "$reply" | cut -d'|' -f2)"
		sms_body="$(printf '%s' "$reply" | cut -d'|' -f3-)"
		if parsed="$(parse_sms_reply "$sms_body" "$sms_id" "$sms_ts")"; then
			write_json_atomic "$STATUS_FILE" "$parsed"
			write_json_atomic "$LAST_FILE" "$parsed"
			log_msg notice "10001 SMS calibration updated"
			printf '%s\n' "$parsed"
			exit 0
		fi
		log_msg warning "received non-matching 10001 SMS (id=$sms_id); keeping last reading"
	fi
	i=$((i + 1))
done

log_msg warning "timed out waiting for 10001 SMS reply (fail-soft)"
exit 0
