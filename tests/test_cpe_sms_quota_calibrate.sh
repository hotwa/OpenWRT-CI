#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT_DIR/Scripts/cpe5g-ipv6/sms-quota-calibrate.sh"
[ -x "$SCRIPT" ]
sh -n "$SCRIPT"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/quota" "$TMP/run"

cat > "$TMP/fake_adb.py" <<'PY'
import os, sys
cmd = sys.argv[1] if len(sys.argv) > 1 else ""
mode = os.environ.get("MOCK_SMS_MODE", "traffic")
if "coalesce(max(id),0)" in cmd:
    print("63")
elif "SendMessage" in cmd:
    print('method return object path "/ril_0/message_MOCK"')
elif "FROM sms" in cmd:
    if mode == "promo":
        print("64|1798287160|【湖北电信权益超市】尊敬的客户，您的红包已发放至号码18900000000权益账户。")
    elif mode == "empty":
        pass
    elif mode == "over":
        print("65|1798287160|【套餐用量查询】截至本月28日10时00分,国内上网流量94.29G(含上月结转31.29G),已使用90.00G。【中国电信】")
    else:
        print("64|1798287160|【套餐用量查询】尊敬的用户，您好！截至本月26日20时12分,您订购的5G云套餐十全十美199元档包含：国内语音时长1000分钟,已使用104分钟;国内上网流量94.29G(含上月结转31.29G),已使用72.94G。【中国电信】")
PY

run_sms() {
  CPE_QUOTA_DIR="$TMP/quota" \
  CPE_SMS_STATUS_FILE="$TMP/run/sms-calibration.json" \
  CPE_SMS_LAST_FILE="$TMP/quota/sms-calibration-last.json" \
  CPE_SMS_CONFIG_FILE="$TMP/quota/sms-calibrate.json" \
  CPE_SMS_LOCK_DIR="$TMP/sms.lock" \
  CPE_USB_ADB_PY="$TMP/fake_adb.py" \
  sh "$SCRIPT" "$@"
}

# 1. --dry-run
run_sms --dry-run | grep -Fq '"dry_run":true'

# 2. Real Hubei Telecom 10001 SMS format (--parse-latest)
out="$(MOCK_SMS_MODE=traffic run_sms --parse-latest)"
[ "$(jq -r '.ok' <<<"$out")" = "true" ]
[ "$(jq -r '.total_gb' <<<"$out")" = "94.29" ]
[ "$(jq -r '.carryover_gb' <<<"$out")" = "31.29" ]
[ "$(jq -r '.used_gb' <<<"$out")" = "72.94" ]
[ "$(jq -r '.remaining_gb' <<<"$out")" = "21.35" ]
[ "$(jq -r '.alert_level' <<<"$out")" = "ok" ]
! grep -Eq '18900000000' "$TMP/run/sms-calibration.json"

# 3. High usage (>=90%) triggers crit_90
out2="$(MOCK_SMS_MODE=over run_sms --parse-latest)"
[ "$(jq -r '.alert_level' <<<"$out2")" = "crit_90" ]

# 4. Promo SMS is ignored fail-soft and preserves previous valid reading
MOCK_SMS_MODE=promo run_sms --parse-latest 2>/dev/null
[ "$(jq -r '.alert_level' "$TMP/run/sms-calibration.json")" = "crit_90" ]

# 5. Adaptive auto mode does NOT re-send immediately after fresh reading
out3="$(MOCK_SMS_MODE=traffic run_sms 2>&1)"
printf '%s' "$out3" | grep -Fq 'adaptive cadence not due'

# 6. ConfigureCpeIpv6.sh stages both new helpers
mkdir -p "$TMP/overlay/usr/libexec"
printf '#!/bin/sh\n' > "$TMP/overlay/usr/libexec/cpe5g-mwan3-gated-reconcile"
chmod +x "$TMP/overlay/usr/libexec/cpe5g-mwan3-gated-reconcile"
bash "$ROOT_DIR/Scripts/ConfigureCpeIpv6.sh" "$TMP/overlay" true >/dev/null
[ -x "$TMP/overlay/usr/libexec/cpe5g-ipv6/quota-monthly-reset.sh" ]
[ -x "$TMP/overlay/usr/libexec/cpe5g-ipv6/sms-quota-calibrate.sh" ]
grep -Fq 'managed-cpe-quota-monthly' "$TMP/overlay/etc/uci-defaults/93-cpe-5g-ipv6"
grep -Fq 'managed-cpe-sms-calibrate' "$TMP/overlay/etc/uci-defaults/93-cpe-5g-ipv6"

echo "PASS: test_cpe_sms_quota_calibrate.sh"
