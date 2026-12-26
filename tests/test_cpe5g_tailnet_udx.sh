#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
GEN="$ROOT_DIR/Scripts/ConfigureCpeTailnetUdx.sh"
WORKER="$ROOT_DIR/Scripts/cpe5g-tailnet-udx/worker.sh"
CORE="$ROOT_DIR/.github/workflows/WRT-CORE.yml"
DEPLOY="$ROOT_DIR/Scripts/FirmwareFleetDeploy.sh"

[ -x "$GEN" ] && [ -x "$WORKER" ]
sh -n "$GEN"
sh -n "$WORKER"
bash -n "$DEPLOY"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# --- Generator / Build-gate checks ---
mkdir -p "$TMP/gen-off" "$TMP/gen-no-cpe" "$TMP/gen-ss01" "$TMP/gen-s13/usr/libexec"
"$GEN" "$TMP/gen-off" false cpe-5g-s13
[ ! -e "$TMP/gen-off/usr/libexec/cpe5g-tailnet-udx" ]

if "$GEN" "$TMP/gen-no-cpe" true cpe-5g-s13 >/dev/null 2>&1; then
  echo "FAIL: generator must require CPE-5G B overlay" >&2
  exit 1
fi

printf '#!/bin/sh\n' > "$TMP/gen-ss01/cpe5g-mwan3-gated-reconcile"
chmod +x "$TMP/gen-ss01/cpe5g-mwan3-gated-reconcile"
mkdir -p "$TMP/gen-ss01/usr/libexec"
mv "$TMP/gen-ss01/cpe5g-mwan3-gated-reconcile" "$TMP/gen-ss01/usr/libexec/"
if "$GEN" "$TMP/gen-ss01" true ss01-12 >/dev/null 2>&1; then
  echo "FAIL: generator must reject sibling RE-SS-01 hostname ss01-12" >&2
  exit 1
fi

printf '#!/bin/sh\n' > "$TMP/gen-s13/usr/libexec/cpe5g-mwan3-gated-reconcile"
chmod +x "$TMP/gen-s13/usr/libexec/cpe5g-mwan3-gated-reconcile"
"$GEN" "$TMP/gen-s13" true cpe-5g-s13 >/dev/null
for f in \
  "$TMP/gen-s13/usr/libexec/cpe5g-tailnet-udx" \
  "$TMP/gen-s13/etc/init.d/cpe5g-tailnet-udx" \
  "$TMP/gen-s13/etc/uci-defaults/99-cpe5g-tailnet-udx" \
  "$TMP/gen-s13/etc/hotplug.d/iface/99-cpe5g-tailnet-udx"; do
  [ -x "$f" ] || { echo "FAIL: missing executable $f" >&2; exit 1; }
  sh -n "$f"
done
grep -Fq 'START=99' "$TMP/gen-s13/etc/init.d/cpe5g-tailnet-udx"
grep -Fq "option enabled '1'" "$TMP/gen-s13/etc/config/cpe5g_tailnet_udx"
grep -Fq "option expected_hostname 'cpe-5g-s13'" "$TMP/gen-s13/etc/config/cpe5g_tailnet_udx"
grep -Fq '/etc/config/cpe5g_tailnet_udx' "$TMP/gen-s13/lib/upgrade/keep.d/cpe5g-tailnet-udx"
! grep -Eq 'tailscale[[:space:]]+serve[[:space:]]+reset|--funnel' "$WORKER"
grep -Fq 'ConfigureCpeTailnetUdx.sh' "$CORE"
grep -Fq 'verify_cpe_tailnet_udx_from_runner' "$DEPLOY"

