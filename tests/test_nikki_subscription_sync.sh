#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INJECTOR="$ROOT_DIR/Scripts/NikkiSubscriptionConfig.sh"
SYNC="$ROOT_DIR/files/usr/sbin/nikki-subscription-sync"
INIT="$ROOT_DIR/files/etc/init.d/nikki-subscription-sync"
BOOTSTRAP="$ROOT_DIR/files/etc/init.d/nikki-subscription-bootstrap"
HOTPLUG="$ROOT_DIR/files/etc/hotplug.d/iface/99-nikki-subscription"
CRON="$ROOT_DIR/files/etc/uci-defaults/99-nikki-subscription-cron"
BOOTSTRAP_ENABLE="$ROOT_DIR/files/etc/uci-defaults/99-enable-nikki-subscription-bootstrap"
WORKFLOW="$ROOT_DIR/.github/workflows/WRT-CORE.yml"

for path in "$INJECTOR" "$SYNC" "$INIT" "$BOOTSTRAP" "$HOTPLUG" "$CRON" "$BOOTSTRAP_ENABLE"; do
  [ -f "$path" ] || { echo "missing $path"; exit 1; }
done

bash -n "$INJECTOR"
sh -n "$SYNC"
sh -n "$INIT"
sh -n "$BOOTSTRAP"
sh -n "$HOTPLUG"
sh -n "$CRON"
sh -n "$BOOTSTRAP_ENABLE"

grep -Fq 'NIKKI_SUBSCRIPTION_URL' "$INJECTOR"
grep -Fq 'NIKKI_SUBSCRIPTION_URL' "$WORKFLOW"
grep -Fq 'NIKKI_SUBSCRIPTION_URL: ${{ secrets.NIKKI_SUBSCRIPTION_URL }}' "$ROOT_DIR/.github/workflows/WLG-RE-CS-07-BUILD.yml"
if grep -Fq 'procd_set_param respawn' "$INIT"; then
  echo 'one-shot subscription sync must not be configured for procd respawn' >&2
  exit 1
fi
grep -Fq 'flock -n 9' "$SYNC"
grep -Fq 'ip route show table main default' "$SYNC"
grep -Fq 'nikki.config.profile' "$SYNC"
grep -Fq 'subscription content unchanged; Nikki core verified' "$SYNC"
grep -Fq 'service nikki update_subscription' "$SYNC"
grep -Fq 'nikki.config.enabled=' "$SYNC"
grep -Fq 'NIKKI_SUBSCRIPTION_NIKKI_INIT' "$SYNC"
grep -Fq 'NIKKI_SUBSCRIPTION_STATUS_FILE' "$SYNC"
grep -Fq 'last_attempt_epoch' "$SYNC"
grep -Fq 'last_success_epoch' "$SYNC"
grep -Fq '10 4 * * *' "$CRON"
grep -Fq 'ACTION:-' "$HOTPLUG"
grep -Fq 'INTERFACE:-' "$HOTPLUG"
for path in '99-nikki-subscription-cron' '99-enable-nikki-subscription-bootstrap' 'nikki-subscription-bootstrap' 'nikki-subscription-sync' '99-nikki-subscription'; do
  grep -Fq "$path" "$WORKFLOW" || { echo "workflow does not install $path"; exit 1; }
done

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT
NIKKI_SUBSCRIPTION_URL='https://example.invalid/sub?token=test' \
  "$INJECTOR" "$WORK_DIR/files" >"$WORK_DIR/injector.log"
DEFAULTS="$WORK_DIR/files/etc/uci-defaults/98-nikki-subscription"
[ -x "$DEFAULTS" ] || { echo "subscription defaults is not executable"; exit 1; }
grep -Fq 'nikki.subscription.url' "$DEFAULTS"
grep -Fq 'nikki.subscription.prefer=local' "$DEFAULTS"
grep -Fq 'nikki.config.profile=subscription:subscription' "$DEFAULTS"
grep -Fq 'nikki.config.enabled=0' "$DEFAULTS"
grep -Fq 'NIKKI_SUBSCRIPTION_SYNC_INIT' "$DEFAULTS"
grep -Fq '/rom/etc/uci-defaults/98-nikki-subscription' "$BOOTSTRAP"
grep -Fq '/etc/init.d/nikki-subscription-bootstrap enable' "$BOOTSTRAP_ENABLE"
if grep -Eq 'https?://|subscription\.url' "$BOOTSTRAP" "$BOOTSTRAP_ENABLE"; then
  echo 'subscription bootstrap must not contain a URL or subscription value' >&2
  exit 1
