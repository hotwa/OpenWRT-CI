#!/bin/sh
# Shared runtime environment helpers for OpenCode, OMP, and Pi launchers.
# Pure POSIX sh; never uses eval/source on secret files and never logs values.

agent_data_mounted() {
	_ad_root="${1:-/data}"
	_ad_mounts="${2:-/proc/mounts}"
	awk -v target="$_ad_root" '$2 == target && $1 ~ /^\/dev\// && $3 ~ /^(ext4|f2fs)$/ { found = 1 } END { exit !found }' "$_ad_mounts" 2>/dev/null
}

agent_data_rw_mounted() {
	_ad_root="${1:-/data}"
	_ad_mounts="${2:-/proc/mounts}"
	awk -v target="$_ad_root" '
		$2 == target && $1 ~ /^\/dev\// && $3 ~ /^(ext4|f2fs)$/ {
			opts = "," $4 ","
			if (index(opts, ",rw,") > 0 && index(opts, ",ro,") == 0) found = 1
		}
		END { exit !found }
	' "$_ad_mounts" 2>/dev/null && [ -d "$_ad_root" ] && [ -w "$_ad_root" ]
}

agent_unified_homes_enabled() {
	_au_root="${1:-/data}"
	_au_override="${2:-}"
	case "$_au_override" in
		1) return 0 ;;
		0) return 1 ;;
	esac
	[ -f "$_au_root/agents/.unified-homes" ] && [ ! -L "$_au_root/agents/.unified-homes" ]
}

agent_load_hindsight_env() {
	_ah_root="${1:-/data}"
	_ah_file="${HINDSIGHT_ENV_FILE:-$_ah_root/agents/shared/hindsight/hindsight.env}"
	[ -e "$_ah_file" ] || return 0
	if [ -L "$_ah_file" ]; then
		echo "agent-env: WARN: refusing symlinked hindsight env file: $_ah_file" >&2
		return 0
	fi
	[ -f "$_ah_file" ] && [ -r "$_ah_file" ] || return 0
	_ah_mode="$(stat -c '%a' "$_ah_file" 2>/dev/null || true)"
	case "$_ah_mode" in
		""|600|400) ;;
		*)
			echo "agent-env: WARN: hindsight env file $_ah_file has broad mode $_ah_mode (expected 0600)" >&2
			;;
	esac
	while IFS= read -r _ah_line || [ -n "$_ah_line" ]; do
		# Strip optional trailing CR and leading spaces/tabs.
		_ah_line="$(printf '%s' "$_ah_line" | tr -d '\r')"
		case "$_ah_line" in
			""|\#*) continue ;;
		esac
		case "$_ah_line" in
			*=*) ;;
			*) continue ;;
		esac
		_ah_key="${_ah_line%%=*}"
		_ah_val="${_ah_line#*=}"
		# Strip matching surrounding single or double quotes without eval.
		case "$_ah_val" in
			\"*) _ah_val="${_ah_val#\"}"; _ah_val="${_ah_val%\"}" ;;
			\'*) _ah_val="${_ah_val#\'}"; _ah_val="${_ah_val%\'}" ;;
		esac
		case "$_ah_key" in
			HINDSIGHT_BASE_URL|HINDSIGHT_API_TOKEN|HINDSIGHT_BANK_ID|HINDSIGHT_MODE|HINDSIGHT_TIMEOUT)
				eval "_ah_cur="\${$_ah_key:-}""
				if [ -z "$_ah_cur" ]; then
					export "$_ah_key=$_ah_val"
				fi
				;;
		esac
	done < "$_ah_file"
	unset _ah_root _ah_file _ah_mode _ah_line _ah_key _ah_val _ah_cur
	return 0
}