# --- Shared mock harness ---
make_env() {
  local name="$1"
  local d="$TMP/case-$name"
  mkdir -p "$d/bin" "$d/data/tailscale" "$d/run"
  printf 'jdcloud,re-ss-01\n' > "$d/board"
  printf '/dev/mmcblk0p27 %s/data ext4 rw,noatime 0 0\n' "$d" > "$d/mounts"
  printf 'mock-identity-state\n' > "$d/data/tailscale/tailscaled.state"
  chmod 600 "$d/data/tailscale/tailscaled.state"
  : > "$d/ready"
  printf '1\n' > "$d/ts_running"
  printf '{"BackendState":"Running","Self":{"DNSName":"cpe-5g-s13.hs.jmsu.top.","TailscaleIPs":["100.64.0.53","fd7a:115c:a1e0::53"]}}\n' > "$d/ts_status.json"
  printf '{}\n' > "$d/serve.json"
  printf '200\n' > "$d/curl_code"
  printf '1\n' > "$d/usb_ok"
  printf 'Netid State Recv-Q Send-Q Local Address:Port Peer Address:Port\n' > "$d/ss_out"
  : > "$d/calls.log"
  cat > "$d/uci.env" <<EOF
enabled=1
expected_hostname=cpe-5g-s13
expected_board=jdcloud,re-ss-01
listen_port=6677
target=192.168.66.1:6677
target_dev=usb0
original_tailnet_ip=100.64.0.53
retry_interval=0
max_retries=3
probe_timeout=2
state_file=$d/data/tailscale/tailscaled.state
ready_file=$d/ready
data_root=$d/data
hostname_override=
EOF

  cat > "$d/bin/uci" <<'EOF'
#!/bin/sh
[ "${1:-}" = "-q" ] && shift
[ "${1:-}" = "get" ] || exit 0
key="${2##*.}"
if [ "${2#headscale_auto_enroll.}" != "$2" ]; then
  awk -F= '$1 == "hostname_override" { print substr($0, index($0, "=") + 1) }' "$MOCK_DIR/uci.env"
  exit 0
fi
awk -F= -v k="$key" '$1 == k { print substr($0, index($0, "=") + 1) }' "$MOCK_DIR/uci.env"
EOF
  cat > "$d/bin/ts-init" <<'EOF'
#!/bin/sh
[ "${1:-}" = "running" ] && [ "$(cat "$MOCK_DIR/ts_running")" = "1" ]
EOF
  cat > "$d/bin/tailscale" <<'EOF'
#!/bin/sh
printf 'tailscale %s\n' "$*" >> "$MOCK_DIR/calls.log"
case "$1 $2" in
  'status --json') cat "$MOCK_DIR/ts_status.json" ;;
  'serve status') cat "$MOCK_DIR/serve.json" ;;
  'debug prefs') printf '{"Hostname":"cpe-5g-s13"}\n' ;;
  'serve --bg')
    if [ "${MOCK_SERVE_FAIL:-0}" = "1" ]; then exit 1; fi
    jq '.TCP = ((.TCP // {}) + {"6677": {"TCPForward": "192.168.66.1:6677"}})' "$MOCK_DIR/serve.json" > "$MOCK_DIR/serve.json.new"
    mv "$MOCK_DIR/serve.json.new" "$MOCK_DIR/serve.json"
    ;;
  *) exit 1 ;;
esac
EOF
  cat > "$d/bin/curl" <<'EOF'
#!/bin/sh
printf 'curl\n' >> "$MOCK_DIR/calls.log"
cat "$MOCK_DIR/curl_code"
EOF
  cat > "$d/bin/ip" <<'EOF'
#!/bin/sh
[ "$(cat "$MOCK_DIR/usb_ok")" = "1" ]
EOF
  cat > "$d/bin/ss" <<'EOF'
#!/bin/sh
cat "$MOCK_DIR/ss_out"
EOF
  cat > "$d/bin/sleep" <<'EOF'
#!/bin/sh
printf 'sleep %s\n' "$*" >> "$MOCK_DIR/calls.log"
EOF
  cat > "$d/bin/logger" <<'EOF'
