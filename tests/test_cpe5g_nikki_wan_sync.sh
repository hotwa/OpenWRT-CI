#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
GEN="$ROOT_DIR/Scripts/ConfigureCpeNikkiWanSync.sh"
SYNC="$ROOT_DIR/Scripts/cpe5g-nikki-wan-sync/sync.sh"
CORE="$ROOT_DIR/.github/workflows/WRT-CORE.yml"

[ -x "$GEN" ] && [ -x "$SYNC" ]
sh -n "$GEN"
sh -n "$SYNC"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# --- Generator / build-gate checks ---
mkdir -p "$TMP/gen-off" "$TMP/gen-no-cpe" "$TMP/gen-ss01/usr/libexec" "$TMP/gen-cs02/usr/libexec" "$TMP/gen-s13/usr/libexec"
"$GEN" "$TMP/gen-off" false cpe-5g-s13
[ ! -e "$TMP/gen-off/usr/sbin/cpe5g-nikki-wan-sync" ]
[ ! -e "$TMP/gen-off/etc/mwan3.user" ]

if "$GEN" "$TMP/gen-no-cpe" true cpe-5g-s13 >/dev/null 2>&1; then
  echo "FAIL: generator must require CPE-5G B overlay" >&2
  exit 1
fi

for bad_dir_host in "$TMP/gen-ss01:ss01-12" "$TMP/gen-cs02:cs02-11"; do
  d="${bad_dir_host%%:*}"
  h="${bad_dir_host##*:}"
  printf '#!/bin/sh\n' > "$d/usr/libexec/cpe5g-mwan3-gated-reconcile"
  chmod +x "$d/usr/libexec/cpe5g-mwan3-gated-reconcile"
  if "$GEN" "$d" true "$h" >/dev/null 2>&1; then
    echo "FAIL: generator must reject non-CPE hostname $h" >&2
    exit 1
  fi
done

printf '#!/bin/sh\n' > "$TMP/gen-s13/usr/libexec/cpe5g-mwan3-gated-reconcile"
chmod +x "$TMP/gen-s13/usr/libexec/cpe5g-mwan3-gated-reconcile"
"$GEN" "$TMP/gen-s13" true cpe-5g-s13 >/dev/null

for f in \
  "$TMP/gen-s13/usr/sbin/cpe5g-nikki-wan-sync" \
  "$TMP/gen-s13/etc/mwan3.user" \
  "$TMP/gen-s13/etc/uci-defaults/99-cpe5g-nikki-wan-sync"; do
  [ -x "$f" ] || { echo "FAIL: missing executable $f" >&2; exit 1; }
  sh -n "$f"
done

grep -Fq "option enabled '1'" "$TMP/gen-s13/etc/config/cpe5g_nikki_wan_sync"
grep -Fq "option expected_hostname 'cpe-5g-s13'" "$TMP/gen-s13/etc/config/cpe5g_nikki_wan_sync"
grep -Fq "option expected_board 'jdcloud,re-ss-01'" "$TMP/gen-s13/etc/config/cpe5g_nikki_wan_sync"
grep -Fq '/etc/config/cpe5g_nikki_wan_sync' "$TMP/gen-s13/lib/upgrade/keep.d/cpe5g-nikki-wan-sync"
grep -Fq 'ConfigureCpeNikkiWanSync.sh' "$CORE"
# Ensure start_nikki_wan never commits enabled=1 to flash.
start_block="$(awk '/^start_nikki_wan\(\)/,/^}/' "$SYNC")"
if printf '%s\n' "$start_block" | grep -v '^[[:space:]]*#' | grep -Fq 'uci commit'; then
  echo "FAIL: start_nikki_wan must use RAM-only UCI delta without uci commit" >&2
  exit 1
fi

