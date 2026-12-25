#!/usr/bin/env bash
# Covers files/etc/hotplug.d/iface/99-nikki-hijack-refresh:
# on slow boots Nikki renders its nft hijack table before netifd publishes the
# LAN l3_device, leaving set lan_inbound_device empty. This hotplug script must
# re-render and atomically replace the table as soon as the configured LAN
# interface comes up.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT_DIR/files/etc/hotplug.d/iface/99-nikki-hijack-refresh"
WORKFLOW="$ROOT_DIR/.github/workflows/WRT-CORE.yml"

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

# 1. Executable bit, POSIX syntax, and workflow staging.
[ -x "$SCRIPT" ] || fail "99-nikki-hijack-refresh must be executable in Git"
[ "$(git -C "$ROOT_DIR" ls-files --stage -- files/etc/hotplug.d/iface/99-nikki-hijack-refresh | awk '{print $1}')" = 100755 ] ||
  fail "99-nikki-hijack-refresh must be staged with mode 100755"
sh -n "$SCRIPT"
if command -v busybox >/dev/null 2>&1; then
  busybox sh -n "$SCRIPT"
fi

grep -Fq './files/etc/hotplug.d/iface/99-nikki-hijack-refresh ./wrt/files/etc/hotplug.d/iface/99-nikki-hijack-refresh' "$WORKFLOW" ||
  fail "WRT-CORE.yml must copy 99-nikki-hijack-refresh into wrt/files"
grep -Fq 'chmod 0755 ./wrt/files/etc/hotplug.d/iface/99-nikki-hijack-refresh' "$WORKFLOW" ||
  fail "WRT-CORE.yml must chmod 0755 99-nikki-hijack-refresh"

# 2. Mocked runtime harness (uci, ubus, jsonfilter, utpl, nft, logger, pid).
TMP="$(mktemp -d)"
BIN="$TMP/bin"
STATE="$TMP/state"
mkdir -p "$BIN" "$STATE"

sleep 600 &
SLEEPER_PID=$!
cleanup() {
  kill "$SLEEPER_PID" 2>/dev/null || true
  rm -rf "$TMP"
}
trap cleanup EXIT
echo "$SLEEPER_PID" > "$STATE/pid"

cat > "$BIN/uci" <<'SH'
#!/bin/sh
[ "${1:-}" = "-q" ] && shift
[ "${1:-}" = "get" ] || exit 1
case "${2:-}" in
  nikki.proxy.lan_inbound_interface)
    [ -n "${MOCK_LAN_IFACES+x}" ] || exit 1
    printf '%s\n' "$MOCK_LAN_IFACES"
    exit 0
    ;;
  *) exit 1 ;;
esac
SH

cat > "$BIN/ubus" <<'SH'
#!/bin/sh
[ "${1:-}" = "call" ] || exit 1
iface="${2:-}"
iface="${iface#network.interface.}"
iface="${iface%.status}"
l3=""
dev=""
for kv in ${MOCK_DEV_MAP:-}; do
  case "$kv" in
    "$iface"=/*) dev="${kv#*=}"; dev="${dev#/}"; l3="" ;;
    "$iface"=*)  dev="${kv#*=}"; l3="$dev" ;;
  esac
done
if [ -z "$dev" ]; then
  printf '{"up":false,"device":""}\n'
  exit 0
fi
printf '{"up":true,"l3_device":"%s","device":"%s"}\n' "$l3" "$dev"
SH

cat > "$BIN/jsonfilter" <<'SH'
#!/bin/sh
field="${2#@.}"
field="${field:-l3_device}"
sed -n 's/.*"'"$field"'":"\([^"]*\)".*/\1/p' | head -n 1
SH

cat > "$BIN/nft" <<'SH'
#!/bin/sh
if [ "${1:-}" = "-f" ]; then
  cat > "${MOCK_NFT_APPLIED:?}"
  exit "${MOCK_NFT_APPLY_RC:-0}"
fi
[ "${1:-}" = "list" ] || exit 1
case "${2:-}" in
  table)
    [ "${MOCK_NFT_TABLE_EXISTS:-1}" = 1 ] || exit 1
    echo "table inet nikki {"
    exit 0
    ;;
  set)
    [ "${2:-} ${3:-} ${4:-} ${5:-}" = "set inet nikki lan_inbound_device" ] || exit 1
    [ "${MOCK_NFT_TABLE_EXISTS:-1}" = 1 ] || exit 1
    printf 'table inet nikki {\n\tset lan_inbound_device {\n\t\ttype ifname\n\t\tflags interval\n\t\tauto-merge\n'
    if [ -n "${MOCK_NFT_SET_ELEMS:-}" ]; then
      printf '\t\telements = { '
      sep=""
      for d in $MOCK_NFT_SET_ELEMS; do
        printf '%s"%s"' "$sep" "$d"
        sep=", "
      done
      printf ' }\n'
    fi
    printf '\t}\n}\n'
    exit 0
    ;;