#!/bin/sh
printf 'logger %s\n' "$*" >> "$MOCK_DIR/calls.log"
EOF
  chmod +x "$d/bin/"*
  echo "$d"
}

run_worker() {
  local d="$1" cmd="${2:-reconcile}"
  MOCK_DIR="$d" \
  PATH="$d/bin:$PATH" \
  CPE5G_TAILNET_UDX_STATUS_FILE="$d/run/status.json" \
  CPE5G_TAILNET_UDX_LOCK_DIR="$d/run/lock" \
  CPE5G_TAILNET_UDX_BOARD_FILE="$d/board" \
  CPE5G_TAILNET_UDX_MOUNTS_FILE="$d/mounts" \
  CPE5G_TAILNET_UDX_TAILSCALE_INIT="$d/bin/ts-init" \
  CPE5G_TAILNET_UDX_TAILSCALE_BIN="$d/bin/tailscale" \
  CPE5G_TAILNET_UDX_CURL_BIN="$d/bin/curl" \
  CPE5G_TAILNET_UDX_IP_BIN="$d/bin/ip" \
  CPE5G_TAILNET_UDX_SS_BIN="$d/bin/ss" \
  CPE5G_TAILNET_UDX_SLEEP_BIN="$d/bin/sleep" \
  sh "$WORKER" "$cmd"
}

assert_status() {
  local d="$1" exp_state="$2" exp_detail="$3"
  local got_state got_detail
  got_state="$(jq -r '.state' "$d/run/status.json")"
  got_detail="$(jq -r '.detail' "$d/run/status.json")"
  [ "$got_state" = "$exp_state" ] && [ "$got_detail" = "$exp_detail" ] || {
    echo "FAIL [$d]: expected state=$exp_state detail=$exp_detail, got state=$got_state detail=$got_detail" >&2
    exit 1
  }
}

# 1. Fresh install with empty Serve config -> adds TCP 6677
d="$(make_env 01_fresh)"
run_worker "$d" 2>/dev/null
assert_status "$d" ok reconciled
[ "$(jq -r '.TCP["6677"].TCPForward' "$d/serve.json")" = "192.168.66.1:6677" ]
grep -Fq 'tailscale serve --bg --tcp=6677 tcp://192.168.66.1:6677' "$d/calls.log"
! grep -Fq 'reset' "$d/calls.log"

# 2. Keep-config upgrade with rule already present -> no-op
d="$(make_env 02_existing)"
printf '{"TCP":{"6677":{"TCPForward":"192.168.66.1:6677"}}}\n' > "$d/serve.json"
run_worker "$d" 2>/dev/null
assert_status "$d" ok unchanged
! grep -Fq 'serve --bg' "$d/calls.log"

# 3. Repeated runs are idempotent (writes only once)
d="$(make_env 03_idempotent)"
run_worker "$d" 2>/dev/null
run_worker "$d" 2>/dev/null
run_worker "$d" 2>/dev/null
[ "$(grep -c 'serve --bg' "$d/calls.log")" -eq 1 ]
assert_status "$d" ok unchanged

# 4. Existing other port Serve config is preserved intact
d="$(make_env 04_other_ports)"
printf '{"TCP":{"8443":{"TCPForward":"127.0.0.1:8443"}},"Web":{"cpe-5g-s13.hs.jmsu.top:443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:8080"}}}}}\n' > "$d/serve.json"
run_worker "$d" 2>/dev/null
assert_status "$d" ok reconciled
[ "$(jq -r '.TCP["8443"].TCPForward' "$d/serve.json")" = "127.0.0.1:8443" ]
[ "$(jq -r '.TCP["6677"].TCPForward' "$d/serve.json")" = "192.168.66.1:6677" ]
[ "$(jq -r '.Web["cpe-5g-s13.hs.jmsu.top:443"].Handlers["/"].Proxy' "$d/serve.json")" = "http://127.0.0.1:8080" ]

