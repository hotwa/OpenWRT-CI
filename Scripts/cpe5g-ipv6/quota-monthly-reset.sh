#!/bin/sh
# Idempotent, backup-first monthly quota reset for CPE-5G S13.
# Preserves modem traffic_switch=1 and traffic_much cap at all times.
# Supports --dry-run (verifies prerequisites without mutating modem or ledger).
set -eu

QUOTA_DIR="${CPE_QUOTA_DIR:-/data/cpe5g-quota}"
CONFIG_FILE="$QUOTA_DIR/monthly-reset.json"
STATE_FILE="$QUOTA_DIR/monthly-reset-state.json"
LEDGER_FILE="$QUOTA_DIR/ledger.json"
HISTORY_DIR="$QUOTA_DIR/history"
LOCK_DIR="${CPE_QUOTA_RESET_LOCK:-/var/run/cpe5g-quota-monthly-reset.lock}"
MOUNTS_FILE="${CPE_QUOTA_MOUNTS_FILE:-/proc/mounts}"
USB_ADB_PY="${CPE_USB_ADB_PY:-/usr/libexec/cpe5g-ipv6/usb-adb-shell.py}"
PYTHON_BIN="${CPE_PYTHON_BIN:-python3}"

DRY_RUN=0
FORCE=0
for arg in "$@"; do
	case "$arg" in
		--dry-run) DRY_RUN=1 ;;
		--force) FORCE=1 ;;
		-h|--help)
			echo "usage: $0 [--dry-run] [--force]"
			exit 0
			;;
		*)
			echo "unknown option: $arg" >&2
			exit 1
			;;
	esac
done

log_msg() {
	level="$1"
	shift
	if command -v logger >/dev/null 2>&1; then
		logger -t cpe5g-quota-reset -p "daemon.$level" -- "$*" 2>/dev/null || true
	fi
	printf 'cpe5g-quota-reset [%s]: %s\n' "$level" "$*" >&2
}

json_get() {
	file="$1"
	expr="$2"
	[ -r "$file" ] || return 0
	if command -v jsonfilter >/dev/null 2>&1; then
		jsonfilter -i "$file" -e "$expr" 2>/dev/null || true
	elif command -v jq >/dev/null 2>&1; then
		jq_expr="$(printf '%s' "$expr" | sed 's/^@//')"
		jq -r "($jq_expr) // empty" "$file" 2>/dev/null || true
	fi
}

write_json_atomic() {
	target="$1"
	payload="$2"
	dir="$(dirname "$target")"
	mkdir -p -m 700 "$dir"
	tmp="$target.$$.tmp"
	printf '%s\n' "$payload" >"$tmp"
	chmod 600 "$tmp"
	sync "$tmp" 2>/dev/null || sync
	mv "$tmp" "$target"
}

data_is_rw_persistent() {
	awk '
		$2 == "/data" && $1 ~ /^\/dev\// && $3 ~ /^(ext4|f2fs)$/ && ("," $4 "," ~ /,rw,/) { found = 1 }
		END { exit found ? 0 : 1 }
	' "$MOUNTS_FILE" 2>/dev/null
}

release_lock() {
	rmdir "$LOCK_DIR" 2>/dev/null || true
}

run_adb() {
	"$PYTHON_BIN" "$USB_ADB_PY" "$1"
}

if ! data_is_rw_persistent; then
	log_msg warning "deferred: /data is not a writable persistent ext4/f2fs mount"
	exit 1
fi

if [ ! -r "$CONFIG_FILE" ]; then
	log_msg notice "monthly-reset.json not present; skipping"
	exit 0
fi

enabled="$(json_get "$CONFIG_FILE" '@.enabled')"
case "$enabled" in
	true|1) ;;
	*)
		log_msg notice "monthly reset disabled in $CONFIG_FILE"
		exit 0
		;;
esac

tz="$(json_get "$CONFIG_FILE" '@.timezone')"
[ -n "$tz" ] || tz="Asia/Shanghai"
current_month="$(TZ="$tz" date +%Y-%m)"
now_ts="$(date +%s)"

prev_month="$(json_get "$STATE_FILE" '@.month')"
prev_phase="$(json_get "$STATE_FILE" '@.phase')"
if [ "$FORCE" -eq 0 ] && [ "$prev_month" = "$current_month" ] && [ "$prev_phase" = "complete" ]; then
	log_msg notice "month $current_month already complete (idempotent no-op)"
	exit 0
fi

mkdir "$LOCK_DIR" 2>/dev/null || {
	log_msg notice "another reset holds $LOCK_DIR; exiting"
	exit 0
}
trap release_lock EXIT HUP INT TERM

if [ ! -x "$USB_ADB_PY" ] && [ ! -r "$USB_ADB_PY" ]; then
	log_msg err "usb-adb-shell helper missing: $USB_ADB_PY"
	exit 1
