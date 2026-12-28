#!/bin/sh
# Event-driven Nikki gate for CPE-5G S13:
# - Start Nikki (RAM-only UCI delta, no flash commit) ONLY when wired wan is
#   both mwan3track-online and ubus-up.
# - Stop Nikki immediately when wan disconnects or only usb0 (5G SIM) is active.
# - Refuse to run on non-matching boards or sibling RE-SS-01 (e.g. ss01-12).
# - Never touch usb0, tailscale, mwan3, cpe5g-ipv6, or 6677 Serve.
set -eu
case ":${PATH:-}:" in *:/usr/sbin:*) export PATH ;; *) export PATH="${PATH:+$PATH:}/usr/sbin:/usr/bin:/sbin:/bin" ;; esac

ACTION="${1:-sync}"
CONFIG_SECTION="${CPE5G_NIKKI_SYNC_CONFIG:-cpe5g_nikki_wan_sync.main}"
WAN_STATUS_FILE="${CPE5G_WAN_STATUS_FILE:-/var/run/mwan3track/wan/STATUS}"
LOCK_FILE="${CPE5G_NIKKI_SYNC_LOCK:-/var/lock/cpe5g-nikki-wan-sync.lock}"
BOARD_FILE="${CPE5G_NIKKI_BOARD_FILE:-/tmp/sysinfo/board_name}"
DRY_RUN="${CPE5G_NIKKI_SYNC_DRY_RUN:-0}"
NIKKI_INIT="${CPE5G_NIKKI_INIT:-/etc/init.d/nikki}"
SLEEP_BIN="${CPE5G_NIKKI_SLEEP_BIN:-sleep}"

uci_get() {
	opt="$1"
	def="${2:-}"
	if command -v uci >/dev/null 2>&1; then
		val="$(uci -q get "$opt" 2>/dev/null || true)"
		[ -n "$val" ] && printf '%s\n' "$val" || printf '%s\n' "$def"
	else
		printf '%s\n' "$def"
	fi
}

log_msg() {
	if command -v logger >/dev/null 2>&1; then
		logger -t cpe5g-nikki-wan-sync "$*" 2>/dev/null || true
	fi
	[ "$DRY_RUN" = "1" ] && printf '%s\n' "cpe5g-nikki-wan-sync: $*"
	return 0
}

is_enabled() {
	val="$(uci_get "$CONFIG_SECTION.enabled" 1)"
	case "$val" in
		1|true|yes|on|enabled) return 0 ;;
		*) return 1 ;;
	esac
}

verify_identity() {
	expected_board="$(uci_get "$CONFIG_SECTION.expected_board" jdcloud,re-ss-01)"
	actual_board="$(cat "$BOARD_FILE" 2>/dev/null | tr -d '\r\n' || true)"
	if [ -n "$expected_board" ] && [ "$actual_board" != "$expected_board" ]; then
		log_msg "skip: board mismatch (actual=${actual_board:-unknown} expected=$expected_board)"
		return 1
	fi

	expected_host="$(uci_get "$CONFIG_SECTION.expected_hostname" cpe-5g-s13)"
	case "$expected_host" in
		cpe-5g-s[0-9]*) ;;
		*)
			log_msg "skip: invalid expected_hostname=$expected_host"
			return 1
			;;
	esac

	actual_host="${CPE5G_NIKKI_ACTUAL_HOSTNAME:-}"
	if [ -z "$actual_host" ] && command -v tailscale >/dev/null 2>&1; then
		ts_json="$(tailscale status --json 2>/dev/null || true)"
		if [ -n "$ts_json" ]; then
			if command -v jsonfilter >/dev/null 2>&1; then
				actual_host="$(printf '%s' "$ts_json" | jsonfilter -e '@.Self.HostName' 2>/dev/null || true)"
			elif command -v jq >/dev/null 2>&1; then
				actual_host="$(printf '%s' "$ts_json" | jq -r '.Self.HostName // empty' 2>/dev/null || true)"
			fi
		fi
	fi
	if [ -z "$actual_host" ]; then
		actual_host="$(uci_get cpe5g_tailnet_udx.main.expected_hostname '')"
	fi
	if [ -z "$actual_host" ]; then
		actual_host="$(uci_get headscale_auto_enroll.main.hostname '')"
	fi
	if [ -z "$actual_host" ] || [ "$actual_host" != "$expected_host" ]; then
		log_msg "skip: hostname mismatch (actual=${actual_host:-unknown} expected=$expected_host)"
		return 1
	fi
	return 0
}

