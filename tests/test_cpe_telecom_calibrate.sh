#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CAL_SCRIPT="$ROOT_DIR/Scripts/cpe5g-ipv6/telecom-quota-calibrate.sh"
DEP_SCRIPT="$ROOT_DIR/Scripts/office-re-cs-02/deploy-telecom-monitor.sh"

[ -x "$CAL_SCRIPT" ] && [ -x "$DEP_SCRIPT" ]
sh -n "$CAL_SCRIPT"
sh -n "$DEP_SCRIPT"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/out"

# 1. Missing config exits 0 silently without calling curl
cat > "$TMP/bin/curl" <<'EOF'
#!/bin/sh
echo "curl should not run" >&2
exit 99
EOF
chmod +x "$TMP/bin/curl"
PATH="$TMP/bin:$PATH" CPE_TELECOM_CONFIG="$TMP/missing.json" CPE_TELECOM_STATUS="$TMP/out/status.json" \
  sh "$CAL_SCRIPT"
[ ! -e "$TMP/out/status.json" ]

# 2. Public URL is rejected fail-soft (exit 0)
cat > "$TMP/cfg-pub.json" <<'EOF'
{"enabled":true,"endpoint":"https://evil.example.com/summary","limit_gib":40}
EOF
PATH="$TMP/bin:$PATH" CPE_TELECOM_CONFIG="$TMP/cfg-pub.json" CPE_TELECOM_STATUS="$TMP/out/status-pub.json" \
  sh "$CAL_SCRIPT" 2>/dev/null
grep -Fq '"endpoint-not-tailnet-or-rfc1918"' "$TMP/out/status-pub.json"

# 3. Valid Tailnet endpoint parses commonUse/commonTotal and sets alert_level accurately
cat > "$TMP/bin/curl" <<'EOF'
#!/bin/sh
out=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    *) shift ;;
  esac
done
cat "$MOCK_TELECOM_BODY" > "$out"
EOF
chmod +x "$TMP/bin/curl"
cat > "$TMP/cfg-ok.json" <<'EOF'
{"enabled":true,"endpoint":"http://cs02-11.hs.jmsu.top:10000/summary","limit_gib":40}
EOF

printf '{"commonUse":"33.5GB","commonTotal":"40GB"}\n' > "$TMP/body-warn.json"
MOCK_TELECOM_BODY="$TMP/body-warn.json" PATH="$TMP/bin:$PATH" \
  CPE_TELECOM_CONFIG="$TMP/cfg-ok.json" CPE_TELECOM_STATUS="$TMP/out/status-warn.json" \
  sh "$CAL_SCRIPT" 2>/dev/null
grep -Fq '"ok":true' "$TMP/out/status-warn.json"
grep -Fq '"alert_level":"warn_80"' "$TMP/out/status-warn.json"

printf '{"commonUse":"40.5GB","commonTotal":"40GB"}\n' > "$TMP/body-over.json"
MOCK_TELECOM_BODY="$TMP/body-over.json" PATH="$TMP/bin:$PATH" \
  CPE_TELECOM_CONFIG="$TMP/cfg-ok.json" CPE_TELECOM_STATUS="$TMP/out/status-over.json" \
  sh "$CAL_SCRIPT" 2>/dev/null
grep -Fq '"alert_level":"over_100"' "$TMP/out/status-over.json"

# 4. Malformed response is fail-soft and preserves previous valid status file
printf '{"code":403,"msg":"captcha required"}\n' > "$TMP/body-bad.json"
MOCK_TELECOM_BODY="$TMP/body-bad.json" PATH="$TMP/bin:$PATH" \
  CPE_TELECOM_CONFIG="$TMP/cfg-ok.json" CPE_TELECOM_STATUS="$TMP/out/status-over.json" \
  sh "$CAL_SCRIPT" 2>/dev/null
grep -Fq '"alert_level":"over_100"' "$TMP/out/status-over.json"

# 5. ConfigureCpeIpv6.sh stages telecom-quota-calibrate.sh executable
mkdir -p "$TMP/overlay/usr/libexec"
printf '#!/bin/sh\n' > "$TMP/overlay/usr/libexec/cpe5g-mwan3-gated-reconcile"
chmod +x "$TMP/overlay/usr/libexec/cpe5g-mwan3-gated-reconcile"
bash "$ROOT_DIR/Scripts/ConfigureCpeIpv6.sh" "$TMP/overlay" true >/dev/null
[ -x "$TMP/overlay/usr/libexec/cpe5g-ipv6/telecom-quota-calibrate.sh" ]

# 6. deploy-telecom-monitor.sh refuses non-Tailnet bind IP
grep -Fq 'refusing non-Tailnet bind IP' "$DEP_SCRIPT"
grep -Fq 'jdcloud,re-cs-02' "$DEP_SCRIPT"
grep -Fq '100.64.*' "$DEP_SCRIPT"

echo "PASS: test_cpe_telecom_calibrate.sh"
