#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT_DIR/Scripts/cpe5g-ipv6/sms-quota-calibrate.sh"
[ -x "$SCRIPT" ]
sh -n "$SCRIPT"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/quota" "$TMP/run"

cat > "$TMP/quota/ledger.json" <<'JSON'
{"version":1,"boot":"11111111-2222-3333-4444-555555555555","rx":"1000","tx":"2000","used":"5162875853"}
JSON
chmod 600 "$TMP/quota/ledger.json"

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
        print("66|1798287160|【湖北电信权益超市】尊敬的客户，您的红包已发放至号码18900000000权益账户。")
    elif mode == "low_rem":
        print("67|1798287200|【套餐用量查询】截至本月28日10时00分,\n国内上网流量94.29G(含上月结转31.29G),已使用92.50G。【中国电信】")
    elif mode == "hyst_hold":
        print("68|1798287260|【套餐用量查询】截至本月28日12时00分,\n国内上网流量94.29G(含上月结转31.29G),已使用91.80G。【中国电信】")
    elif mode == "new_month":
        print("69|1800000000|【套餐用量查询】截至本月01日00时10分,\n国内上网流量63.00G,已使用0.10G。【中国电信】")
    else:
        print("64|1798287160|【套餐用量查询】尊敬的用户，您好！截至本月26日20时12分,您订购的5G云套餐十全十美199元档包含：\n国内语音时长1000分钟,已使用104分钟;\n国内上网流量94.29G(含上月结转31.29G),已使用72.94G。【中国电信】")
PY

run_sms() {
  CPE_QUOTA_DIR="$TMP/quota" \
  CPE_SMS_STATUS_FILE="$TMP/run/sms-calibration.json" \
  CPE_SMS_LAST_FILE="$TMP/quota/sms-calibration-last.json" \
  CPE_CARRIER_GUARD_FILE="$TMP/quota/carrier-guard.json" \
  CPE_LEDGER_FILE="$TMP/quota/ledger.json" \
  CPE_SMS_CONFIG_FILE="$TMP/quota/sms-calibrate.json" \
  CPE_SMS_LOCK_DIR="$TMP/sms.lock" \
  CPE_USB_ADB_PY="$TMP/fake_adb.py" \
  sh "$SCRIPT" "$@"
}

# 1. --dry-run
run_sms --dry-run | grep -Fq '"dry_run":true'

# 2. Real multiline Hubei Telecom 10001 SMS -> sms_id integer + carrier-guard.json written
out="$(MOCK_SMS_MODE=traffic run_sms --parse-latest)"
# Use jq numeric comparisons (jq 1.6 emits "2" while jq 1.7 emits "2.0" for JSON 2.0).
jq -e '
  .sms_id == 64 and
  .total_gb == 94.29 and
  .carryover_gb == 31.29 and
  .used_gb == 72.94 and
  .remaining_gb == 21.35 and
  .buffer_gb == 2 and
  .carrier_blocked == false
' <<<"$out" >/dev/null
[ "$(stat -c '%a' "$TMP/quota/carrier-guard.json")" = "600" ]
[ "$(jq -r '.enabled' "$TMP/quota/carrier-guard.json")" = "true" ]
[ "$(jq -r '.anchor_local_used' "$TMP/quota/carrier-guard.json")" = "5162875853" ]
! grep -Eq '18900000000' "$TMP/run/sms-calibration.json"

# 3. Remaining <= 2.0G (1.79G) -> carrier_blocked=true, dynamic_limit=local_used
out_low="$(MOCK_SMS_MODE=low_rem run_sms --parse-latest)"
[ "$(jq -r '.sms_id' <<<"$out_low")" = "67" ]
[ "$(jq -r '.carrier_blocked' <<<"$out_low")" = "true" ]
[ "$(jq -r '.dynamic_limit' "$TMP/quota/carrier-guard.json")" = "5162875853" ]

# 4. Hysteresis: remaining=2.49G (< buffer 2.0 + hysteresis 1.0 = 3.0G) stays blocked
out_hyst="$(MOCK_SMS_MODE=hyst_hold run_sms --parse-latest)"
[ "$(jq -r '.carrier_blocked' <<<"$out_hyst")" = "true" ]

# 5. Promo SMS ignored fail-soft; previous blocked guard preserved
MOCK_SMS_MODE=promo run_sms --parse-latest 2>/dev/null
[ "$(jq -r '.carrier_blocked' "$TMP/quota/carrier-guard.json")" = "true" ]

