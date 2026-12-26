#!/bin/sh
# Fail-soft, zero-resident-RAM China Telecom 10001 SMS traffic calibrator for CPE-5G S13.
# Sends free "108" query SMS via UDX710 oFono MessageManager over locked USB ADB,
# polls 6677.db for the official reply, parses total/carryover/used/remaining GB,
# and writes:
#   - /var/run/cpe5g-ipv6/sms-calibration.json (runtime telemetry)
#   - /data/cpe5g-quota/sms-calibration-last.json (reboot-persistent cache)
#   - /data/cpe5g-quota/carrier-guard.json (dynamic ceiling consumed by QuotaLedger)
# Never logs phone numbers or account details; fails soft on any SMS/parse error.
set -eu

QUOTA_DIR="${CPE_QUOTA_DIR:-/data/cpe5g-quota}"
STATUS_FILE="${CPE_SMS_STATUS_FILE:-/var/run/cpe5g-ipv6/sms-calibration.json}"
LAST_FILE="${CPE_SMS_LAST_FILE:-$QUOTA_DIR/sms-calibration-last.json}"
GUARD_FILE="${CPE_CARRIER_GUARD_FILE:-$QUOTA_DIR/carrier-guard.json}"
LEDGER_FILE="${CPE_LEDGER_FILE:-$QUOTA_DIR/ledger.json}"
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

# Parse full sqlite3 row "id|timestamp|multiline_content" safely without cut losing id.
parse_and_build_guard() {
	RAW_SMS_ROW="$1" \
	CFG_FILE="$CONFIG_FILE" \
	LEDGER_PATH="$LEDGER_FILE" \
	PREV_GUARD_PATH="$GUARD_FILE" \
	"$PYTHON_BIN" - <<'PYEOF'
import json, os, re, sys, time

raw = os.environ.get("RAW_SMS_ROW", "").replace("\r", "").strip()
parts = raw.split("|", 2)
if len(parts) < 3:
    sys.exit(2)
sms_id_str, sms_ts_str, text = parts[0].strip(), parts[1].strip(), parts[2]
sms_id = int(sms_id_str) if sms_id_str.isdigit() else None
sms_ts = int(sms_ts_str) if sms_ts_str.isdigit() else None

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

if total_gb is None and used_gb is None and remaining_gb is None:
    sys.exit(2)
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

# Load optional config overrides
enforce = True
buffer_gb = 2.0
hysteresis_gb = 1.0
guard_ttl = 72 * 3600
cfg_path = os.environ.get("CFG_FILE", "")
if cfg_path and os.path.isfile(cfg_path):
    try:
        cfg = json.load(open(cfg_path, encoding="utf-8"))
        if isinstance(cfg.get("enforce_carrier_cutoff"), bool):
            enforce = cfg["enforce_carrier_cutoff"]
        if isinstance(cfg.get("buffer_gb"), (int, float)) and cfg["buffer_gb"] >= 0:
            buffer_gb = float(cfg["buffer_gb"])
        if isinstance(cfg.get("hysteresis_gb"), (int, float)) and cfg["hysteresis_gb"] >= 0:
            hysteresis_gb = float(cfg["hysteresis_gb"])
        if isinstance(cfg.get("guard_ttl_seconds"), int) and cfg["guard_ttl_seconds"] >= 3600:
            guard_ttl = cfg["guard_ttl_seconds"]
    except Exception:
        pass

# Check previous blocked state for hysteresis (avoid boundary flapping)
prev_blocked = False
prev_path = os.environ.get("PREV_GUARD_PATH", "")
if prev_path and os.path.isfile(prev_path):
    try:
        prev_blocked = bool(json.load(open(prev_path, encoding="utf-8")).get("carrier_blocked", False))
    except Exception:
        prev_blocked = False

if prev_blocked:
    carrier_blocked = remaining_gb < (buffer_gb + hysteresis_gb)
else:
    carrier_blocked = remaining_gb <= buffer_gb

local_used = 0
ledger_path = os.environ.get("LEDGER_PATH", "")
if ledger_path and os.path.isfile(ledger_path):
    try:
        u = str(json.load(open(ledger_path, encoding="utf-8")).get("used", "0"))
        if u.isdigit():
            local_used = int(u)
    except Exception:
        local_used = 0

if carrier_blocked:
    effective_rem_bytes = 0
    dynamic_limit = local_used
else:
    effective_rem_bytes = max(0, int((remaining_gb - buffer_gb) * (1024 ** 3)))
    dynamic_limit = local_used + effective_rem_bytes

now = int(time.time())
os.environ["TZ"] = "Asia/Shanghai"
try:
    time.tzset()
except Exception:
    pass
month = time.strftime("%Y-%m", time.localtime(now))

status = {
    "ok": True,
    "source": "china-telecom-10001-sms",
    "sms_id": sms_id,
    "sms_timestamp": sms_ts,
    "as_of": as_of,
    "month": month,
    "total_gb": round(total_gb, 3),
    "carryover_gb": round(carryover_gb, 3) if carryover_gb is not None else None,
    "used_gb": round(used_gb, 3),
    "remaining_gb": round(remaining_gb, 3),
    "buffer_gb": round(buffer_gb, 3),
    "ratio_pct": ratio_pct,
    "carrier_blocked": carrier_blocked,
    "enforce_carrier_cutoff": enforce,
    "dynamic_limit": str(dynamic_limit),
    "alert_level": alert,
    "updated": now,
}

guard = {
    "version": 1,
    "enabled": enforce,
    "source": "china-telecom-10001-sms",
    "sms_id": sms_id,
    "sms_timestamp": sms_ts,
    "month": month,
    "total_gb": round(total_gb, 3),
    "used_gb": round(used_gb, 3),
    "remaining_gb": round(remaining_gb, 3),
    "buffer_gb": round(buffer_gb, 3),
    "ratio_pct": ratio_pct,
    "carrier_blocked": carrier_blocked,
    "anchor_local_used": str(local_used),
    "dynamic_limit": str(dynamic_limit),
    "updated": now,
    "expires_at": now + guard_ttl,
}

print(json.dumps({"status": status, "guard": guard}, ensure_ascii=False))
PYEOF
}