# 5. Existing 6677 with different target -> conflict, never overwrite
d="$(make_env 05_conflict_target)"
printf '{"TCP":{"6677":{"TCPForward":"192.168.13.99:9999"}}}\n' > "$d/serve.json"
if run_worker "$d" 2>/dev/null; then echo "FAIL: 05 should fail on conflict" >&2; exit 1; fi
assert_status "$d" conflict tcp-forward-mismatch
[ "$(jq -r '.TCP["6677"].TCPForward' "$d/serve.json")" = "192.168.13.99:9999" ]

# 6. Port 6677 occupied by another local process -> conflict
d="$(make_env 06_port_occupied)"
printf 'Netid State Recv-Q Send-Q Local Address:Port Peer Address:Port\ntcp LISTEN 0 128 0.0.0.0:6677 0.0.0.0:*\n' > "$d/ss_out"
if run_worker "$d" 2>/dev/null; then echo "FAIL: 06 should fail on occupied port" >&2; exit 1; fi
assert_status "$d" conflict port-occupied
! grep -Fq 'serve --bg' "$d/calls.log"

# 7. Tailscale not running -> deferred (rc 2)
d="$(make_env 07_ts_stopped)"
printf '0\n' > "$d/ts_running"
rc=0; run_worker "$d" 2>/dev/null || rc=$?
[ "$rc" -eq 2 ]
assert_status "$d" deferred tailscaled-not-running

# 8. Tailscale not logged in (NeedsLogin) -> deferred (rc 2)
d="$(make_env 08_ts_needs_login)"
printf '{"BackendState":"NeedsLogin","Self":{}}\n' > "$d/ts_status.json"
rc=0; run_worker "$d" 2>/dev/null || rc=$?
[ "$rc" -eq 2 ]
assert_status "$d" deferred tailscale-not-logged-in

# 9. /data not mounted persistently -> deferred (rc 2)
d="$(make_env 09_data_unmounted)"
printf 'tmpfs %s/data tmpfs rw 0 0\n' "$d" > "$d/mounts"
rc=0; run_worker "$d" 2>/dev/null || rc=$?
[ "$rc" -eq 2 ]
assert_status "$d" deferred data-not-mounted

# 10. Empty / bad-mode state file -> deferred (rc 2), never prints state
d="$(make_env 10_state_empty)"
: > "$d/data/tailscale/tailscaled.state"
rc=0; run_worker "$d" 2>/dev/null || rc=$?
[ "$rc" -eq 2 ]
assert_status "$d" deferred state-file-empty
d2="$(make_env 10b_state_mode)"
chmod 644 "$d2/data/tailscale/tailscaled.state"
rc=0; run_worker "$d2" 2>/dev/null || rc=$?
[ "$rc" -eq 2 ]
assert_status "$d2" deferred state-file-bad-mode:644

# 11. Delayed USB modem startup -> deferred then recovers in daemon mode
d="$(make_env 11_usb_delayed)"
printf '0\n' > "$d/usb_ok"
cat > "$d/bin/sleep" <<'EOF'
#!/bin/sh
printf 'sleep %s\n' "$*" >> "$MOCK_DIR/calls.log"
printf '1\n' > "$MOCK_DIR/usb_ok"
EOF
chmod +x "$d/bin/sleep"
run_worker "$d" daemon 2>/dev/null
assert_status "$d" ok reconciled
grep -Fq 'sleep 0' "$d/calls.log"

# 12. Tailscale reconnect (transient Stopped -> Running) in daemon mode
d="$(make_env 12_ts_reconnect)"
printf '{"BackendState":"Starting","Self":{}}\n' > "$d/ts_status.json"
cat > "$d/bin/sleep" <<'EOF'
#!/bin/sh
printf 'sleep %s\n' "$*" >> "$MOCK_DIR/calls.log"
printf '{"BackendState":"Running","Self":{"DNSName":"cpe-5g-s13.hs.jmsu.top.","TailscaleIPs":["100.64.0.53"]}}\n' > "$MOCK_DIR/ts_status.json"
EOF
chmod +x "$d/bin/sleep"
run_worker "$d" daemon 2>/dev/null
assert_status "$d" ok reconciled

