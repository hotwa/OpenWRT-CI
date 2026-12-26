#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT_DIR/Scripts/cpe5g-ipv6/quota-monthly-reset.sh"
[ -x "$SCRIPT" ]
sh -n "$SCRIPT"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/quota" "$TMP/bin"

printf '/dev/mmcblk0p27 /data ext4 rw,noatime 0 0\n' > "$TMP/mounts"
cat > "$TMP/quota/monthly-reset.json" <<'JSON'
{"version":1,"enabled":true,"limit":"42949672960","timezone":"Asia/Shanghai"}
JSON
cat > "$TMP/quota/ledger.json" <<'JSON'
{"version":1,"boot":"11111111-2222-3333-4444-555555555555","rx":"100","tx":"200","used":"300"}
JSON
chmod 600 "$TMP/quota/ledger.json"
CUR_MONTH="$(TZ=Asia/Shanghai date +%Y-%m)"
PREV_MONTH="2025-11"
cat > "$TMP/quota/monthly-reset-state.json" <<JSON
{"version":1,"month":"$PREV_MONTH","phase":"complete","started":1700000000,"completed":1700000010}
JSON

: > "$TMP/adb.log"
cat > "$TMP/fake_adb.py" <<'PY'
import os, sys
cmd = sys.argv[1] if len(sys.argv) > 1 else ""
with open(os.environ["MOCK_ADB_LOG"], "a", encoding="utf-8") as f:
    f.write(cmd + "\n")
if "boot_id" in cmd:
    print("11111111-2222-3333-4444-555555555555")
    print("---")
    print("5000")
    print("---")
    print("7000")
    print("---")
    print("traffic_switch|1")
    print("traffic_much|42949672960")
elif "vnstat" in cmd:
    if os.environ.get("MOCK_FAIL_RESET") == "1":
        sys.exit(1)
    print("CPE6_MONTHLY_RESET_OK")
PY

run_reset() {
  MOCK_ADB_LOG="$TMP/adb.log" \
  CPE_QUOTA_DIR="$TMP/quota" \
  CPE_QUOTA_MOUNTS_FILE="$TMP/mounts" \
  CPE_QUOTA_RESET_LOCK="$TMP/reset.lock" \
  CPE_USB_ADB_PY="$TMP/fake_adb.py" \
  sh "$SCRIPT" "$@"
}

# 1. --dry-run does not mutate state or ledger
out="$(run_reset --dry-run)"
printf '%s' "$out" | grep -Fq '"dry_run":true'
[ "$(jq -r '.used' "$TMP/quota/ledger.json")" = "300" ]
[ "$(jq -r '.month' "$TMP/quota/monthly-reset-state.json")" = "$PREV_MONTH" ]

# 2. Failed modem reset keeps ledger untouched and records phase=failed
if MOCK_FAIL_RESET=1 run_reset 2>/dev/null; then
  echo "FAIL: should fail when modem reset fails" >&2
  exit 1
fi
[ "$(jq -r '.used' "$TMP/quota/ledger.json")" = "300" ]
[ "$(jq -r '.phase' "$TMP/quota/monthly-reset-state.json")" = "failed" ]

# 3. Successful reset backs up ledger, resets used=0 at baseline, marks complete
run_reset 2>/dev/null
[ "$(jq -r '.used' "$TMP/quota/ledger.json")" = "0" ]
[ "$(jq -r '.rx' "$TMP/quota/ledger.json")" = "5000" ]
[ "$(jq -r '.tx' "$TMP/quota/ledger.json")" = "7000" ]
[ "$(jq -r '.month' "$TMP/quota/monthly-reset-state.json")" = "$CUR_MONTH" ]
[ "$(jq -r '.phase' "$TMP/quota/monthly-reset-state.json")" = "complete" ]
ls "$TMP/quota/history/"*/ledger.json.before >/dev/null
# Must NOT disable traffic_switch
! grep -Fq 'traffic_switch' "$TMP/adb.log" || ! grep -Fq 'UPDATE config' "$TMP/adb.log"

# 4. Second run in same month is idempotent no-op
calls_before="$(grep -c 'vnstat' "$TMP/adb.log" || true)"
run_reset 2>/dev/null
calls_after="$(grep -c 'vnstat' "$TMP/adb.log" || true)"
[ "$calls_before" = "$calls_after" ]

# 5. Unmounted /data refuses safely
printf 'tmpfs /data tmpfs rw 0 0\n' > "$TMP/mounts"
if run_reset --force 2>/dev/null; then
  echo "FAIL: must refuse non-persistent /data" >&2
  exit 1
fi

echo "PASS: test_cpe_quota_monthly_reset.sh"