# --- Runtime mock harness ---
make_env() {
  local name="$1"
  local d="$TMP/case-$name"
  mkdir -p "$d/bin" "$d/state"
  printf 'jdcloud,re-ss-01\n' > "$d/board"
  printf 'offline\n' > "$d/wan_status"
  printf '0\n' > "$d/state/enabled"
  printf '1\n' > "$d/state/sync_enabled"
  printf 'cpe-5g-s13\n' > "$d/state/expected_host"
  printf 'jdcloud,re-ss-01\n' > "$d/state/expected_board"
  printf '0\n' > "$d/state/mihomo_running"
  printf '0\n' > "$d/state/nft_exists"
  printf '0\n' > "$d/state/nikki_start_rc"
  : > "$d/calls.log"

  cat > "$d/bin/uci" <<EOF
#!/bin/sh
STATE="$d/state"
LOG="$d/calls.log"
if [ "\${1:-}" = "-q" ]; then shift; fi
cmd="\${1:-}"; shift || true
case "\$cmd" in
  get)
    case "\$1" in
      cpe5g_nikki_wan_sync.main.enabled) cat "\$STATE/sync_enabled" ;;
      cpe5g_nikki_wan_sync.main.expected_hostname) cat "\$STATE/expected_host" ;;
      cpe5g_nikki_wan_sync.main.expected_board) cat "\$STATE/expected_board" ;;
      cpe5g_nikki_wan_sync.main.connect_debounce) echo 0 ;;
      nikki.config.enabled) cat "\$STATE/enabled" ;;
      *) exit 1 ;;
    esac
    ;;
  set)
    printf 'uci set %s\n' "\$1" >> "\$LOG"
    case "\$1" in
      nikki.config.enabled=*) printf '%s\n' "\${1#*=}" > "\$STATE/enabled" ;;
    esac
    ;;
  revert)
    printf 'uci revert %s\n' "\$1" >> "\$LOG"
    [ "\$1" = "nikki.config.enabled" ] && printf '0\n' > "\$STATE/enabled"
    ;;
  commit)
    printf 'uci commit %s\n' "\$1" >> "\$LOG"
    ;;
esac
EOF
  cat > "$d/bin/pgrep" <<EOF
#!/bin/sh
[ "\$(cat "$d/state/mihomo_running")" = "1" ]
EOF
  cat > "$d/bin/nft" <<EOF
#!/bin/sh
[ "\$(cat "$d/state/nft_exists")" = "1" ]
EOF
  cat > "$d/bin/logger" <<EOF
#!/bin/sh
printf 'logger %s\n' "\$*" >> "$d/calls.log"
EOF
  cat > "$d/bin/flock" <<'EOF'
#!/bin/sh
exit 0
EOF
  cat > "$d/bin/sleep" <<EOF
#!/bin/sh
printf 'sleep %s\n' "\$1" >> "$d/calls.log"
EOF
  cat > "$d/bin/nikki-init" <<EOF
#!/bin/sh
printf 'nikki %s\n' "\$1" >> "$d/calls.log"
if [ "\$1" = "start" ]; then
  rc="\$(cat "$d/state/nikki_start_rc")"
  [ "\$rc" = "0" ] && printf '1\n' > "$d/state/mihomo_running"
  exit "\$rc"
fi
if [ "\$1" = "stop" ]; then
  printf '0\n' > "$d/state/mihomo_running"
  printf '0\n' > "$d/state/nft_exists"
fi
exit 0
EOF
  chmod +x "$d/bin/"*
  printf '%s\n' "$d"
}

run_sync() {
  local d="$1"; shift
  env \
    PATH="$d/bin:/usr/bin:/bin" \
    CPE5G_WAN_STATUS_FILE="$d/wan_status" \
    CPE5G_NIKKI_SYNC_LOCK="$d/sync.lock" \
    CPE5G_NIKKI_BOARD_FILE="$d/board" \
    CPE5G_NIKKI_INIT="$d/bin/nikki-init" \
    CPE5G_NIKKI_SLEEP_BIN="$d/bin/sleep" \
    CPE5G_NIKKI_CONNECT_DEBOUNCE="${CPE5G_NIKKI_CONNECT_DEBOUNCE:-0}" \
    CPE5G_NIKKI_ACTUAL_HOSTNAME="${CPE5G_NIKKI_ACTUAL_HOSTNAME:-cpe-5g-s13}" \
    CPE5G_WAN_UBUS_UP="${CPE5G_WAN_UBUS_UP:-false}" \
    sh "$SYNC" "$@"
}

# 1. wan=online + connected -> RAM-only enabled=1 (no commit) + nikki start
d="$(make_env online-start)"
echo online > "$d/wan_status"
CPE5G_WAN_UBUS_UP=true run_sync "$d" connected
grep -Fq 'uci set nikki.config.enabled=1' "$d/calls.log"
grep -Fq 'nikki start' "$d/calls.log"
! grep -Fq 'uci commit' "$d/calls.log"

# 2. Idempotent when mihomo already running
d="$(make_env idempotent)"
echo online > "$d/wan_status"
echo 1 > "$d/state/mihomo_running"
CPE5G_WAN_UBUS_UP=true run_sync "$d" connected
! grep -Fq 'nikki start' "$d/calls.log"

# 3. Revert enabled if nikki start fails
d="$(make_env start-fail)"
echo online > "$d/wan_status"
echo 1 > "$d/state/nikki_start_rc"
if CPE5G_WAN_UBUS_UP=true run_sync "$d" connected; then
  echo "FAIL: expected non-zero when nikki start fails" >&2
  exit 1
fi
grep -Fq 'uci revert nikki.config.enabled' "$d/calls.log"
[ "$(cat "$d/state/enabled")" = "0" ]