esac
exit 1
SH

cat > "$BIN/utpl" <<'SH'
#!/bin/sh
printf '%s\n' "$*" >> "${MOCK_UTPL_CALLS:?}"
[ "${MOCK_UTPL_RC:-0}" = 0 ] || exit "${MOCK_UTPL_RC:-1}"
cat "${MOCK_UTPL_OUT:?}"
SH

cat > "$BIN/logger" <<'SH'
#!/bin/sh
printf '%s\n' "$*" >> "${MOCK_LOGGER_FILE:?}"
SH
chmod +x "$BIN/uci" "$BIN/ubus" "$BIN/jsonfilter" "$BIN/nft" "$BIN/utpl" "$BIN/logger"

cat > "$STATE/hijack.ut" <<'UT'
// mocked template
UT

cat > "$TMP/rules_lan" <<'RULES'
table inet nikki {
	set lan_inbound_device {
		type ifname
		flags interval
		auto-merge
		elements = { "br-lan" }
	}
	chain lan_redirect {
		type nat hook prerouting priority dstnat; policy accept;
		iifname @lan_inbound_device meta l4proto tcp redirect to :7891
	}
}
RULES

cat > "$TMP/rules_guest" <<'RULES'
table inet nikki {
	set lan_inbound_device {
		type ifname
		flags interval
		auto-merge
		elements = { "br-lan", "br-guest" }
	}
	chain lan_redirect {
		type nat hook prerouting priority dstnat; policy accept;
		iifname @lan_inbound_device meta l4proto tcp redirect to :7891
	}
}
RULES

cat > "$TMP/rules_no_device" <<'RULES'
table inet nikki {
	set lan_inbound_device {
		type ifname
		flags interval
		auto-merge
		elements = { "br-other" }
	}
}
RULES

cat > "$TMP/rules_no_table" <<'RULES'
set lan_inbound_device {
	elements = { "br-lan" }
}
RULES

reset_state() {
  : > "$STATE/utpl_calls"
  : > "$STATE/nft_applied"
  : > "$STATE/logger"
}

# run_hotplug KEY=VALUE ... overrides individual mock knobs, then runs the script.
run_hotplug() {
  local -A vars=(
    [ACTION]="${ACTION:-ifup}"
    [INTERFACE]="${INTERFACE:-lan}"
    [MOCK_LAN_IFACES]="${MOCK_LAN_IFACES-lan}"
    [MOCK_DEV_MAP]="${MOCK_DEV_MAP-lan=br-lan}"
    [MOCK_NFT_TABLE_EXISTS]="${MOCK_NFT_TABLE_EXISTS:-1}"
    [MOCK_NFT_SET_ELEMS]="${MOCK_NFT_SET_ELEMS:-}"
    [MOCK_NFT_APPLY_RC]="${MOCK_NFT_APPLY_RC:-0}"
    [MOCK_UTPL_RC]="${MOCK_UTPL_RC:-0}"
    [MOCK_UTPL_OUT]="${MOCK_UTPL_OUT:-$TMP/rules_lan}"
  )
  local kv k
  for kv in "$@"; do
    k="${kv%%=*}"
    vars[$k]="${kv#*=}"
  done
  local -a eargs=(
    PATH="$BIN:/usr/bin:/bin"
    MOCK_UTPL_CALLS="$STATE/utpl_calls"
    MOCK_NFT_APPLIED="$STATE/nft_applied"
    MOCK_LOGGER_FILE="$STATE/logger"
    NIKKI_PID_FILE_PATH="${vars[MOCK_PID_FILE]:-$STATE/pid}"
    NIKKI_UTPL_BIN="$BIN/utpl"
    NIKKI_HIJACK_UT="$STATE/hijack.ut"
    NIKKI_LAN_DEVICE_WAIT_SECONDS=2
  )
  for k in "${!vars[@]}"; do
    [ "$k" = MOCK_PID_FILE ] && continue
    eargs+=("$k=${vars[$k]}")
  done
  env -i "${eargs[@]}" sh "$SCRIPT"
}

# Case 1: configured LAN ifup, set lacks device -> re-render + atomic replace.
reset_state
run_hotplug
grep -Fq -- "-S $STATE/hijack.ut" "$STATE/utpl_calls" || fail "utpl was not invoked for $TMP"
grep -Fq '^destroy table inet nikki$' "$STATE/nft_applied" || fail "nft table was not replaced atomically (missing destroy prefix)"
grep -Fq 'table inet nikki {' "$STATE/nft_applied" || fail "rendered rules not passed to nft -f -"
grep -Fq '"br-lan"' "$STATE/nft_applied" || fail "rendered table lacks br-lan"
grep -Fq 'refreshed hijack table after lan became ready (br-lan)' "$STATE/logger" || fail "missing refresh log line"