wan_is_online() {
	track_status="$(cat "$WAN_STATUS_FILE" 2>/dev/null | tr -d '\r\n' || true)"
	[ "$track_status" = "online" ] || return 1
	if [ -n "${CPE5G_WAN_UBUS_UP:-}" ]; then
		[ "$CPE5G_WAN_UBUS_UP" = "true" ]
		return $?
	fi
	up_val="$(ubus call network.interface.wan status 2>/dev/null | jsonfilter -e '@.up' 2>/dev/null || true)"
	[ "$up_val" = "true" ]
}

stop_nikki_safe() {
	reason="$1"
	if [ "$DRY_RUN" = "1" ]; then
		log_msg "DRY_RUN: would stop nikki and clear enabled=1 ($reason)"
		return 0
	fi
	uci -q revert nikki.config.enabled >/dev/null 2>&1 || true
	if [ "$(uci_get nikki.config.enabled 0)" = "1" ]; then
		uci set nikki.config.enabled='0'
		uci commit nikki
	fi
	if pgrep -x mihomo >/dev/null 2>&1 || nft list table inet nikki >/dev/null 2>&1; then
		"$NIKKI_INIT" stop >/dev/null 2>&1 || true
		log_msg "stopped nikki ($reason)"
	else
		log_msg "nikki already stopped ($reason)"
	fi
}

start_nikki_wan() {
	reason="$1"
	if [ "$DRY_RUN" = "1" ]; then
		log_msg "DRY_RUN: would start nikki via RAM-only enabled=1 ($reason)"
		return 0
	fi
	if pgrep -x mihomo >/dev/null 2>&1; then
		log_msg "nikki already running ($reason)"
		return 0
	fi
	# RAM-only UCI delta: power loss/reboot without wan keeps enabled=0 on flash.
	uci set nikki.config.enabled='1'
	if "$NIKKI_INIT" start >/dev/null 2>&1; then
		log_msg "started nikki on wired wan ($reason)"
	else
		uci -q revert nikki.config.enabled >/dev/null 2>&1 || true
		log_msg "failed to start nikki on wired wan ($reason)"
		return 1
	fi
}

is_enabled || { log_msg "disabled by uci"; exit 0; }
verify_identity || exit 0

mkdir -p "$(dirname "$LOCK_FILE")" 2>/dev/null || true
exec 9>"$LOCK_FILE" || exit 1
if command -v flock >/dev/null 2>&1; then
	flock -w 30 9 || { log_msg "lock timeout for action=$ACTION"; exit 1; }
fi

DEBOUNCE_SEC="${CPE5G_NIKKI_CONNECT_DEBOUNCE:-$(uci_get "$CONFIG_SECTION.connect_debounce" 5)}"
case "$DEBOUNCE_SEC" in
	''|*[!0-9]*) DEBOUNCE_SEC=5 ;;
esac

case "$ACTION" in
	disconnected|ifdown)
		stop_nikki_safe "event=$ACTION"
		exit 0
		;;
	connected)
		if [ "$DEBOUNCE_SEC" -gt 0 ] && [ "$DRY_RUN" != "1" ]; then
			"$SLEEP_BIN" "$DEBOUNCE_SEC"
		fi
		if wan_is_online; then
			start_nikki_wan "event=connected"
		else
			stop_nikki_safe "event=connected-but-wan-not-online"
		fi
		exit 0
		;;
	sync|*)
		if wan_is_online; then
			start_nikki_wan "event=$ACTION"
		else
			stop_nikki_safe "event=$ACTION"
		fi
		exit 0
		;;
esac