maybe_send_ntfy_alert() {
	prev_status_file="$1"
	new_status_json="$2"
	[ -r "$CONFIG_FILE" ] || return 0
	"$PYTHON_BIN" - "$CONFIG_FILE" "$prev_status_file" "$new_status_json" <<'PYEOF' 2>/dev/null || true
import json, os, sys, urllib.request

cfg_path, prev_path, new_raw = sys.argv[1], sys.argv[2], sys.argv[3]
try:
    cfg = json.load(open(cfg_path, encoding="utf-8"))
    url = str(cfg.get("ntfy_url", "") or "").strip()
    if not url:
        sys.exit(0)
    cur = json.loads(new_raw)
except Exception:
    sys.exit(0)

prev_level = "ok"
prev_blocked = False
if prev_path and os.path.isfile(prev_path):
    try:
        prev = json.load(open(prev_path, encoding="utf-8"))
        prev_level = str(prev.get("alert_level", "ok") or "ok")
        prev_blocked = bool(prev.get("carrier_blocked", False))
    except Exception:
        pass

cur_level = str(cur.get("alert_level", "ok") or "ok")
cur_blocked = bool(cur.get("carrier_blocked", False))

should_alert = False
if cur_blocked and not prev_blocked:
    title = "CPE-5G data cutoff triggered"
    prio = "high"
    tags = "rotating_light"
    should_alert = True
elif prev_blocked and not cur_blocked:
    title = "CPE-5G data cutoff cleared"
    prio = "default"
    tags = "white_check_mark"
    should_alert = True
elif cur_level in ("warn_80", "crit_90", "over_100") and cur_level != prev_level:
    title = f"CPE-5G quota alert: {cur_level}"
    prio = "high" if cur_level in ("crit_90", "over_100") else "default"
    tags = "warning" if cur_level == "warn_80" else "rotating_light"
    should_alert = True

if not should_alert:
    sys.exit(0)

body = (
    f"month={cur.get('month')} used={cur.get('used_gb')}G/{cur.get('total_gb')}G "
    f"({cur.get('ratio_pct')}%) rem={cur.get('remaining_gb')}G "
    f"buffer={cur.get('buffer_gb')}G blocked={cur_blocked}"
).encode("utf-8")

headers = {"Title": title, "Priority": prio, "Tags": tags}
tok_file = str(cfg.get("ntfy_token_file", "") or "").strip()
if tok_file and os.path.isfile(tok_file):
    try:
        tok = open(tok_file, encoding="utf-8").read().strip()
        if tok:
            headers["Authorization"] = f"Bearer {tok}"
    except Exception:
        pass

req = urllib.request.Request(url, data=body, headers=headers, method="POST")
try:
    with urllib.request.urlopen(req, timeout=8) as _:
        pass
except Exception:
    pass
PYEOF
}

