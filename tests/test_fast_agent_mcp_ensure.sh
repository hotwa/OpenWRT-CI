#!/usr/bin/env bash
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENSURE="$ROOT_DIR/files/usr/sbin/fast-agent-mcp-ensure"
INIT="$ROOT_DIR/files/etc/init.d/fast-agent-mcp"
HOTPLUG="$ROOT_DIR/files/etc/hotplug.d/iface/99-fast-agent-mcp"
ENABLE="$ROOT_DIR/files/etc/uci-defaults/99-enable-fast-agent-mcp"
WORKFLOW="$ROOT_DIR/.github/workflows/WRT-CORE.yml"

for path in "$ENSURE" "$INIT" "$HOTPLUG" "$ENABLE"; do
	[ -x "$path" ] || { echo "missing executable $path" >&2; exit 1; }
	sh -n "$path"
done
grep -Fq 'START=99' "$INIT"
grep -Fq '/etc/init.d/fast-agent-mcp enable' "$ENABLE"
grep -Fq 'ACTION:-' "$HOTPLUG"
grep -Fq 'INTERFACE:-' "$HOTPLUG"
grep -Fq 'tool install -U --python 3.13 "$PACKAGE"' "$ENSURE"
grep -Fq 'UV_PYTHON_DOWNLOADS=never' "$ENSURE"
grep -Fq 'UV_TOOL_BIN_DIR' "$ENSURE"
for rel in usr/sbin/fast-agent-mcp-ensure etc/init.d/fast-agent-mcp etc/hotplug.d/iface/99-fast-agent-mcp etc/uci-defaults/99-enable-fast-agent-mcp; do
	grep -Fq "./files/$rel ./wrt/files/$rel" "$WORKFLOW" || { echo "WRT-CORE does not copy $rel" >&2; exit 1; }
done
grep -Fq 'UV_TOOL_BIN_DIR=%s/bin' "$ROOT_DIR/files/etc/init.d/data-runtime"
grep -Fq 'UV_TOOL_BIN_DIR' "$ROOT_DIR/files/etc/profile.d/21-uv-python.sh"
grep -Fq 'UV_TOOL_BIN_DIR' "$ROOT_DIR/files/etc/profile.d/99-data-runtime.sh"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin"
cat >"$TMP/bin/logger" <<'EOS'
#!/bin/sh
exit 0
EOS
cat >"$TMP/bin/ip" <<'EOS'
#!/bin/sh
[ "${FAKE_WAN_UP:-1}" = 1 ] || exit 1
printf 'default dev pppoe-wan\n'
EOS
cat >"$TMP/bin/uv" <<'EOS'
#!/bin/sh
printf '%s\n' "$*" >>"${FAKE_UV_LOG:?}"
printf 'UV_TOOL_DIR=%s UV_TOOL_BIN_DIR=%s UV_CACHE_DIR=%s UV_PYTHON_INSTALL_DIR=%s UV_PYTHON_DOWNLOADS=%s\n' \
  "${UV_TOOL_DIR-unset}" "${UV_TOOL_BIN_DIR-unset}" "${UV_CACHE_DIR-unset}" "${UV_PYTHON_INSTALL_DIR-unset}" "${UV_PYTHON_DOWNLOADS-unset}" >>"${FAKE_UV_ENV_LOG:?}"
if [ "${1:-}" = "tool" ] && [ "${2:-}" = "list" ]; then
  printf 'fast-agent-mcp v9.9.9\n'
  exit 0
fi
if [ "${1:-}" = "tool" ] && [ "${2:-}" = "install" ]; then
  [ "${FAKE_UV_FAIL:-0}" = 1 ] && exit 1
  mkdir -p "$UV_TOOL_BIN_DIR"
  printf '#!/bin/sh\n' >"$UV_TOOL_BIN_DIR/fast-agent-mcp"
  chmod +x "$UV_TOOL_BIN_DIR/fast-agent-mcp"
  exit 0
fi
exit 2
EOS
chmod 755 "$TMP/bin/logger" "$TMP/bin/ip" "$TMP/bin/uv"