fi
grep -Fq 'nikki-subscription-url' "$ROOT_DIR/Scripts/PrivateFirmwareGuard.sh"
if grep -Fq 'https://example.invalid/sub?token=test' "$DEFAULTS" "$WORK_DIR/injector.log"; then
  echo 'subscription URL was written or logged in plaintext'
  exit 1
fi

BOOTSTRAP_DEFAULTS="$WORK_DIR/bootstrap-defaults"
BOOTSTRAP_LOG="$WORK_DIR/bootstrap.log"
cat >"$BOOTSTRAP_DEFAULTS" <<EOF
#!/bin/sh
printf '%s\\n' applied >"$BOOTSTRAP_LOG"
EOF
chmod 0700 "$BOOTSTRAP_DEFAULTS"
NIKKI_SUBSCRIPTION_BOOTSTRAP_DEFAULTS="$BOOTSTRAP_DEFAULTS" \
  sh -c '. "$1"; start' sh "$BOOTSTRAP"
grep -Fxq applied "$BOOTSTRAP_LOG"
rm -f "$BOOTSTRAP_LOG"
NIKKI_SUBSCRIPTION_BOOTSTRAP_DEFAULTS="$WORK_DIR/missing-bootstrap-defaults" \
  sh -c '. "$1"; start' sh "$BOOTSTRAP"
[ ! -e "$BOOTSTRAP_LOG" ] || { echo 'missing bootstrap default unexpectedly ran'; exit 1; }
printf '%s\n' 'exit 1' >"$BOOTSTRAP_DEFAULTS"
if NIKKI_SUBSCRIPTION_BOOTSTRAP_DEFAULTS="$BOOTSTRAP_DEFAULTS" \
  sh -c '. "$1"; start' sh "$BOOTSTRAP"; then
  echo 'failed bootstrap default unexpectedly succeeded' >&2
  exit 1
fi

BIN_DIR="$WORK_DIR/bin"
mkdir -p "$BIN_DIR"
cat >"$BIN_DIR/uci" <<'EOF'
#!/bin/sh
case "${1:-}" in
  -q)
    if [ "${2:-}" = get ]; then
      case "${3:-}" in
        nikki.subscription.url) printf '%s\n' "${UCI_SUBSCRIPTION_URL:-}" ;;
        nikki.config.profile) printf '%s\n' "${UCI_NIKKI_PROFILE:-subscription:subscription}" ;;
        nikki.subscription.success) printf '%s\n' "${UCI_SUBSCRIPTION_SUCCESS:-1}" ;;
        nikki.config.enabled) printf '%s\n' "${UCI_NIKKI_ENABLED:-0}" ;;
      esac
    fi
    ;;
  set)
    value="${2:-}"
    case "$value" in nikki.subscription.url=*) value='nikki.subscription.url=<redacted>' ;; esac
    [ -z "${UCI_SET_LOG:-}" ] || printf '%s\n' "$value" >>"$UCI_SET_LOG"
    ;;
  commit)
    [ -z "${UCI_COMMIT_LOG:-}" ] || printf '%s\n' "${2:-}" >>"$UCI_COMMIT_LOG"
    ;;
esac
exit 0
EOF
cat >"$BIN_DIR/ubus" <<'EOF'
#!/bin/sh
if [ "${WAN_UP:-1}" = 1 ]; then
  printf '%s\n' '{"up": true}'
else
  printf '%s\n' '{"up": false}'
fi
EOF
cat >"$BIN_DIR/ip" <<'EOF'
#!/bin/sh
if [ "${1:-}" = route ] && [ "${2:-}" = show ] && [ "${3:-}" = table ] && [ "${4:-}" = main ] && [ "${5:-}" = default ] && [ "${WAN_ROUTE:-1}" = 1 ]; then
  printf '%s\n' 'default via 192.0.2.1 dev wan'
