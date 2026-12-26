#!/bin/sh
# Idempotent Tailscale Serve TCP 6677 reconciliation for CPE-5G S13.
# Exposes only the UDX710 management UI (192.168.66.1:6677) over the
# authenticated Headscale Tailnet. Never enables Funnel, never creates DNAT,
# never modifies firewall/mwan3/routing/Lucky/Nikki, never uses
# `tailscale serve reset`, and never prints tailscaled.state or credentials.
set -eu

CONFIG_SECTION="${CPE5G_TAILNET_UDX_CONFIG:-cpe5g_tailnet_udx.main}"
STATUS_FILE="${CPE5G_TAILNET_UDX_STATUS_FILE:-/var/run/cpe5g-tailnet-udx/status.json}"
LOCK_DIR="${CPE5G_TAILNET_UDX_LOCK_DIR:-/var/run/cpe5g-tailnet-udx.lock}"
BOARD_FILE="${CPE5G_TAILNET_UDX_BOARD_FILE:-/tmp/sysinfo/board_name}"
MOUNTS_FILE="${CPE5G_TAILNET_UDX_MOUNTS_FILE:-/proc/mounts}"
TAILSCALE_INIT="${CPE5G_TAILNET_UDX_TAILSCALE_INIT:-/etc/init.d/tailscale}"
TAILSCALE_BIN="${CPE5G_TAILNET_UDX_TAILSCALE_BIN:-tailscale}"
CURL_BIN="${CPE5G_TAILNET_UDX_CURL_BIN:-curl}"
IP_BIN="${CPE5G_TAILNET_UDX_IP_BIN:-ip}"
SS_BIN="${CPE5G_TAILNET_UDX_SS_BIN:-ss}"
NETSTAT_BIN="${CPE5G_TAILNET_UDX_NETSTAT_BIN:-netstat}"
SLEEP_BIN="${CPE5G_TAILNET_UDX_SLEEP_BIN:-sleep}"

log_msg() {
	level="$1"
	shift
	if command -v logger >/dev/null 2>&1; then
		logger -t cpe5g-tailnet-udx -p "daemon.$level" -- "$*" 2>/dev/null || true
	fi
	printf 'cpe5g-tailnet-udx [%s]: %s\n' "$level" "$*" >&2
}

uci_get() {
	opt="$1"
	def="${2:-}"
	if command -v uci >/dev/null 2>&1; then
		val="$(uci -q get "$CONFIG_SECTION.$opt" 2>/dev/null || true)"
		[ -n "$val" ] && printf '%s\n' "$val" || printf '%s\n' "$def"
	else
		printf '%s\n' "$def"
	fi
}

json_valid() {
	file="$1"
	[ -s "$file" ] || return 1
	if command -v jq >/dev/null 2>&1; then
		jq -e 'type == "object"' "$file" >/dev/null 2>&1
	elif command -v jsonfilter >/dev/null 2>&1; then
		case "$(head -c 1 "$file" | tr -d '[:space:]')" in
			'{') ;;
			*) return 1 ;;
		esac
		jsonfilter -i "$file" -e '$' >/dev/null 2>&1
	else
		return 1
	fi
}

json_get() {
	file="$1"
	expr="$2"
	if command -v jq >/dev/null 2>&1; then
		jq_expr="$(printf '%s' "$expr" | sed 's/^@//')"
		jq -r "($jq_expr) // empty | if type == \"array\" or type == \"object\" then @json else tostring end" "$file" 2>/dev/null || true
	elif command -v jsonfilter >/dev/null 2>&1; then
		jsonfilter -i "$file" -e "$expr" 2>/dev/null || true
	fi
}

file_mode_octal() {
	path="$1"
	if stat -c '%a' "$path" >/dev/null 2>&1; then
		stat -c '%a' "$path"
	elif stat -f '%Lp' "$path" >/dev/null 2>&1; then
		stat -f '%Lp' "$path"
	else
		printf '%s\n' ""
	fi
}