CASE="$TMP/case"
mkdir -p "$CASE/data"
cat >"$CASE/runtime.env" <<EOF2
DATA_RUNTIME_STATE=persistent
DATA_RUNTIME_ROOT=$CASE/data
UV_TOOL_DIR=$CASE/data/uv/tools
UV_TOOL_BIN_DIR=$CASE/data/bin
UV_CACHE_DIR=$CASE/data/cache/uv
UV_PYTHON_INSTALL_DIR=$CASE/data/uv/python
EOF2
FAKE_UV_LOG="$CASE/uv.log" FAKE_UV_ENV_LOG="$CASE/uv.env.log"
export FAKE_UV_LOG FAKE_UV_ENV_LOG
run_ensure() {
	env PATH="$TMP/bin:$PATH" \
		FAST_AGENT_MCP_RUNTIME_ENV="${FAST_AGENT_MCP_RUNTIME_ENV:-$CASE/runtime.env}" \
		FAST_AGENT_MCP_LOCK_FILE="$CASE/run/ensure.lock" \
		FAST_AGENT_MCP_STATUS_FILE="$CASE/run/ensure.status" \
		FAST_AGENT_MCP_LOG_FILE="$CASE/run/ensure.log" \
		FAST_AGENT_MCP_UV_BIN="$TMP/bin/uv" \
		FAST_AGENT_MCP_MAX_ATTEMPTS=1 FAST_AGENT_MCP_SLEEP_SECONDS=0 \
		"$@"
}

run_ensure "$ENSURE"
grep -Fxq 'tool install -U --python 3.13 fast-agent-mcp' "$CASE/uv.log"
grep -Fq "UV_TOOL_BIN_DIR=$CASE/data/bin" "$CASE/uv.env.log"
grep -Fq 'UV_PYTHON_DOWNLOADS=never' "$CASE/uv.env.log"
test -x "$CASE/data/bin/fast-agent-mcp"
grep -Fxq 'last_result=success' "$CASE/run/ensure.status"
grep -Fxq 'last_version=v9.9.9' "$CASE/run/ensure.status"
grep -Eq '^last_success_epoch=[0-9]+$' "$CASE/run/ensure.status"

# A failed update must keep the previously installed tool visible and report failure.
: >"$CASE/uv.log"
if FAKE_UV_FAIL=1 run_ensure "$ENSURE"; then
	echo 'failed uv update unexpectedly succeeded' >&2; exit 1
fi
test -x "$CASE/data/bin/fast-agent-mcp"
grep -Fxq 'last_result=failed' "$CASE/run/ensure.status"

# Emergency storage must never install into RAM-backed directories.
: >"$CASE/uv.log"
cat >"$CASE/emergency.env" <<EOF2
DATA_RUNTIME_STATE=emergency
DATA_RUNTIME_ROOT=/tmp
EOF2
FAST_AGENT_MCP_RUNTIME_ENV="$CASE/emergency.env" run_ensure "$ENSURE"
[ ! -s "$CASE/uv.log" ]

# A path escaping DATA_RUNTIME_ROOT must be refused.
: >"$CASE/uv.log"
cat >"$CASE/escape.env" <<EOF2
DATA_RUNTIME_STATE=persistent
DATA_RUNTIME_ROOT=$CASE/data
UV_TOOL_DIR=/opt/uv/tools
UV_TOOL_BIN_DIR=$CASE/data/bin
UV_CACHE_DIR=$CASE/data/cache/uv
UV_PYTHON_INSTALL_DIR=$CASE/data/uv/python
EOF2
FAST_AGENT_MCP_RUNTIME_ENV="$CASE/escape.env" run_ensure "$ENSURE"
[ ! -s "$CASE/uv.log" ]

# No default route records deferred-wan without touching existing installs.
cat >"$CASE/nowan.env" <<EOF2
DATA_RUNTIME_STATE=persistent
DATA_RUNTIME_ROOT=$CASE/data
UV_TOOL_DIR=$CASE/data/uv/tools
UV_TOOL_BIN_DIR=$CASE/data/bin
UV_CACHE_DIR=$CASE/data/cache/uv
UV_PYTHON_INSTALL_DIR=$CASE/data/uv/python
EOF2
FAKE_WAN_UP=0 FAST_AGENT_MCP_RUNTIME_ENV="$CASE/nowan.env" run_ensure "$ENSURE"
grep -Fxq 'last_result=deferred-wan' "$CASE/run/ensure.status"

echo 'fast-agent-mcp ensure tests passed'