# 6. New month SMS (remaining=62.90G >= 3.0G) -> auto-unblocks
out_new="$(MOCK_SMS_MODE=new_month run_sms --parse-latest)"
[ "$(jq -r '.carrier_blocked' <<<"$out_new")" = "false" ]

# 7. Adaptive cadence: fresh reading suppresses immediate re-send
out_skip="$(MOCK_SMS_MODE=traffic run_sms 2>&1)"
printf '%s' "$out_skip" | grep -Fq 'adaptive cadence not due'

# 8. High usage (>=85%) with 2h-old snapshot triggers 1h cadence send
python3 - "$TMP/quota/sms-calibration-last.json" <<'PY'
import json, sys, time
p = sys.argv[1]
d = json.load(open(p))
d["ratio_pct"] = 88.0
d["remaining_gb"] = 11.0
d["updated"] = int(time.time()) - 7200
json.dump(d, open(p, "w"))
PY
out_high="$(MOCK_SMS_MODE=traffic run_sms 2>&1)"
printf '%s' "$out_high" | grep -Fq '"sms_id": 64'

# 9. ConfigureCpeIpv6.sh stages hourly adaptive cron + monthly probe
mkdir -p "$TMP/overlay/usr/libexec"
printf '#!/bin/sh\n' > "$TMP/overlay/usr/libexec/cpe5g-mwan3-gated-reconcile"
chmod +x "$TMP/overlay/usr/libexec/cpe5g-mwan3-gated-reconcile"
bash "$ROOT_DIR/Scripts/ConfigureCpeIpv6.sh" "$TMP/overlay" true >/dev/null
grep -Fq '15 * * * * /usr/libexec/cpe5g-ipv6/sms-quota-calibrate.sh' "$TMP/overlay/etc/uci-defaults/93-cpe-5g-ipv6"
grep -Fq '10 0 1 * * /usr/libexec/cpe5g-ipv6/sms-quota-calibrate.sh --send' "$TMP/overlay/etc/uci-defaults/93-cpe-5g-ipv6"

# 10. Optional ntfy transition alert hook fires on cutoff transition and ignores steady state
python3 - "$SCRIPT" "$TMP" <<'PY'
import http.server, json, os, subprocess, threading, sys
script, tmp = sys.argv[1], sys.argv[2]
received = []
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        ln = int(self.headers.get("Content-Length", "0"))
        received.append((self.headers.get("Title",""), self.headers.get("Authorization",""), self.rfile.read(ln).decode()))
        self.send_response(200); self.end_headers()
    def log_message(self, *a): pass
srv = http.server.HTTPServer(("127.0.0.1", 0), H)
t = threading.Thread(target=srv.serve_forever, daemon=True); t.start()
port = srv.server_address[1]
tok_file = os.path.join(tmp, "ntfy.tok")
open(tok_file, "w").write("tk_mock_test\n")
os.chmod(tok_file, 0o600)
cfg = os.path.join(tmp, "quota", "sms-calibrate.json")
json.dump({"ntfy_url": f"http://127.0.0.1:{port}/topic", "ntfy_token_file": tok_file}, open(cfg, "w"))
os.chmod(cfg, 0o600)
env = {**os.environ, "CPE_QUOTA_DIR": f"{tmp}/quota", "CPE_SMS_STATUS_FILE": f"{tmp}/run/sms-calibration.json",
       "CPE_SMS_LAST_FILE": f"{tmp}/quota/sms-calibration-last.json", "CPE_CARRIER_GUARD_FILE": f"{tmp}/quota/carrier-guard.json",
       "CPE_LEDGER_FILE": f"{tmp}/quota/ledger.json", "CPE_SMS_CONFIG_FILE": cfg, "CPE_SMS_LOCK_DIR": f"{tmp}/sms.lock",
       "CPE_USB_ADB_PY": f"{tmp}/fake_adb.py", "MOCK_SMS_MODE": "low_rem"}
subprocess.run(["sh", script, "--parse-latest"], env=env, check=True, stdout=subprocess.DEVNULL)
assert len(received) == 1 and "cutoff triggered" in received[0][0] and received[0][1] == "Bearer tk_mock_test", received
# Repeat same blocked state -> no duplicate alert
subprocess.run(["sh", script, "--parse-latest"], env=env, check=True, stdout=subprocess.DEVNULL)
assert len(received) == 1, received
srv.shutdown()
PY

echo "PASS: test_cpe_sms_quota_calibrate.sh"
