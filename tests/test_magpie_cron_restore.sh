#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INIT="$ROOT_DIR/files/etc/init.d/magpie-cron-restore"
UCI="$ROOT_DIR/files/etc/uci-defaults/99-enable-magpie-cron-restore"
RC_LOCAL="$ROOT_DIR/files/etc/rc.local"
WORKFLOW="$ROOT_DIR/.github/workflows/WRT-CORE.yml"

test -x "$INIT"
test -x "$UCI"
sh -n "$INIT"
sh -n "$UCI"

grep -Fq 'USE_PROCD=1' "$INIT"
grep -Fq 'START=91' "$INIT"
grep -Fq 'restore-magpie-cron.sh' "$INIT"
if grep -Eq '[0-9*]+[[:space:]]+[0-9*]+[[:space:]]+[0-9*]+[[:space:]]+[0-9*]+[[:space:]]+[0-9*]+.*magpie-auto-upgrade' "$INIT"; then
	echo 'init script must not hardcode a cron schedule' >&2
	exit 1
fi

grep -Fq '/data/scripts/restore-magpie-cron.sh' "$RC_LOCAL"
grep -Fq 'magpie-cron-restore enable' "$UCI"
grep -Fq 'magpie-cron-restore start' "$UCI"

grep -Fq 'cp -f ./files/etc/init.d/magpie-cron-restore ./wrt/files/etc/init.d/magpie-cron-restore' "$WORKFLOW"
grep -Fq 'cp -f ./files/etc/uci-defaults/99-enable-magpie-cron-restore ./wrt/files/etc/uci-defaults/99-enable-magpie-cron-restore' "$WORKFLOW"
grep -Fq './wrt/files/etc/init.d/magpie-cron-restore' "$WORKFLOW"
grep -Fq './wrt/files/etc/uci-defaults/99-enable-magpie-cron-restore' "$WORKFLOW"
grep -Fq 'ln -sf ../init.d/magpie-cron-restore ./wrt/files/etc/rc.d/S91magpie-cron-restore' "$WORKFLOW"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin"
cat >"$TMP/bin/logger" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >>"$LOGGER_LOG"
EOF
cat >"$TMP/restore.sh" <<'EOF'
#!/bin/sh
printf 'restore\n' >>"$RESTORE_LOG"
exit "${FAKE_RESTORE_RC:-0}"
EOF
cat >"$TMP/cron" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >>"$CRON_LOG"
EOF
chmod 755 "$TMP/bin/logger" "$TMP/restore.sh" "$TMP/cron"
: >"$TMP/logger.log"
: >"$TMP/restore.log"
: >"$TMP/cron.log"

run_start() {
	env PATH="$TMP/bin:$PATH" LOGGER_LOG="$TMP/logger.log" RESTORE_LOG="$TMP/restore.log" \
		CRON_LOG="$TMP/cron.log" MAGPIE_CRON_RESTORE_SCRIPT="$TMP/restore.sh" \
		MAGPIE_CRON_CRON_INIT="$TMP/cron" FAKE_RESTORE_RC="${FAKE_RESTORE_RC:-0}" \
		bash -c '. "$1"; start_service' _ "$INIT"
}

# Restore runs once and cron is asked to reload.
run_start
test "$(wc -l <"$TMP/restore.log")" -eq 1
grep -Fxq 'reload' "$TMP/cron.log"
grep -Fq 'restored Magpie auto-upgrade cron entry' "$TMP/logger.log"

# Missing /data worker is a clean no-op (fresh /data after install).
: >"$TMP/restore.log"
: >"$TMP/cron.log"
env PATH="$TMP/bin:$PATH" LOGGER_LOG="$TMP/logger.log" RESTORE_LOG="$TMP/restore.log" \
	CRON_LOG="$TMP/cron.log" MAGPIE_CRON_RESTORE_SCRIPT="$TMP/missing.sh" \
	MAGPIE_CRON_CRON_INIT="$TMP/cron" \
	bash -c '. "$1"; start_service' _ "$INIT"
test ! -s "$TMP/restore.log"
test ! -s "$TMP/cron.log"

# A failing worker reports failure and does not claim success.
: >"$TMP/logger.log"
: >"$TMP/cron.log"
if FAKE_RESTORE_RC=1 run_start; then
	echo 'failing restore worker must return non-zero' >&2
	exit 1
fi
test ! -s "$TMP/cron.log"
grep -Fq 'restore script failed' "$TMP/logger.log"

echo 'magpie cron restore init tests passed'
