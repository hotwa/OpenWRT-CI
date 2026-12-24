#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
hook="$root/files-container-runtime-test/etc/hotplug.d/iface/96-containerd-test"
init_script="$root/files-container-runtime-test/etc/init.d/containerd-test"
bridge_script="$root/files-container-runtime-test/usr/sbin/container-bridge-nft"

sh -n "$hook"
if command -v busybox >/dev/null 2>&1; then
  busybox sh -n "$hook"
fi

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

mkdir -p "$tmp/bin"

# Minimal OpenWrt-compatible jsonfilter shim for @['<service>'] queries.
cat > "$tmp/bin/jsonfilter" <<'PY'
#!/usr/bin/env python3
import json
import re
import sys

expr = ""
args = sys.argv[1:]
for i, arg in enumerate(args):
    if arg == "-e" and i + 1 < len(args):
        expr = args[i + 1]
        break

m = re.fullmatch(r"@\['([^']+)'\]", expr)
if not m:
    raise SystemExit(2)
key = m.group(1)
raw = sys.stdin.read()
if not raw.strip():
    raise SystemExit(1)
try:
    data = json.loads(raw)
except Exception:
    raise SystemExit(1)
if not isinstance(data, dict) or key not in data:
    raise SystemExit(1)
val = data[key]
print(json.dumps(val) if isinstance(val, (dict, list)) else val)
PY
chmod +x "$tmp/bin/jsonfilter"

cat > "$tmp/bin/logger" <<'SH'
#!/bin/sh
printf '%s\n' "$*" >> "$LOG_FILE"
SH
chmod +x "$tmp/bin/logger"

cat > "$tmp/containerd-test" <<'SH'
#!/bin/sh
case "$1" in
  enabled)
    exit "${MOCK_DISABLED:-0}"
    ;;
  info)
    case "${MOCK_PROCD_STATE:-registered}" in
      registered)
        printf '{"containerd-test":{"instances":{}}}\n'
        exit 0
        ;;
      unregistered)
        printf '{}\n'
        exit 0
        ;;
      malformed)
        printf '{broken-json\n'
        exit 0
        ;;
      error)
        exit 1
        ;;
      *)
        exit 2
        ;;
    esac
    ;;
  running)
    exit "${MOCK_INACTIVE:-1}"
    ;;
  start)
    printf 'start:%s:%s\n' "${ACTION:-}" "${INTERFACE:-}" >> "$CALLS"
    exit "${MOCK_START_RESULT:-0}"
    ;;
  *)
    exit 99
    ;;
esac
SH
chmod +x "$tmp/containerd-test"

export PATH="$tmp/bin:$PATH"
export CONTAINERD_TEST_SERVICE="$tmp/containerd-test"
export CALLS="$tmp/calls"
export LOG_FILE="$tmp/logs"

pass_count=0
assert_calls() {
  local expected="$1" desc="$2"
  local actual=0
  [ -f "$CALLS" ] && actual="$(wc -l < "$CALLS" | tr -d ' ')"
  if [ "$actual" != "$expected" ]; then
    echo "FAIL: $desc (expected calls=$expected, got $actual)" >&2
    exit 1
  fi
  echo "PASS: $desc"
  pass_count=$((pass_count + 1))
}

# 1. Unregistered service: LAN ifup must defer to S95
: > "$LOG_FILE"
ACTION=ifup INTERFACE=lan MOCK_PROCD_STATE=unregistered sh "$hook"
assert_calls 0 "1. unregistered service defers LAN ifup to S95"
grep -Fq "network event ifup/lan: deferring first start to S95" "$LOG_FILE"

# 2. Unregistered service: WAN ifup must defer to S95
ACTION=ifup INTERFACE=wan MOCK_PROCD_STATE=unregistered sh "$hook"
assert_calls 0 "2. unregistered service defers WAN ifup to S95"
grep -Fq "network event ifup/wan: deferring first start to S95" "$LOG_FILE"

# 3. Unregistered service: WireGuard ifup must defer to S95
ACTION=ifup INTERFACE=wg0 MOCK_PROCD_STATE=unregistered sh "$hook"
assert_calls 0 "3. unregistered service defers WireGuard ifup to S95"
grep -Fq "network event ifup/wg0: deferring first start to S95" "$LOG_FILE"