write_status() {
	state="$1"
	detail="$2"
	actual_ip="${3:-}"
	dir="$(dirname "$STATUS_FILE")"
	mkdir -p -m 700 "$dir" 2>/dev/null || true
	now_ts="$(date +%s 2>/dev/null || echo 0)"
	tmp="$STATUS_FILE.$$.tmp"
	printf '{"state":"%s","detail":"%s","expected_hostname":"%s","listen_port":%s,"target":"%s","tailnet_ip":"%s","updated":%s}\n' \
		"$state" "$detail" "$EXPECTED_HOSTNAME" "$LISTEN_PORT" "$TARGET" "$actual_ip" "$now_ts" >"$tmp"
	chmod 600 "$tmp" 2>/dev/null || true
	mv "$tmp" "$STATUS_FILE"
}

load_settings() {
	ENABLED="$(uci_get enabled 1)"
	EXPECTED_HOSTNAME="$(uci_get expected_hostname cpe-5g-s13)"
	EXPECTED_BOARD="$(uci_get expected_board jdcloud,re-ss-01)"
	LISTEN_PORT="$(uci_get listen_port 6677)"
	TARGET="$(uci_get target 192.168.66.1:6677)"
	TARGET_DEV="$(uci_get target_dev usb0)"
	ORIGINAL_IP="$(uci_get original_tailnet_ip 100.64.0.53)"
	RETRY_INTERVAL="$(uci_get retry_interval 15)"
	MAX_RETRIES="$(uci_get max_retries 20)"
	PROBE_TIMEOUT="$(uci_get probe_timeout 5)"
	STATE_FILE="$(uci_get state_file /data/tailscale/tailscaled.state)"
	READY_FILE="$(uci_get ready_file /var/run/tailscale-state-persist.ready)"
	DATA_ROOT="$(uci_get data_root /data)"

	case "$LISTEN_PORT" in ''|*[!0-9]*) LISTEN_PORT=6677 ;; esac
	case "$RETRY_INTERVAL" in ''|*[!0-9]*) RETRY_INTERVAL=15 ;; esac
	case "$MAX_RETRIES" in ''|*[!0-9]*) MAX_RETRIES=20 ;; esac
	case "$PROBE_TIMEOUT" in ''|*[!0-9]*) PROBE_TIMEOUT=5 ;; esac
	[ "$MAX_RETRIES" -ge 1 ] || MAX_RETRIES=1
}

is_allowed_hostname_pattern() {
	case "$1" in
		cpe-5g-s[0-9]*)
			rest="${1#cpe-5g-s}"
			case "$rest" in ''|*[!0-9]*) return 1 ;; *) return 0 ;; esac
			;;
		*) return 1 ;;
	esac
}

data_is_persistent_mount() {
	[ -d "$DATA_ROOT" ] && [ ! -L "$DATA_ROOT" ] || return 1
	[ -r "$MOUNTS_FILE" ] || return 1
	awk -v mount="$DATA_ROOT" '
		$2 == mount && $1 ~ /^\/dev\// && $3 !~ /^(overlay|tmpfs|ramfs|squashfs|rootfs)$/ { found = 1 }
		END { exit found ? 0 : 1 }
	' "$MOUNTS_FILE"
}

check_state_file() {
	[ -f "$READY_FILE" ] || { echo "state-persist-not-ready"; return 1; }
	[ -e "$STATE_FILE" ] || { echo "state-file-missing"; return 1; }
	[ ! -L "$STATE_FILE" ] || { echo "state-file-symlink"; return 1; }
	[ -s "$STATE_FILE" ] || { echo "state-file-empty"; return 1; }
	mode="$(file_mode_octal "$STATE_FILE")"
	case "$mode" in
		600|400) return 0 ;;
		*) echo "state-file-bad-mode:${mode:-unknown}"; return 1 ;;
	esac
}