fi
EOF
cat >"$BIN_DIR/service" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >>"${NIKKI_SERVICE_LOG:?}"
if [ "${NIKKI_SERVICE_RC:-0}" = 0 ] && [ -n "${NIKKI_SUBSCRIPTION_FILE:-}" ] && [ -n "${NIKKI_SERVICE_CONTENT:-}" ]; then
  printf '%s\n' "$NIKKI_SERVICE_CONTENT" >"$NIKKI_SUBSCRIPTION_FILE"
fi
exit "${NIKKI_SERVICE_RC:-0}"
EOF
cat >"$BIN_DIR/nikki-init" <<'EOF'
#!/bin/sh
printf '%s\n' "${1:-}" >>"${NIKKI_INIT_LOG:?}"
[ "${MOCK_INIT_START_CORE:-0}" != 1 ] || : >"${MOCK_CORE_MARKER:?}"
EOF
cat >"$BIN_DIR/pgrep" <<'EOF'
#!/bin/sh
[ -e "${MOCK_CORE_MARKER:?}" ]
EOF
cat >"$BIN_DIR/sleep" <<'EOF'
#!/bin/sh
exit 0
EOF
chmod 0755 "$BIN_DIR"/*

# Model `sysupgrade -c`: the ROM default first ran, retained configuration
# later restored a legacy file: profile, then the enabled S98 bootstrap must
# run the exact same private default again.  The fake UCI only records keys,
# never the decoded subscription URL.
BOOTSTRAP_SYNC_INIT="$BIN_DIR/bootstrap-sync-init"
cat >"$BOOTSTRAP_SYNC_INIT" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >>"${NIKKI_BOOTSTRAP_SYNC_LOG:?}"
EOF
chmod 0755 "$BOOTSTRAP_SYNC_INIT"
UCI_SET_LOG="$WORK_DIR/bootstrap-uci-set.log"
UCI_COMMIT_LOG="$WORK_DIR/bootstrap-uci-commit.log"
NIKKI_BOOTSTRAP_SYNC_LOG="$WORK_DIR/bootstrap-sync-init.log"
BOOTSTRAP_NIKKI_CONFIG="$WORK_DIR/bootstrap-nikki-config"
touch "$BOOTSTRAP_NIKKI_CONFIG"
PATH="$BIN_DIR:$PATH" \
  NIKKI_SUBSCRIPTION_NIKKI_CONFIG="$BOOTSTRAP_NIKKI_CONFIG" \
  NIKKI_SUBSCRIPTION_SYNC_INIT="$BOOTSTRAP_SYNC_INIT" \
  UCI_SET_LOG="$UCI_SET_LOG" \
  UCI_COMMIT_LOG="$UCI_COMMIT_LOG" \
  NIKKI_BOOTSTRAP_SYNC_LOG="$NIKKI_BOOTSTRAP_SYNC_LOG" \
  sh "$DEFAULTS"
grep -Fxq 'nikki.subscription.url=<redacted>' "$UCI_SET_LOG"
grep -Fxq 'nikki.subscription.prefer=local' "$UCI_SET_LOG"
grep -Fxq 'nikki.config.profile=subscription:subscription' "$UCI_SET_LOG"
if grep -q '^nikki.config.enabled=' "$UCI_SET_LOG"; then
  echo 'bootstrap changed retained Nikki enable intent' >&2
  exit 1
fi
# The private ROM bootstrap must also preserve an enabled retained profile.
: >"$UCI_SET_LOG"
PATH="$BIN_DIR:$PATH" UCI_NIKKI_ENABLED=1 \
  NIKKI_SUBSCRIPTION_NIKKI_CONFIG="$BOOTSTRAP_NIKKI_CONFIG" \
  NIKKI_SUBSCRIPTION_SYNC_INIT="$BOOTSTRAP_SYNC_INIT" \
  UCI_SET_LOG="$UCI_SET_LOG" \
  NIKKI_BOOTSTRAP_SYNC_LOG="$NIKKI_BOOTSTRAP_SYNC_LOG" \
  sh "$DEFAULTS"
if grep -q '^nikki.config.enabled=' "$UCI_SET_LOG"; then
  echo 'bootstrap disabled retained enabled Nikki' >&2
  exit 1
fi
grep -Fxq nikki "$UCI_COMMIT_LOG"
grep -Fxq enable "$NIKKI_BOOTSTRAP_SYNC_LOG"
grep -Fxq start "$NIKKI_BOOTSTRAP_SYNC_LOG"
if grep -Fq 'https://example.invalid/sub?token=test' "$UCI_SET_LOG" "$UCI_COMMIT_LOG" "$NIKKI_BOOTSTRAP_SYNC_LOG"; then
  echo 'bootstrap lifecycle fixture logged the subscription URL' >&2
  exit 1
fi
: >"$UCI_SET_LOG"
: >"$UCI_COMMIT_LOG"
: >"$NIKKI_BOOTSTRAP_SYNC_LOG"
PATH="$BIN_DIR:$PATH" \
  NIKKI_SUBSCRIPTION_BOOTSTRAP_DEFAULTS="$DEFAULTS" \
  NIKKI_SUBSCRIPTION_NIKKI_CONFIG="$BOOTSTRAP_NIKKI_CONFIG" \
  NIKKI_SUBSCRIPTION_SYNC_INIT="$BOOTSTRAP_SYNC_INIT" \
  UCI_SET_LOG="$UCI_SET_LOG" \
  UCI_COMMIT_LOG="$UCI_COMMIT_LOG" \
  NIKKI_BOOTSTRAP_SYNC_LOG="$NIKKI_BOOTSTRAP_SYNC_LOG" \
  sh -c '. "$1"; start' sh "$BOOTSTRAP"
grep -Fxq 'nikki.config.profile=subscription:subscription' "$UCI_SET_LOG"
grep -Fxq enable "$NIKKI_BOOTSTRAP_SYNC_LOG"
grep -Fxq start "$NIKKI_BOOTSTRAP_SYNC_LOG"

SYNC_CONFIG="$WORK_DIR/nikki"
SYNC_STATUS="$WORK_DIR/subscription.status"
SYNC_LOCK_FILE="$WORK_DIR/subscription.lock"
SYNC_INIT_LOG="$WORK_DIR/nikki-init.log"
SYNC_SERVICE_LOG="$WORK_DIR/nikki-service.log"
SYNC_SUBSCRIPTION_FILE="$WORK_DIR/subscription.yaml"

# A firmware without an injected subscription is healthy and records no URL.
rm -f "$SYNC_CONFIG" "$SYNC_STATUS"
PATH="$BIN_DIR:$PATH" \
  NIKKI_SUBSCRIPTION_NIKKI_CONFIG="$SYNC_CONFIG" \
  NIKKI_SUBSCRIPTION_STATUS_FILE="$SYNC_STATUS" \
  NIKKI_SUBSCRIPTION_LOCK_FILE="$SYNC_LOCK_FILE" \
  "$SYNC"
grep -Fxq 'configured=0' "$SYNC_STATUS"
grep -Fxq 'last_result=unconfigured' "$SYNC_STATUS"

touch "$SYNC_CONFIG"
PATH="$BIN_DIR:$PATH" \
  UCI_SUBSCRIPTION_URL='https://secret.example/subscription?token=do-not-leak' \
  UCI_SUBSCRIPTION_SUCCESS=1 \
  NIKKI_SUBSCRIPTION_NIKKI_CONFIG="$SYNC_CONFIG" \
  NIKKI_SUBSCRIPTION_NIKKI_INIT="$BIN_DIR/nikki-init" \
  NIKKI_SUBSCRIPTION_STATUS_FILE="$SYNC_STATUS" \
  NIKKI_SUBSCRIPTION_LOCK_FILE="$SYNC_LOCK_FILE" \
  NIKKI_SUBSCRIPTION_FILE="$SYNC_SUBSCRIPTION_FILE" \
  NIKKI_SERVICE_CONTENT='updated' \
  NIKKI_INIT_LOG="$SYNC_INIT_LOG" \
  NIKKI_SERVICE_LOG="$SYNC_SERVICE_LOG" \
  "$SYNC"
grep -Fxq 'configured=1' "$SYNC_STATUS"
grep -Fxq 'last_result=success' "$SYNC_STATUS"
grep -Eq '^last_attempt_epoch=[0-9]+$' "$SYNC_STATUS"
grep -Eq '^last_success_epoch=[0-9]+$' "$SYNC_STATUS"
grep -Fxq 'restart' "$SYNC_INIT_LOG"
if grep -Fq 'https://secret.example/subscription?token=do-not-leak' "$SYNC_STATUS"; then
  echo 'subscription status leaked the URL'
  exit 1
fi

if PATH="$BIN_DIR:$PATH" \
  NIKKI_SERVICE_RC=1 \
  UCI_SUBSCRIPTION_URL='https://secret.example/subscription?token=do-not-leak' \
  UCI_SUBSCRIPTION_SUCCESS=0 \
  NIKKI_SUBSCRIPTION_NIKKI_CONFIG="$SYNC_CONFIG" \
  NIKKI_SUBSCRIPTION_NIKKI_INIT="$BIN_DIR/nikki-init" \
  NIKKI_SUBSCRIPTION_STATUS_FILE="$SYNC_STATUS" \
  NIKKI_SUBSCRIPTION_LOCK_FILE="$SYNC_LOCK_FILE" \
  NIKKI_SUBSCRIPTION_FILE="$SYNC_SUBSCRIPTION_FILE" \
  NIKKI_INIT_LOG="$SYNC_INIT_LOG" \
  NIKKI_SERVICE_LOG="$SYNC_SERVICE_LOG" \
  "$SYNC"; then
  echo 'failed subscription update unexpectedly succeeded'
  exit 1
fi
grep -Fxq 'last_result=failed' "$SYNC_STATUS"

: >"$SYNC_INIT_LOG"
if PATH="$BIN_DIR:$PATH" \
  NIKKI_SERVICE_RC=0 \
  UCI_SUBSCRIPTION_URL='https://secret.example/subscription?token=do-not-leak' \
  UCI_SUBSCRIPTION_SUCCESS=0 \
  NIKKI_SUBSCRIPTION_NIKKI_CONFIG="$SYNC_CONFIG" \
  NIKKI_SUBSCRIPTION_NIKKI_INIT="$BIN_DIR/nikki-init" \
  NIKKI_SUBSCRIPTION_STATUS_FILE="$SYNC_STATUS" \
  NIKKI_SUBSCRIPTION_LOCK_FILE="$SYNC_LOCK_FILE" \
  NIKKI_SUBSCRIPTION_FILE="$SYNC_SUBSCRIPTION_FILE" \
  NIKKI_SERVICE_CONTENT='unexpected' \
  NIKKI_INIT_LOG="$SYNC_INIT_LOG" \
  NIKKI_SERVICE_LOG="$SYNC_SERVICE_LOG" \
  "$SYNC"; then
  echo 'unconfirmed subscription update unexpectedly succeeded' >&2
  exit 1
fi
grep -Fxq 'last_result=failed' "$SYNC_STATUS"
[ ! -s "$SYNC_INIT_LOG" ] || { echo 'unconfirmed update restarted Nikki'; exit 1; }

: >"$SYNC_INIT_LOG"
: >"$SYNC_SERVICE_LOG"
PATH="$BIN_DIR:$PATH" \
  UCI_NIKKI_PROFILE='file:final.yaml' \
  UCI_SUBSCRIPTION_URL='https://secret.example/subscription?token=do-not-leak' \
  NIKKI_SUBSCRIPTION_NIKKI_CONFIG="$SYNC_CONFIG" \
  NIKKI_SUBSCRIPTION_NIKKI_INIT="$BIN_DIR/nikki-init" \
  NIKKI_SUBSCRIPTION_STATUS_FILE="$SYNC_STATUS" \
  NIKKI_SUBSCRIPTION_LOCK_FILE="$SYNC_LOCK_FILE" \
  NIKKI_SUBSCRIPTION_FILE="$SYNC_SUBSCRIPTION_FILE" \
  NIKKI_INIT_LOG="$SYNC_INIT_LOG" \
  NIKKI_SERVICE_LOG="$SYNC_SERVICE_LOG" \
  "$SYNC"
grep -Fxq 'configured=0' "$SYNC_STATUS"
grep -Fxq 'last_result=unconfigured' "$SYNC_STATUS"
[ ! -s "$SYNC_INIT_LOG" ] || { echo 'file profile restarted Nikki'; exit 1; }
[ ! -s "$SYNC_SERVICE_LOG" ] || { echo 'file profile updated a subscription'; exit 1; }

printf '%s\n' 'same' >"$SYNC_SUBSCRIPTION_FILE"
: >"$SYNC_INIT_LOG"
MOCK_CORE_MARKER="$WORK_DIR/core"
: >"$MOCK_CORE_MARKER"
PATH="$BIN_DIR:$PATH" \
  MOCK_CORE_MARKER="$MOCK_CORE_MARKER" \
  UCI_NIKKI_PROFILE='subscription:subscription' \
  UCI_NIKKI_ENABLED=1 \
  UCI_SUBSCRIPTION_URL='https://secret.example/subscription?token=do-not-leak' \
  UCI_SUBSCRIPTION_SUCCESS=1 \
  NIKKI_SUBSCRIPTION_NIKKI_CONFIG="$SYNC_CONFIG" \
  NIKKI_SUBSCRIPTION_NIKKI_INIT="$BIN_DIR/nikki-init" \
  NIKKI_SUBSCRIPTION_STATUS_FILE="$SYNC_STATUS" \
  NIKKI_SUBSCRIPTION_LOCK_FILE="$SYNC_LOCK_FILE" \
  NIKKI_SUBSCRIPTION_FILE="$SYNC_SUBSCRIPTION_FILE" \
  NIKKI_SERVICE_CONTENT='same' \
  NIKKI_INIT_LOG="$SYNC_INIT_LOG" \
  NIKKI_SERVICE_LOG="$SYNC_SERVICE_LOG" \
  "$SYNC"
grep -Fxq 'last_result=unchanged' "$SYNC_STATUS"
[ ! -s "$SYNC_INIT_LOG" ] || { echo 'unchanged subscription restarted Nikki'; exit 1; }

# An unchanged subscription must still repair a core that went missing after
# boot or a prior update. A failed recovery is recorded, not reported as good.
rm -f "$MOCK_CORE_MARKER"
: >"$SYNC_INIT_LOG"
PATH="$BIN_DIR:$PATH" \
  MOCK_CORE_MARKER="$MOCK_CORE_MARKER" MOCK_INIT_START_CORE=1 \
  UCI_NIKKI_ENABLED=1 UCI_SUBSCRIPTION_URL='https://secret.example/subscription?token=do-not-leak' \
  NIKKI_SUBSCRIPTION_NIKKI_CONFIG="$SYNC_CONFIG" \
  NIKKI_SUBSCRIPTION_NIKKI_INIT="$BIN_DIR/nikki-init" \
  NIKKI_SUBSCRIPTION_STATUS_FILE="$SYNC_STATUS" \
  NIKKI_SUBSCRIPTION_LOCK_FILE="$SYNC_LOCK_FILE" \
  NIKKI_SUBSCRIPTION_FILE="$SYNC_SUBSCRIPTION_FILE" \
  NIKKI_SERVICE_CONTENT='same' NIKKI_INIT_LOG="$SYNC_INIT_LOG" NIKKI_SERVICE_LOG="$SYNC_SERVICE_LOG" \
  "$SYNC"
grep -Fxq start "$SYNC_INIT_LOG"
[ -e "$MOCK_CORE_MARKER" ]
grep -Fxq 'last_result=unchanged' "$SYNC_STATUS"

rm -f "$MOCK_CORE_MARKER"
if PATH="$BIN_DIR:$PATH" \
  MOCK_CORE_MARKER="$MOCK_CORE_MARKER" MOCK_INIT_START_CORE=0 \
  UCI_NIKKI_ENABLED=1 UCI_SUBSCRIPTION_URL='https://secret.example/subscription?token=do-not-leak' \
  NIKKI_SUBSCRIPTION_NIKKI_CONFIG="$SYNC_CONFIG" \
  NIKKI_SUBSCRIPTION_NIKKI_INIT="$BIN_DIR/nikki-init" \
  NIKKI_SUBSCRIPTION_STATUS_FILE="$SYNC_STATUS" \
  NIKKI_SUBSCRIPTION_LOCK_FILE="$SYNC_LOCK_FILE" \
  NIKKI_SUBSCRIPTION_FILE="$SYNC_SUBSCRIPTION_FILE" \
  NIKKI_SERVICE_CONTENT='same' NIKKI_INIT_LOG="$SYNC_INIT_LOG" NIKKI_SERVICE_LOG="$SYNC_SERVICE_LOG" \
  "$SYNC"; then
  echo 'absent core unexpectedly passed subscription verification' >&2
  exit 1
fi
grep -Fxq 'last_result=core-unavailable' "$SYNC_STATUS"

PATH="$BIN_DIR:$PATH" \
  WAN_UP=0 \
  WAN_ROUTE=0 \
  NIKKI_SUBSCRIPTION_MAX_ATTEMPTS=0 \
  UCI_SUBSCRIPTION_URL='https://secret.example/subscription?token=do-not-leak' \
  NIKKI_SUBSCRIPTION_NIKKI_CONFIG="$SYNC_CONFIG" \
  NIKKI_SUBSCRIPTION_NIKKI_INIT="$BIN_DIR/nikki-init" \
  NIKKI_SUBSCRIPTION_STATUS_FILE="$SYNC_STATUS" \
  NIKKI_SUBSCRIPTION_LOCK_FILE="$SYNC_LOCK_FILE" \
  NIKKI_SUBSCRIPTION_FILE="$SYNC_SUBSCRIPTION_FILE" \
  NIKKI_INIT_LOG="$SYNC_INIT_LOG" \
  NIKKI_SERVICE_LOG="$SYNC_SERVICE_LOG" \
  "$SYNC"
grep -Fxq 'last_result=deferred-wan' "$SYNC_STATUS"


# CPE-5G S13 WAN-only gate: when cpe5g_nikki_wan_sync.main.enabled=1 and wired
# wan is not online, nikki-subscription-sync must defer without downloading,
# enabling nikki, committing enabled=1, or restarting mihomo (even when usb0 is
# the main-table default route).
GATE_BIN="$WORK_DIR/gate-bin"
mkdir -p "$GATE_BIN"
cp -f "$BIN_DIR/"* "$GATE_BIN/"
cat >"$GATE_BIN/uci" <<'EOF'
#!/bin/sh
if [ "${1:-}" = -q ]; then shift; fi
cmd="${1:-}"; shift || true
case "$cmd" in
  get)
    case "${1:-}" in
      cpe5g_nikki_wan_sync.main.enabled) printf '%s\n' "${MOCK_WAN_GATE:-0}" ;;
      nikki.config.profile) printf '%s\n' 'subscription:subscription' ;;
      nikki.config.enabled) printf '%s\n' "${UCI_NIKKI_ENABLED:-0}" ;;
      nikki.subscription.url) printf '%s\n' "${UCI_SUBSCRIPTION_URL:-}" ;;
      nikki.subscription.success) printf '%s\n' "${UCI_SUBSCRIPTION_SUCCESS:-1}" ;;
      *) exit 1 ;;
    esac
    ;;
  set)
    [ -z "${UCI_SET_LOG:-}" ] || printf '%s\n' "$*" >>"$UCI_SET_LOG"
    ;;
  commit)
    [ -z "${UCI_COMMIT_LOG:-}" ] || printf '%s\n' "$*" >>"$UCI_COMMIT_LOG"
    ;;
esac
EOF
chmod 0755 "$GATE_BIN/uci"

GATE_STATUS="$WORK_DIR/gate-status"
GATE_WAN_STATUS="$WORK_DIR/gate-wan-track"
GATE_SERVICE_LOG="$WORK_DIR/gate-service.log"
GATE_INIT_LOG="$WORK_DIR/gate-init.log"
GATE_SET_LOG="$WORK_DIR/gate-uci-set.log"
GATE_COMMIT_LOG="$WORK_DIR/gate-uci-commit.log"
GATE_SUB_FILE="$WORK_DIR/gate-sub.yaml"
: >"$GATE_SERVICE_LOG"; : >"$GATE_INIT_LOG"; : >"$GATE_SET_LOG"; : >"$GATE_COMMIT_LOG"
printf 'disabled\n' >"$GATE_WAN_STATUS"
PATH="$GATE_BIN:$PATH" \
  MOCK_WAN_GATE=1 WAN_ROUTE=1 WAN_UP=0 \
  CPE5G_WAN_STATUS_FILE="$GATE_WAN_STATUS" CPE5G_WAN_UBUS_UP=false \
  UCI_NIKKI_ENABLED=0 UCI_SUBSCRIPTION_URL='https://secret.example/subscription?token=do-not-leak' \
  NIKKI_SUBSCRIPTION_NIKKI_CONFIG="$SYNC_CONFIG" \
  NIKKI_SUBSCRIPTION_NIKKI_INIT="$GATE_BIN/nikki-init" \
  NIKKI_SUBSCRIPTION_STATUS_FILE="$GATE_STATUS" \
  NIKKI_SUBSCRIPTION_LOCK_FILE="$SYNC_LOCK_FILE" \
  NIKKI_SUBSCRIPTION_FILE="$GATE_SUB_FILE" \
  NIKKI_INIT_LOG="$GATE_INIT_LOG" NIKKI_SERVICE_LOG="$GATE_SERVICE_LOG" \
  UCI_SET_LOG="$GATE_SET_LOG" UCI_COMMIT_LOG="$GATE_COMMIT_LOG" \
  "$SYNC"
grep -Fxq 'last_result=deferred-wan' "$GATE_STATUS"
[ ! -s "$GATE_SERVICE_LOG" ] || { echo 'WAN gate unexpectedly updated subscription while wan was offline' >&2; exit 1; }
[ ! -s "$GATE_INIT_LOG" ] || { echo 'WAN gate unexpectedly restarted nikki while wan was offline' >&2; exit 1; }
[ ! -s "$GATE_SET_LOG" ] || { echo 'WAN gate unexpectedly set nikki.config.enabled while wan was offline' >&2; exit 1; }
[ ! -s "$GATE_COMMIT_LOG" ] || { echo 'WAN gate unexpectedly committed nikki while wan was offline' >&2; exit 1; }

# When WAN-only gate is active AND wired wan is truly online, update runs with
# RAM-only enabled=1 (no uci commit nikki) so reboot without wan stays disabled.
: >"$GATE_SERVICE_LOG"; : >"$GATE_INIT_LOG"; : >"$GATE_SET_LOG"; : >"$GATE_COMMIT_LOG"
printf 'online\n' >"$GATE_WAN_STATUS"
PATH="$GATE_BIN:$PATH" \
  MOCK_WAN_GATE=1 WAN_ROUTE=1 WAN_UP=1 MOCK_CORE_MARKER="$MOCK_CORE_MARKER" MOCK_INIT_START_CORE=1 \
  CPE5G_WAN_STATUS_FILE="$GATE_WAN_STATUS" CPE5G_WAN_UBUS_UP=true \
  UCI_NIKKI_ENABLED=0 UCI_SUBSCRIPTION_URL='https://secret.example/subscription?token=do-not-leak' \
  NIKKI_SUBSCRIPTION_NIKKI_CONFIG="$SYNC_CONFIG" \
  NIKKI_SUBSCRIPTION_NIKKI_INIT="$GATE_BIN/nikki-init" \
  NIKKI_SUBSCRIPTION_STATUS_FILE="$GATE_STATUS" \
  NIKKI_SUBSCRIPTION_LOCK_FILE="$SYNC_LOCK_FILE" \
  NIKKI_SUBSCRIPTION_FILE="$GATE_SUB_FILE" \
  NIKKI_SERVICE_CONTENT='updated' \
  NIKKI_INIT_LOG="$GATE_INIT_LOG" NIKKI_SERVICE_LOG="$GATE_SERVICE_LOG" \
  UCI_SET_LOG="$GATE_SET_LOG" UCI_COMMIT_LOG="$GATE_COMMIT_LOG" \
  "$SYNC"
grep -Fxq 'last_result=success' "$GATE_STATUS"
grep -Fq 'nikki.config.enabled=1' "$GATE_SET_LOG"
[ ! -s "$GATE_COMMIT_LOG" ] || { echo 'WAN gate must not commit nikki.config.enabled=1 to flash' >&2; exit 1; }

echo 'nikki subscription sync test passed'