# Case 2: set already contains device -> no utpl, no nft apply.
reset_state
run_hotplug MOCK_NFT_SET_ELEMS="br-lan"
[ -s "$STATE/utpl_calls" ] && fail "utpl must not run when lan_inbound_device already has br-lan"
[ -s "$STATE/nft_applied" ] && fail "nft must not be replaced when lan_inbound_device already has br-lan"

# Case 3: non-configured interface / non-ifup action -> untouched.
reset_state
run_hotplug INTERFACE=wan
[ -s "$STATE/utpl_calls" ] && fail "non-configured interface triggered utpl"
[ -s "$STATE/nft_applied" ] && fail "non-configured interface replaced nft table"
run_hotplug ACTION=ifdown
[ -s "$STATE/utpl_calls" ] && fail "ifdown triggered utpl"
run_hotplug MOCK_LAN_IFACES=""
[ -s "$STATE/utpl_calls" ] && fail "unset lan_inbound_interface triggered utpl"

# Case 4: Nikki not running or table missing -> untouched.
reset_state
run_hotplug MOCK_PID_FILE="$STATE/no-such-pid"
[ -s "$STATE/utpl_calls" ] && fail "missing pid file still refreshed hijack"
run_hotplug MOCK_NFT_TABLE_EXISTS=0
[ -s "$STATE/utpl_calls" ] && fail "missing inet nikki table still refreshed hijack"
kill "$SLEEPER_PID" 2>/dev/null || true
reset_state
run_hotplug
[ -s "$STATE/utpl_calls" ] && fail "dead Nikki pid still refreshed hijack"
wait "$SLEEPER_PID" 2>/dev/null || true

# Restore a live sleeper for the remaining cases.
sleep 600 &
SLEEPER_PID=$!
echo "$SLEEPER_PID" > "$STATE/pid"

# Case 5: utpl failure -> no nft replacement.
reset_state
run_hotplug MOCK_UTPL_RC=1
[ -s "$STATE/nft_applied" ] && fail "utpl failure must not replace the nft table"
[ -s "$STATE/logger" ] && fail "utpl failure must not log a refresh"

# Case 6: rendered rules do not contain the target device -> no nft replacement.
reset_state
run_hotplug MOCK_UTPL_OUT="$TMP/rules_no_device"
[ -s "$STATE/nft_applied" ] && fail "rules without br-lan must not replace the nft table"
reset_state
run_hotplug MOCK_UTPL_OUT="$TMP/rules_no_table"
[ -s "$STATE/nft_applied" ] && fail "render without table inet nikki { must not replace the nft table"

# Case 7: nft apply failure -> no success log.
reset_state
run_hotplug MOCK_NFT_APPLY_RC=1
grep -Fq 'refreshed hijack table' "$STATE/logger" && fail "failed nft apply must not log success"

# Case 8: multiple configured LAN interfaces -> only the one whose device is missing triggers a refresh.
reset_state
run_hotplug MOCK_LAN_IFACES="lan guest" INTERFACE=guest \
  MOCK_DEV_MAP="lan=br-lan guest=br-guest" MOCK_NFT_SET_ELEMS="br-lan" \
  MOCK_UTPL_OUT="$TMP/rules_guest"
grep -Fq '"br-guest"' "$STATE/nft_applied" || fail "guest ifup did not refresh table with br-guest"
grep -Fq 'refreshed hijack table after guest became ready (br-guest)' "$STATE/logger" || fail "missing guest refresh log"
reset_state
run_hotplug MOCK_LAN_IFACES="lan guest" INTERFACE=guest \
  MOCK_DEV_MAP="lan=br-lan guest=br-guest" MOCK_NFT_SET_ELEMS="br-lan br-guest"
[ -s "$STATE/nft_applied" ] && fail "guest ifup must not refresh when br-guest already present"

# Case 9: l3_device empty -> fall back to ubus device.
reset_state
run_hotplug MOCK_DEV_MAP="lan=/br-lan"
grep -Fq '"br-lan"' "$STATE/nft_applied" || fail "device fallback did not refresh hijack table"

# Case 10: missing ubus device -> no refresh, no utpl.
reset_state
run_hotplug MOCK_DEV_MAP=""
[ -s "$STATE/utpl_calls" ] && fail "missing ubus device still invoked utpl"
[ -s "$STATE/nft_applied" ] && fail "missing ubus device still replaced table"

printf 'PASS: 99-nikki-hijack-refresh refreshes missing LAN hijack set and is a no-op otherwise\n'
printf 'ALL Nikki hijack refresh tests passed\n'