short_label() {
	val="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
	val="${val%.}"
	printf '%s\n' "${val%%.*}"
}

port_is_listening_externally() {
	port="$1"
	out=""
	if command -v "$SS_BIN" >/dev/null 2>&1; then
		out="$("$SS_BIN" -ltn 2>/dev/null || true)"
	elif command -v "$NETSTAT_BIN" >/dev/null 2>&1; then
		out="$("$NETSTAT_BIN" -ltn 2>/dev/null || true)"
	else
		return 1
	fi
	printf '%s\n' "$out" | awk -v p=":$port" '
		NR > 1 && ($4 ~ p"$" || $4 ~ p"[^0-9]" || $5 ~ p"$" || $5 ~ p"[^0-9]") { found = 1 }
		END { exit found ? 0 : 1 }
	'
}

serve_other_keys_signature() {
	file="$1"
	port="$2"
	if command -v jq >/dev/null 2>&1; then
		jq -r --arg p "$port" '
			[
				((.TCP // {}) | keys[] | select(. != $p) | "TCP:" + .),
				((.Web // {}) | keys[] | select(endswith(":" + $p) | not) | "Web:" + .)
			] | sort | join(",")
		' "$file" 2>/dev/null || true
	else
		printf '%s\n' ""
	fi
}

serve_has_port_funnel() {
	file="$1"
	port="$2"
	if command -v jq >/dev/null 2>&1; then
		jq -e --arg p "$port" '
			(.AllowFunnel // {}) | to_entries | any(
				(.value == true) and (.key == $p or (.key | endswith(":" + $p)))
			)
		' "$file" >/dev/null 2>&1
	elif command -v jsonfilter >/dev/null 2>&1; then
		v="$(jsonfilter -i "$file" -e "@.AllowFunnel[\"$port\"]" 2>/dev/null || true)"
		[ "$v" = "true" ] && return 0
		grep -Eq "\"[^\":]*:${port}\"[[:space:]]*:[[:space:]]*true" "$file" 2>/dev/null
	else
		return 1
	fi
}

serve_has_web_conflict_on_port() {
	file="$1"
	port="$2"
	if command -v jq >/dev/null 2>&1; then
		jq -e --arg p "$port" '
			(.Web // {}) | keys | any(endswith(":" + $p))
		' "$file" >/dev/null 2>&1
	else
		grep -Eq "\"Web\"" "$file" 2>/dev/null && grep -Eq "\"[^\":]+:${port}\"" "$file" 2>/dev/null
	fi
}

serve_tcp_forward_for_port() {
	file="$1"
	port="$2"
	if command -v jq >/dev/null 2>&1; then
		jq -r --arg p "$port" '(.TCP[$p].TCPForward // empty)' "$file" 2>/dev/null || true
	elif command -v jsonfilter >/dev/null 2>&1; then
		jsonfilter -i "$file" -e "@.TCP[\"$port\"].TCPForward" 2>/dev/null || true
	fi
}

# Return codes:
#   0 = ok (already configured or successfully reconciled) or intentionally disabled / non-target
#   1 = hard error / conflict / invalid JSON / identity mismatch (do not retry)
#   2 = transient prerequisite not ready (eligible for bounded retry)
reconcile_once() {
	load_settings

	case "$ENABLED" in
		1|true|yes|on|enabled) ;;
		*)
			log_msg notice "disabled via UCI ($CONFIG_SECTION.enabled=$ENABLED); leaving Tailscale Serve untouched"
			write_status "disabled" "uci-disabled" ""
			return 0
			;;
	esac

	if ! is_allowed_hostname_pattern "$EXPECTED_HOSTNAME"; then
		log_msg err "refusing unsupported expected_hostname: $EXPECTED_HOSTNAME (must match cpe-5g-s<num>)"
		write_status "refused" "invalid-expected-hostname" ""
		return 1
	fi

	board="$(cat "$BOARD_FILE" 2>/dev/null || true)"
	if [ "$board" != "$EXPECTED_BOARD" ]; then
		log_msg notice "non-target board (${board:-unknown} != $EXPECTED_BOARD); skipping"
		write_status "skipped" "non-target-board" ""
		return 0
	fi

	# Also guard against running on a sibling RE-SS-01 (e.g., ss01-12) even before
	# tailscale status is queried, if headscale_auto_enroll explicitly names another host.
	if command -v uci >/dev/null 2>&1; then
		cfg_host="$(uci -q get headscale_auto_enroll.main.hostname_override 2>/dev/null || true)"
		if [ -n "$cfg_host" ] && [ "$(short_label "$cfg_host")" != "$EXPECTED_HOSTNAME" ]; then
			log_msg notice "node identity mismatch in headscale_auto_enroll ($cfg_host != $EXPECTED_HOSTNAME); skipping"
			write_status "skipped" "non-target-hostname-override" ""
			return 0
		fi
	fi

	if ! data_is_persistent_mount; then
		log_msg warning "deferred: $DATA_ROOT is not a persistent block mount"
		write_status "deferred" "data-not-mounted" ""
		return 2
	fi

	state_err="$(check_state_file || true)"
	if [ -n "$state_err" ]; then
		log_msg warning "deferred: $state_err"
		write_status "deferred" "$state_err" ""
		return 2
	fi

	if [ ! -x "$TAILSCALE_INIT" ] || ! "$TAILSCALE_INIT" running >/dev/null 2>&1; then
		log_msg warning "deferred: tailscaled is not running"
		write_status "deferred" "tailscaled-not-running" ""
		return 2
	fi

	if ! command -v "$TAILSCALE_BIN" >/dev/null 2>&1; then
		log_msg warning "deferred: tailscale CLI unavailable"
		write_status "deferred" "tailscale-cli-missing" ""
		return 2
	fi

	tmp_dir="$WORK_TMP_DIR"
	mkdir -p "$tmp_dir"
	rm -f "$tmp_dir/ts-status.json" "$tmp_dir/serve-before.json" "$tmp_dir/serve-after.json"

	ts_status="$tmp_dir/ts-status.json"
	if ! "$TAILSCALE_BIN" status --json >"$ts_status" 2>/dev/null || ! json_valid "$ts_status"; then
		log_msg warning "deferred: tailscale status JSON unavailable or invalid"
		write_status "deferred" "tailscale-status-unavailable" ""
		return 2
	fi

	backend="$(json_get "$ts_status" '@.BackendState')"
	if [ "$backend" != "Running" ]; then
		log_msg warning "deferred: Tailscale BackendState=${backend:-unknown} (not Running/logged in)"
		write_status "deferred" "tailscale-not-logged-in" ""
		return 2
	fi

	dns_name="$(json_get "$ts_status" '@.Self.DNSName')"
	node_label="$(short_label "$dns_name")"
	if [ -z "$node_label" ]; then
		pref_host="$("$TAILSCALE_BIN" debug prefs 2>/dev/null | jsonfilter -e '@.Hostname' 2>/dev/null || true)"
		if [ -z "$pref_host" ] && command -v jq >/dev/null 2>&1; then
			pref_host="$("$TAILSCALE_BIN" debug prefs 2>/dev/null | jq -r '.Hostname // empty' 2>/dev/null || true)"
		fi
		node_label="$(short_label "$pref_host")"
	fi

	if [ -z "$node_label" ]; then
		log_msg warning "refusing: cannot verify Tailscale node identity (empty DNSName/Hostname)"
		write_status "refused" "identity-unknown" ""
		return 1
	fi

	if [ "$node_label" != "$EXPECTED_HOSTNAME" ]; then
		log_msg notice "non-target Tailscale node ($node_label != $EXPECTED_HOSTNAME); skipping"
		write_status "skipped" "non-target-node" ""
		return 0
	fi

	actual_ip=""
	if command -v jq >/dev/null 2>&1; then
		actual_ip="$(jq -r '(.Self.TailscaleIPs // [])[] | select(startswith("100."))' "$ts_status" 2>/dev/null | head -n 1 || true)"
	else
		actual_ip="$(jsonfilter -i "$ts_status" -e '@.Self.TailscaleIPs[0]' 2>/dev/null || true)"
	fi
	if [ -n "$ORIGINAL_IP" ] && [ -n "$actual_ip" ] && [ "$actual_ip" != "$ORIGINAL_IP" ]; then
		log_msg warning "Tailnet IP changed (original=$ORIGINAL_IP, actual=$actual_ip); keeping authorized node without re-enroll"
	fi

	if ! "$IP_BIN" link show "$TARGET_DEV" >/dev/null 2>&1; then
		log_msg warning "deferred: interface $TARGET_DEV not present yet"
		write_status "deferred" "usb-interface-missing" "$actual_ip"
		return 2
	fi

	probe_code="$("$CURL_BIN" -sS --noproxy '*' --connect-timeout 3 --max-time "$PROBE_TIMEOUT" -o /dev/null -w '%{http_code}' "http://${TARGET}/" 2>/dev/null || echo 000)"
	case "$probe_code" in
		200|301|302|303|307|308|401|403) ;;
		*)
			log_msg warning "deferred: UDX710 backend http://${TARGET}/ not ready (http=$probe_code)"
			write_status "deferred" "udx-backend-not-ready" "$actual_ip"
			return 2
			;;
	esac

	serve_before="$tmp_dir/serve-before.json"
	if ! "$TAILSCALE_BIN" serve status --json >"$serve_before" 2>/dev/null || ! json_valid "$serve_before"; then
		log_msg err "invalid or unreadable JSON from tailscale serve status --json; refusing to write"
		write_status "error" "invalid-serve-json" "$actual_ip"
		return 1
	fi

	if serve_has_port_funnel "$serve_before" "$LISTEN_PORT"; then
		log_msg err "conflict: Funnel is enabled on port $LISTEN_PORT; refusing to modify"
		write_status "conflict" "funnel-enabled-on-port" "$actual_ip"
		return 1
	fi

	if serve_has_web_conflict_on_port "$serve_before" "$LISTEN_PORT"; then
		log_msg err "conflict: existing Web Serve handler uses port $LISTEN_PORT; refusing to overwrite"
		write_status "conflict" "web-handler-conflict" "$actual_ip"
		return 1
	fi

	current_forward="$(serve_tcp_forward_for_port "$serve_before" "$LISTEN_PORT")"
	if [ "$current_forward" = "$TARGET" ]; then
		log_msg notice "TCP $LISTEN_PORT -> $TARGET already configured (idempotent no-op)"
		write_status "ok" "unchanged" "$actual_ip"
		return 0
	fi

	if [ -n "$current_forward" ]; then
		log_msg err "conflict: TCP $LISTEN_PORT already forwards to $current_forward (expected $TARGET); refusing to overwrite"
		write_status "conflict" "tcp-forward-mismatch" "$actual_ip"
		return 1
	fi

	if port_is_listening_externally "$LISTEN_PORT"; then
		log_msg err "conflict: local TCP port $LISTEN_PORT is already occupied by another process; refusing to start Serve"
		write_status "conflict" "port-occupied" "$actual_ip"
		return 1
	fi

	other_before="$(serve_other_keys_signature "$serve_before" "$LISTEN_PORT")"

	log_msg notice "configuring Tailscale Serve TCP $LISTEN_PORT -> tcp://$TARGET"
	if ! "$TAILSCALE_BIN" serve --bg "--tcp=$LISTEN_PORT" "tcp://$TARGET" >/dev/null 2>&1; then
		log_msg err "tailscale serve command failed for TCP $LISTEN_PORT -> tcp://$TARGET"
		write_status "error" "serve-command-failed" "$actual_ip"
		return 1
	fi

	serve_after="$tmp_dir/serve-after.json"
	if ! "$TAILSCALE_BIN" serve status --json >"$serve_after" 2>/dev/null || ! json_valid "$serve_after"; then
		log_msg err "post-apply tailscale serve status JSON invalid"
		write_status "error" "post-apply-invalid-json" "$actual_ip"
		return 1
	fi

	if serve_has_port_funnel "$serve_after" "$LISTEN_PORT"; then
		log_msg err "post-apply violation: Funnel unexpectedly enabled on port $LISTEN_PORT"
		write_status "error" "post-apply-funnel-violation" "$actual_ip"
		return 1
	fi

	after_forward="$(serve_tcp_forward_for_port "$serve_after" "$LISTEN_PORT")"
	if [ "$after_forward" != "$TARGET" ]; then
		log_msg err "post-apply verification failed: got '${after_forward:-empty}', expected '$TARGET'"
		write_status "error" "post-apply-mismatch" "$actual_ip"
		return 1
	fi

	other_after="$(serve_other_keys_signature "$serve_after" "$LISTEN_PORT")"
	if [ "$other_before" != "$other_after" ]; then
		log_msg err "post-apply warning: non-$LISTEN_PORT Serve keys changed ($other_before -> $other_after)"
		write_status "error" "other-serve-keys-changed" "$actual_ip"
		return 1
	fi

	if [ -n "$ORIGINAL_IP" ] && [ -n "$actual_ip" ] && [ "$actual_ip" != "$ORIGINAL_IP" ]; then
		write_status "ok" "reconciled-ip-changed" "$actual_ip"
	else
		write_status "ok" "reconciled" "$actual_ip"
	fi
	log_msg notice "verified Tailscale Serve TCP $LISTEN_PORT -> $TARGET (tailnet_ip=${actual_ip:-unknown}, funnel=off)"
	return 0
}

cleanup_run() {
	if [ -n "${WORK_TMP_DIR:-}" ]; then
		rm -rf "$WORK_TMP_DIR" 2>/dev/null || true
	fi
	rmdir "$LOCK_DIR" 2>/dev/null || true
}

run_with_lock() {
	cmd="$1"
	mkdir "$LOCK_DIR" 2>/dev/null || {
		log_msg notice "another cpe5g-tailnet-udx instance holds $LOCK_DIR; exiting"
		return 0
	}
	WORK_TMP_DIR="$(mktemp -d 2>/dev/null || printf '/tmp/cpe5g-tailnet-udx.%s' "$$")"
	trap cleanup_run EXIT HUP INT TERM

	if [ "$cmd" = "daemon" ]; then
		load_settings
		attempt=1
		while [ "$attempt" -le "$MAX_RETRIES" ]; do
			if reconcile_once; then
				return 0
			else
				rc=$?
			fi
			if [ "$rc" -ne 2 ]; then
				return "$rc"
			fi
			if [ "$attempt" -ge "$MAX_RETRIES" ]; then
				log_msg warning "bounded retries exhausted ($MAX_RETRIES attempts); leaving system running"
				return 2
			fi
			attempt=$((attempt + 1))
			"$SLEEP_BIN" "$RETRY_INTERVAL"
		done
		return 2
	fi

	reconcile_once
}

case "${1:-reconcile}" in
	reconcile) run_with_lock reconcile ;;
	daemon) run_with_lock daemon ;;
	status)
		[ -r "$STATUS_FILE" ] && cat "$STATUS_FILE" || printf '{"state":"unknown","detail":"no-status-file"}\n'
		;;
	*)
		echo "usage: $0 [reconcile|daemon|status]" >&2
		exit 1
		;;
esac