# 4. Normal S95 boot start_service entry executes directly
(
  # shellcheck source=/dev/null
  source "$init_script"
  events=""
  logger() { :; }
  data_mount_ready() { return 0; }
  cgroup_ready() { return 0; }
  runtime_binaries_ready() { return 0; }
  prepare_runtime_dirs() { return 0; }
  [() {
    if [[ "${1-}" == -x && "${2-}" == /usr/sbin/container-bridge-nft ]]; then
      return 0
    fi
    builtin [ "$@"
  }
  /usr/sbin/container-bridge-nft() { return 0; }
  procd_open_instance() { events+="open;"; }
  procd_set_param() { :; }
  procd_close_instance() { events+="close;"; }
  start_service
  [[ "$events" == "open;close;" ]]
)
echo "PASS: 4. normal S95 start_service entrypoint launches procd instance"
pass_count=$((pass_count + 1))

# 5. After formal S95 failure (registered in procd, inactive), ifup triggers retry
ACTION=ifup INTERFACE=wan MOCK_PROCD_STATE=registered MOCK_INACTIVE=1 sh "$hook"
assert_calls 1 "5. post-S95 failure allows subsequent ifup retry"

# 6. After formal S95 failure (registered in procd, inactive), ifupdate triggers retry
ACTION=ifupdate INTERFACE=wan MOCK_PROCD_STATE=registered MOCK_INACTIVE=1 sh "$hook"
assert_calls 2 "6. post-S95 failure allows subsequent ifupdate retry"

# 7. Running service must never be restarted on ifup/ifupdate
ACTION=ifup INTERFACE=wan MOCK_PROCD_STATE=registered MOCK_INACTIVE=0 sh "$hook"
ACTION=ifupdate INTERFACE=lan MOCK_PROCD_STATE=registered MOCK_INACTIVE=0 sh "$hook"
assert_calls 2 "7. running service is not restarted by ifup/ifupdate"

# 8. Disabled service must not start even when registered
ACTION=ifup INTERFACE=wan MOCK_PROCD_STATE=registered MOCK_DISABLED=1 sh "$hook"
assert_calls 2 "8. disabled service never starts on hotplug"

# 9. loopback event must be ignored
ACTION=ifup INTERFACE=loopback MOCK_PROCD_STATE=registered MOCK_INACTIVE=1 sh "$hook"
assert_calls 2 "9. loopback event is ignored"

# 10. ifdown / other actions must be ignored
for action in ifdown remove ''; do
  ACTION="$action" INTERFACE=wan MOCK_PROCD_STATE=registered MOCK_INACTIVE=1 sh "$hook"
done
assert_calls 2 "10. ifdown/remove/empty events are ignored"

# 11. procd query failure / malformed output must fail closed without blind startup
ACTION=ifup INTERFACE=wan MOCK_PROCD_STATE=error MOCK_INACTIVE=1 sh "$hook"
ACTION=ifup INTERFACE=wan MOCK_PROCD_STATE=malformed MOCK_INACTIVE=1 sh "$hook"
assert_calls 2 "11. procd info query error/malformed JSON does not blindly start containerd"

# 12. Unmounted /data remains protected during registered hotplug retry
cat > "$tmp/unmounted-mounts" <<'MOUNTS'
tmpfs /data tmpfs rw,nosuid,nodev 0 0
MOUNTS
cat > "$tmp/containerd-test-unmounted" <<SH
#!/bin/sh
case "\$1" in
  enabled) exit 0 ;;
  info) printf '{"containerd-test-unmounted":{"instances":{}}}\n'; exit 0 ;;
  running) exit 1 ;;
  start)
    CONTAINER_BRIDGE_NFT_PROC_MOUNTS="$tmp/unmounted-mounts" sh "$bridge_script" enable >/dev/null 2>&1
    ;;
  *) exit 99 ;;
esac
SH
chmod +x "$tmp/containerd-test-unmounted"
if CONTAINERD_TEST_SERVICE="$tmp/containerd-test-unmounted" ACTION=ifup INTERFACE=wan sh "$hook"; then
  echo "FAIL: 12. unmounted /data must still reject bridge/runtime enablement" >&2
  exit 1
fi
echo "PASS: 12. unmounted /data protection remains active during hotplug retry"
pass_count=$((pass_count + 1))

if ACTION=ifup INTERFACE=wan MOCK_PROCD_STATE=registered MOCK_INACTIVE=1 MOCK_START_RESULT=1 sh "$hook"; then
  echo "FAIL: failed readiness must not be hidden" >&2
  exit 1
fi

! grep -Eq 'compose|restart' <(grep -v '^#' "$hook")
echo "PASS: all $pass_count containerd hotplug startup-order checks passed"