emit_and_persist() {
	bundle="$1"
	status_json="$("$PYTHON_BIN" -c 'import json,sys; print(json.dumps(json.loads(sys.argv[1])["status"], ensure_ascii=False))' "$bundle")"
	guard_json="$("$PYTHON_BIN" -c 'import json,sys; print(json.dumps(json.loads(sys.argv[1])["guard"], ensure_ascii=False))' "$bundle")"
	maybe_send_ntfy_alert "$LAST_FILE" "$status_json"
	write_json_atomic "$STATUS_FILE" "$status_json"
	write_json_atomic "$LAST_FILE" "$status_json"
	write_json_atomic "$GUARD_FILE" "$guard_json"
	printf '%s\n' "$status_json"
}

mkdir "$LOCK_DIR" 2>/dev/null || {
	log_msg notice "another sms-quota-calibrate holds $LOCK_DIR; exiting"
	exit 0
}
trap release_lock EXIT HUP INT TERM

if [ "$MODE" = "auto" ]; then
	if [ -r "$CONFIG_FILE" ] && ! "$PYTHON_BIN" -c 'import json,sys; d=json.load(open(sys.argv[1])); sys.exit(0 if d.get("enabled", True) else 1)' "$CONFIG_FILE" 2>/dev/null; then
		log_msg notice "disabled via $CONFIG_FILE"
		exit 0
	fi
	if [ -r "$LAST_FILE" ]; then
		should_send="$("$PYTHON_BIN" - "$LAST_FILE" <<'PYEOF' 2>/dev/null || echo 1
import json, sys, time
try:
    d = json.load(open(sys.argv[1], encoding="utf-8"))
    pct = float(d.get("ratio_pct", 0) or 0)
    rem = float(d.get("remaining_gb", 999) if d.get("remaining_gb") is not None else 999)
    updated = int(d.get("updated", 0) or 0)
except Exception:
    print(1); sys.exit(0)
# Adaptive cadence: >=85% or <=5G remaining -> 1h; 70-85% -> 6h; <70% -> 24h
if pct >= 85 or rem <= 5.0:
    interval = 1 * 3600
elif pct >= 70:
    interval = 6 * 3600
else:
    interval = 24 * 3600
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
	latest="$(run_adb "sqlite3 /home/root/6677/6677.db \"SELECT id,timestamp,content FROM sms WHERE sender LIKE '%10001%' AND (content LIKE '%流量%' OR content LIKE '%已使用%' OR content LIKE '%已用%') ORDER BY id DESC LIMIT 1;\"" 2>/dev/null || true)"
	if [ -z "$latest" ]; then
		log_msg warning "no 10001 traffic SMS found (fail-soft)"
		exit 0
	fi
	if bundle="$(parse_and_build_guard "$latest")"; then
		emit_and_persist "$bundle"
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
	reply="$(run_adb "sqlite3 /home/root/6677/6677.db \"SELECT id,timestamp,content FROM sms WHERE id > ${before_id} AND sender LIKE '%10001%' ORDER BY id DESC LIMIT 1;\"" 2>/dev/null || true)"
	if [ -n "$reply" ]; then
		if bundle="$(parse_and_build_guard "$reply")"; then
			emit_and_persist "$bundle"
			log_msg notice "10001 SMS calibration and carrier guard updated"
			exit 0
		fi
		log_msg warning "received non-matching 10001 SMS; keeping last reading"
	fi
	i=$((i + 1))
done

log_msg warning "timed out waiting for 10001 SMS reply (fail-soft)"
exit 0