# 4. wan=offline + connected -> refuse to start
d="$(make_env offline-connected)"
echo offline > "$d/wan_status"
CPE5G_WAN_UBUS_UP=false run_sync "$d" connected
! grep -Fq 'nikki start' "$d/calls.log"
grep -Fq 'uci revert nikki.config.enabled' "$d/calls.log"

# 5. disconnected stops running nikki with no sleep
d="$(make_env disconnected)"
echo 1 > "$d/state/mihomo_running"
echo 1 > "$d/state/enabled"
CPE5G_NIKKI_CONNECT_DEBOUNCE=5 run_sync "$d" disconnected
grep -Fq 'nikki stop' "$d/calls.log"
! grep -Fq 'sleep ' "$d/calls.log"
[ "$(cat "$d/state/enabled")" = "0" ]

# 6. disconnected with flash enabled stuck at 1 commits 0
d="$(make_env stuck-flash)"
cat > "$d/bin/uci" <<EOF
#!/bin/sh
STATE="$d/state"
LOG="$d/calls.log"
if [ "\${1:-}" = "-q" ]; then shift; fi
cmd="\${1:-}"; shift || true
case "\$cmd" in
  get)
    case "\$1" in
      cpe5g_nikki_wan_sync.main.enabled) echo 1 ;;
      cpe5g_nikki_wan_sync.main.expected_hostname) echo cpe-5g-s13 ;;
      cpe5g_nikki_wan_sync.main.expected_board) echo jdcloud,re-ss-01 ;;
      cpe5g_nikki_wan_sync.main.connect_debounce) echo 0 ;;
      nikki.config.enabled) cat "\$STATE/enabled" ;;
    esac ;;
  set) printf 'uci set %s\n' "\$1" >> "\$LOG"; printf '%s\n' "\${1#*=}" > "\$STATE/enabled" ;;
  revert) printf 'uci revert %s\n' "\$1" >> "\$LOG" ;;
  commit) printf 'uci commit %s\n' "\$1" >> "\$LOG" ;;
esac
EOF
chmod +x "$d/bin/uci"
echo 1 > "$d/state/enabled"
echo 1 > "$d/state/mihomo_running"
run_sync "$d" ifdown
grep -Fq 'uci set nikki.config.enabled=0' "$d/calls.log"
grep -Fq 'uci commit nikki' "$d/calls.log"
grep -Fq 'nikki stop' "$d/calls.log"

# 7. Non-S13 board refuses to run
d="$(make_env wrong-board)"
echo jdcloud,re-cs-02 > "$d/board"
echo online > "$d/wan_status"
CPE5G_WAN_UBUS_UP=true run_sync "$d" connected
! grep -Fq 'nikki start' "$d/calls.log"

# 8. Sibling RE-SS-01 ss01-12 refuses to run
d="$(make_env sibling-ss01)"
echo online > "$d/wan_status"
CPE5G_WAN_UBUS_UP=true CPE5G_NIKKI_ACTUAL_HOSTNAME=ss01-12 run_sync "$d" connected
! grep -Fq 'nikki start' "$d/calls.log"

# 9. UCI manually disabled refuses to run
d="$(make_env uci-disabled)"
echo 0 > "$d/state/sync_enabled"
echo online > "$d/wan_status"
CPE5G_WAN_UBUS_UP=true run_sync "$d" connected
! grep -Fq 'nikki start' "$d/calls.log"

# 10. mwan3.user ignores 5G and wan ifup events
grep -Fq '[ "${INTERFACE:-}" = "wan" ] || exit 0' "$TMP/gen-s13/etc/mwan3.user"
grep -Fq 'connected|disconnected|ifdown)' "$TMP/gen-s13/etc/mwan3.user"

# 11. uci-defaults disables S99nikki and clears enabled=1
d="$(make_env uci-defaults)"
echo 1 > "$d/state/enabled"
cat > "$d/bin/nikki" <<EOF
#!/bin/sh
printf 'init-nikki %s\n' "\$1" >> "$d/calls.log"
EOF
chmod +x "$d/bin/nikki"
sed "s#/etc/init.d/nikki#$d/bin/nikki#g" "$TMP/gen-s13/etc/uci-defaults/99-cpe5g-nikki-wan-sync" > "$d/defaults.sh"
PATH="$d/bin:/usr/bin:/bin" sh "$d/defaults.sh"
grep -Fq 'init-nikki disable' "$d/calls.log"
grep -Fq 'nikki-subscription-sync disable' "$TMP/gen-s13/etc/uci-defaults/99-cpe5g-nikki-wan-sync"
grep -Fq 'uci commit nikki' "$d/calls.log"
[ "$(cat "$d/state/enabled")" = "0" ]

echo "test_cpe5g_nikki_wan_sync: ALL PASSED (11 runtime + generator checks)"