fi

probe_out="$(run_adb 'cat /proc/sys/kernel/random/boot_id; echo "---"; cat /sys/class/net/sipa_eth0/statistics/rx_bytes; echo "---"; cat /sys/class/net/sipa_eth0/statistics/tx_bytes; echo "---"; sqlite3 /home/root/6677/6677.db "SELECT key,value FROM config WHERE key IN ('\''traffic_switch'\'','\''traffic_much'\'');"')"
boot_id="$(printf '%s\n' "$probe_out" | awk 'NR==1{gsub(/\r/,""); print}')"
rx_bytes="$(printf '%s\n' "$probe_out" | awk 'NR==3{gsub(/\r/,""); print}')"
tx_bytes="$(printf '%s\n' "$probe_out" | awk 'NR==5{gsub(/\r/,""); print}')"

case "$boot_id" in
	????????-????-????-????-????????????) ;;
	*) log_msg err "invalid modem boot_id: ${boot_id:-empty}"; exit 1 ;;
esac
case "$rx_bytes" in ''|*[!0-9]*) log_msg err "invalid rx_bytes: ${rx_bytes:-empty}"; exit 1 ;; esac
case "$tx_bytes" in ''|*[!0-9]*) log_msg err "invalid tx_bytes: ${tx_bytes:-empty}"; exit 1 ;; esac

if [ "$DRY_RUN" -eq 1 ]; then
	printf '{"ok":true,"dry_run":true,"month":"%s","prev_month":"%s","prev_phase":"%s","boot":"%s","rx":"%s","tx":"%s"}\n' \
		"$current_month" "${prev_month:-none}" "${prev_phase:-none}" "$boot_id" "$rx_bytes" "$tx_bytes"
	exit 0
fi

# 1. Mark pending with timestamp so failures are observable and never silently ignored
write_json_atomic "$STATE_FILE" \
	"{\"version\":1,\"month\":\"$current_month\",\"phase\":\"pending\",\"started\":$now_ts,\"previousMonth\":\"${prev_month:-none}\"}"

# 2. Backup OpenWrt ledger.json + modem 6677.db/vnstat.db BEFORE any reset
backup_sub="$HISTORY_DIR/$current_month-$now_ts"
mkdir -p -m 700 "$backup_sub"
if [ -f "$LEDGER_FILE" ]; then
	cp -p "$LEDGER_FILE" "$backup_sub/ledger.json.before"
	chmod 600 "$backup_sub/ledger.json.before"
fi

modem_reset_cmd="
set -eu
mkdir -p /home/root/6677/quota-history/$current_month-$now_ts
cp -p /home/root/6677/6677.db /home/root/6677/quota-history/$current_month-$now_ts/6677.db
cp -p /var/lib/vnstat/vnstat.db /home/root/6677/quota-history/$current_month-$now_ts/vnstat.db
for p in /proc/[0-9]*; do
  [ \"\$(cat \"\$p/comm\" 2>/dev/null)\" = vnstatd ] && kill -TERM \"\${p##*/}\" || true
done
sleep 2
/home/root/6677/vnstat --config /home/root/6677/vnstatd.conf --remove --interface sipa_eth0 --force
/home/root/6677/vnstat --config /home/root/6677/vnstatd.conf --add --interface sipa_eth0
/home/root/6677/vnstatd --sync --config /home/root/6677/vnstatd.conf --daemon --pidfile /tmp/cpe6-vnstatd.pid
printf 'CPE6_MONTHLY_RESET_OK\n'
"

reset_out=""
if ! reset_out="$(run_adb "$modem_reset_cmd" 2>&1)" || ! printf '%s\n' "$reset_out" | grep -q 'CPE6_MONTHLY_RESET_OK'; then
	log_msg err "modem vnstat reset failed; ledger preserved untouched"
	write_json_atomic "$STATE_FILE" \
		"{\"version\":1,\"month\":\"$current_month\",\"phase\":\"failed\",\"started\":$now_ts,\"failed\":$(date +%s),\"previousMonth\":\"${prev_month:-none}\"}"
	exit 1
fi

# 3. Anchor OpenWrt ledger.json at current kernel counter baseline (used=0)
write_json_atomic "$LEDGER_FILE" \
	"{\"version\":1,\"boot\":\"$boot_id\",\"rx\":\"$rx_bytes\",\"tx\":\"$tx_bytes\",\"used\":\"0\"}"

# 4. Mark complete
completed_ts="$(date +%s)"
write_json_atomic "$STATE_FILE" \
	"{\"version\":1,\"month\":\"$current_month\",\"phase\":\"complete\",\"started\":$now_ts,\"completed\":$completed_ts,\"previousMonth\":\"${prev_month:-none}\"}"

log_msg notice "monthly quota reset complete for $current_month (modem traffic_switch/cap preserved)"
exit 0