# 13. Tailnet IP changed -> reconciles without re-enroll and records warning
d="$(make_env 13_ip_changed)"
printf '{"BackendState":"Running","Self":{"DNSName":"cpe-5g-s13.hs.jmsu.top.","TailscaleIPs":["100.64.0.219"]}}\n' > "$d/ts_status.json"
run_worker "$d" 2>/dev/null
assert_status "$d" ok reconciled-ip-changed
[ "$(jq -r '.tailnet_ip' "$d/run/status.json")" = "100.64.0.219" ]
grep -Fq 'Tailnet IP changed' "$d/calls.log"

# 14. Sibling RE-SS-01 (ss01-12) does NOT enable
d="$(make_env 14_ss01_12)"
printf '{"BackendState":"Running","Self":{"DNSName":"ss01-12.hs.jmsu.top.","TailscaleIPs":["100.64.0.18"]}}\n' > "$d/ts_status.json"
run_worker "$d" 2>/dev/null
assert_status "$d" skipped non-target-node
! grep -Fq 'serve --bg' "$d/calls.log"

# 15. Non-CPE board (e.g. RE-CS-02) does NOT enable
d="$(make_env 15_non_cpe)"
printf 'jdcloud,re-cs-02\n' > "$d/board"
run_worker "$d" 2>/dev/null
assert_status "$d" skipped non-target-board
! grep -Fq 'serve --bg' "$d/calls.log"

# 16. Manually disabled via UCI -> stays disabled
d="$(make_env 16_uci_disabled)"
sed -i 's/^enabled=1$/enabled=0/' "$d/uci.env"
run_worker "$d" 2>/dev/null
assert_status "$d" disabled uci-disabled
! grep -Fq 'serve --bg' "$d/calls.log"

# 17. Funnel enabled on 6677 -> conflict / refused, never creates public exposure
d="$(make_env 17_funnel)"
printf '{"TCP":{"6677":{"TCPForward":"192.168.66.1:6677"}},"AllowFunnel":{"cpe-5g-s13.hs.jmsu.top:6677":true}}\n' > "$d/serve.json"
if run_worker "$d" 2>/dev/null; then echo "FAIL: 17 should refuse Funnel on 6677" >&2; exit 1; fi
assert_status "$d" conflict funnel-enabled-on-port
! grep -Fq 'serve --bg' "$d/calls.log"

# 18. Invalid Serve JSON -> refuses to write
d="$(make_env 18_invalid_json)"
printf '{invalid-json\n' > "$d/serve.json"
if run_worker "$d" 2>/dev/null; then echo "FAIL: 18 should fail on invalid JSON" >&2; exit 1; fi
assert_status "$d" error invalid-serve-json
! grep -Fq 'serve --bg' "$d/calls.log"

# Build gate regression: WRT-CORE.yml must ignore comment lines while still rejecting real reset/--funnel code.
grep -Fq "grep -v '^[[:space:]]*#'" "$ROOT_DIR/.github/workflows/WRT-CORE.yml" || {
  echo "FAIL: WRT-CORE.yml cpe5g-tailnet-udx forbidden-cmd grep must ignore comment lines" >&2
  exit 1
}
if grep -v '^[[:space:]]*#' "$ROOT_DIR/Scripts/cpe5g-tailnet-udx/worker.sh" | grep -Eq 'tailscale[[:space:]]+serve[[:space:]]+reset|--funnel'; then
  echo "FAIL: executable code in worker.sh contains forbidden serve reset or --funnel" >&2
  exit 1
fi

echo "PASS: test_cpe5g_tailnet_udx.sh (all 18 scenarios + build gates)"
