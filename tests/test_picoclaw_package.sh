#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PKG="$ROOT_DIR/package/picoclaw"

grep -qx 'PKG_VERSION:=0.3.1' "$PKG/Makefile"
grep -qx 'PKG_SOURCE_VERSION:=2cf030d2fd3b871d7ec17e3be34c24688aac76da' "$PKG/Makefile"
grep -qx 'PKG_HASH:=e78ab0de05d000698ff8b32458e71cb3134e52e9eaf540e3323a72e9914de060' "$PKG/Makefile"
grep -qx 'PKGARCH:=aarch64_cortex-a53' "$PKG/Makefile"
grep -qx 'RSTRIP:=:' "$PKG/Makefile"
grep -qx 'define Build/Prepare' "$PKG/Makefile"
! grep -q 'picoclaw-launcher.*$(1)' "$PKG/Makefile"
grep -q 'keep.d/picoclaw' "$PKG/Makefile"
grep -q 'picoclaw-magpie-sync' "$PKG/Makefile"
grep -q '26-picoclaw.sh' "$PKG/Makefile"
grep -q "option auto_magpie_sync '1'" "$PKG/files/etc/config/picoclaw"

for f in \
  "$PKG/files/etc/init.d/picoclaw" \
  "$PKG/files/etc/profile.d/26-picoclaw.sh" \
  "$PKG/files/usr/libexec/picoclaw-prepare" \
  "$PKG/files/usr/libexec/picoclaw-magpie-sync" \
  "$PKG/files/usr/libexec/picoclaw-chat-worker"; do
  sh -n "$f"
done

jq -e '
  (.model_list | length) == 0 and
  .gateway.host == "127.0.0.1" and
  .agents.defaults.model_name == "" and
  .agents.defaults.restrict_to_workspace == true and
  .tools.filter_sensitive_data == true and
  .tools.web.enabled == false and
  .tools.cron.enabled == false and
  .tools.cron.allow_command == false and
  .tools.exec.enabled == false and
  .tools.skills.enabled == false and
  .tools.install_skill.enabled == false and
  .tools.web_fetch.enabled == false and
  .tools.spawn.enabled == false and
  .tools.subagent.enabled == false
' "$PKG/files/usr/share/picoclaw/config.template.json" >/dev/null

# Confirm init fails closed on missing model_list, runs optional magpie sync, and enforces 127.0.0.1
grep -q 'has_provider=' "$PKG/files/etc/init.d/picoclaw"
grep -q 'picoclaw-magpie-sync' "$PKG/files/etc/init.d/picoclaw"
grep -q 'openwrt-mcp-bootstrap' "$PKG/files/etc/init.d/picoclaw"
grep -q 'picoclaw-config.lock' "$PKG/files/usr/libexec/picoclaw-magpie-sync"
grep -q 'forcing 127.0.0.1' "$PKG/files/etc/init.d/picoclaw"
grep -q 'procd_set_param user picoclaw' "$PKG/files/etc/init.d/picoclaw"
grep -q 'procd_set_param group picoclaw' "$PKG/files/etc/init.d/picoclaw"
! grep -q '\-E\|--allow-empty' "$PKG/files/etc/init.d/picoclaw"
! grep -q 'find .* -delete' "$PKG/files/usr/libexec/picoclaw-chat-worker"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# Non-root CI runners cannot chown to uid/gid 65530; shim chown in tests only
# while still recording every requested ownership change for verification.
TEST_PATH="$PATH"
if [ "$(id -u)" -ne 0 ]; then
  mkdir -p "$TMP/bin"
  cat <<'MOCK' > "$TMP/bin/chown"
#!/bin/sh
printf '%s\n' "$*" >> "${CHOWN_LOG:?}"
exit 0
MOCK
  chmod +x "$TMP/bin/chown"
  export CHOWN_LOG="$TMP/chown.log"
  TEST_PATH="$TMP/bin:$PATH"
fi

# 1) Unmounted /data must fail and never write overlay or create /root/.picoclaw
: > "$TMP/mounts.empty"
if PATH="$TEST_PATH" PICOCLAW_DATA_ROOT="$TMP/data" \
   PICOCLAW_ROOT_HOME="$TMP/root" \
   PICOCLAW_PROC_MOUNTS="$TMP/mounts.empty" \
   PICOCLAW_ETC_DIR="$TMP/etc" \
   PICOCLAW_TEMPLATE="$PKG/files/usr/share/picoclaw/config.template.json" \
   PICOCLAW_MOUNT_WAIT=0 \
   "$PKG/files/usr/libexec/picoclaw-prepare" >/dev/null 2>&1; then
  echo "FAIL: picoclaw-prepare succeeded without mounted /data" >&2
  exit 1
fi
[ ! -e "$TMP/data/agents/picoclaw/config/config.json" ]
[ ! -e "$TMP/root/.picoclaw" ]

# 2) Mounted /data initializes once with uid/gid 65530, creates compat symlink, preserves config, tightens .security.yml
printf '/dev/mmcblk0p5 %s ext4 rw,relatime 0 0\n' "$TMP/data" > "$TMP/mounts.ok"
PATH="$TEST_PATH" PICOCLAW_DATA_ROOT="$TMP/data" \
  PICOCLAW_ROOT_HOME="$TMP/root" \
  PICOCLAW_PROC_MOUNTS="$TMP/mounts.ok" \
  PICOCLAW_ETC_DIR="$TMP/etc" \
  PICOCLAW_TEMPLATE="$PKG/files/usr/share/picoclaw/config.template.json" \
  PICOCLAW_MOUNT_WAIT=0 \
  "$PKG/files/usr/libexec/picoclaw-prepare"

if [ "$(id -u)" -ne 0 ]; then
  grep -q '^65530:65530 ' "$CHOWN_LOG"
fi
grep -qx 'picoclaw:x:65530:' "$TMP/etc/group"
grep -q '^picoclaw:x:65530:65530:' "$TMP/etc/passwd"
[ -L "$TMP/root/.picoclaw" ]
[ "$(readlink "$TMP/root/.picoclaw")" = "$TMP/data/agents/picoclaw" ]
[ "$(stat -c '%a' "$TMP/data/agents/picoclaw/config/config.json")" = "600" ]
[ "$(stat -c '%a' "$TMP/data/agents/picoclaw/state/chat")" = "700" ]
jq -e '.agents.defaults.workspace == "'"$TMP"'/data/agents/picoclaw/workspace"' \
  "$TMP/data/agents/picoclaw/config/config.json" >/dev/null

# Modify config and add loose .security.yml; re-run must keep content and tighten mode
printf '{"custom_keep":true,"agents":{"defaults":{"model_name":""}},"model_list":[]}\n' > "$TMP/data/agents/picoclaw/config/config.json"
printf 'model_list: {}\n' > "$TMP/data/agents/picoclaw/config/.security.yml"
chmod 0644 "$TMP/data/agents/picoclaw/config/.security.yml"
PATH="$TEST_PATH" PICOCLAW_DATA_ROOT="$TMP/data" \
  PICOCLAW_ROOT_HOME="$TMP/root" \
  PICOCLAW_PROC_MOUNTS="$TMP/mounts.ok" \
  PICOCLAW_ETC_DIR="$TMP/etc" \
  PICOCLAW_TEMPLATE="$PKG/files/usr/share/picoclaw/config.template.json" \
  PICOCLAW_MOUNT_WAIT=0 \
  "$PKG/files/usr/libexec/picoclaw-prepare"
grep -q '"custom_keep":true' "$TMP/data/agents/picoclaw/config/config.json"
[ "$(stat -c '%a' "$TMP/data/agents/picoclaw/config/.security.yml")" = "600" ]
[ "$(grep -c '^picoclaw:' "$TMP/etc/passwd")" -eq 1 ]

# Real directory at /root/.picoclaw must be preserved untouched
mkdir -p "$TMP/root-real/.picoclaw"
printf 'keep' > "$TMP/root-real/.picoclaw/marker"
PATH="$TEST_PATH" PICOCLAW_DATA_ROOT="$TMP/data" \
  PICOCLAW_ROOT_HOME="$TMP/root-real" \
  PICOCLAW_PROC_MOUNTS="$TMP/mounts.ok" \
  PICOCLAW_ETC_DIR="$TMP/etc" \
  PICOCLAW_TEMPLATE="$PKG/files/usr/share/picoclaw/config.template.json" \
  PICOCLAW_MOUNT_WAIT=0 \
  "$PKG/files/usr/libexec/picoclaw-prepare" >/dev/null 2>&1
[ ! -L "$TMP/root-real/.picoclaw" ]
[ "$(cat "$TMP/root-real/.picoclaw/marker")" = "keep" ]

# 3) Symlinked home must be refused
ln -s "$TMP/elsewhere" "$TMP/data/agents/symlink-pico"
if PATH="$TEST_PATH" PICOCLAW_DATA_ROOT="$TMP/data" \
   PICOCLAW_ROOT_HOME="$TMP/root" \
   PICOCLAW_HOME="$TMP/data/agents/symlink-pico" \
   PICOCLAW_PROC_MOUNTS="$TMP/mounts.ok" \
   PICOCLAW_ETC_DIR="$TMP/etc" \
   PICOCLAW_TEMPLATE="$PKG/files/usr/share/picoclaw/config.template.json" \
   PICOCLAW_MOUNT_WAIT=0 \
   "$PKG/files/usr/libexec/picoclaw-prepare" >/dev/null 2>&1; then
  echo "FAIL: picoclaw-prepare allowed symlinked home" >&2
  exit 1
fi

# 4) Magpie sync: refuses non-loopback URL, adds missing models with placeholder key, sets default only when empty
if PATH="$TEST_PATH" PICOCLAW_DATA_ROOT="$TMP/data" \
   PICOCLAW_PROC_MOUNTS="$TMP/mounts.ok" \
   PICOCLAW_MAGPIE_URL="http://192.168.1.2:3425/v1" \
   "$PKG/files/usr/libexec/picoclaw-magpie-sync" >/dev/null 2>&1; then
  echo "FAIL: picoclaw-magpie-sync accepted non-loopback URL" >&2
  exit 1
fi

cat <<'MOCK' > "$TMP/mock-curl"
#!/bin/sh
printf '{"data":[{"id":"group/automodel"},{"id":"auto/gpt-6.2-sol"}]}\n'
MOCK
cat <<'MOCK' > "$TMP/mock-pico-sync"
#!/usr/bin/env bash
set -euo pipefail
[ "$1" = "--no-color" ] && shift
if [ "$1" = "model" ] && [ "${2:-}" = "add" ]; then
  echo "ADD:$*" >> "${SYNC_LOG:?}"
  b="" k="" m="" n=""
  shift 2
  while [ $# -gt 0 ]; do
    case "$1" in
      -b) b="$2"; shift 2 ;;
      -k) k="$2"; shift 2 ;;
      -m) m="$2"; shift 2 ;;
      -n) n="$2"; shift 2 ;;
      *) shift ;;
    esac
  done
  [ "$k" = "local-no-key" ] || exit 1
  jq --arg m "$m" --arg n "$n" --arg b "$b" '.model_list += [{"model_name":$n,"model":$m,"api_base":$b}]' "$PICOCLAW_CONFIG" > "$PICOCLAW_CONFIG.tmp"
  mv "$PICOCLAW_CONFIG.tmp" "$PICOCLAW_CONFIG"
elif [ "$1" = "model" ] && [ $# -eq 2 ]; then
  echo "DEFAULT:$2" >> "${SYNC_LOG:?}"
  jq --arg d "$2" '.agents.defaults.model_name = $d' "$PICOCLAW_CONFIG" > "$PICOCLAW_CONFIG.tmp"
  mv "$PICOCLAW_CONFIG.tmp" "$PICOCLAW_CONFIG"
fi
MOCK
chmod +x "$TMP/mock-curl" "$TMP/mock-pico-sync"
export SYNC_LOG="$TMP/sync.log"
: > "$SYNC_LOG"
mkdir -p "$TMP/pico-cfg.lock"
printf "999999\n" > "$TMP/pico-cfg.lock/pid"
PATH="$TEST_PATH" PICOCLAW_DATA_ROOT="$TMP/data" \
  PICOCLAW_PROC_MOUNTS="$TMP/mounts.ok" \
  PICOCLAW_ETC_DIR="$TMP/etc" \
  PICOCLAW_HOME="$TMP/data/agents/picoclaw" \
  PICOCLAW_CONFIG="$TMP/data/agents/picoclaw/config/config.json" \
  PICOCLAW_BIN="$TMP/mock-pico-sync" \
  PICOCLAW_CURL_BIN="$TMP/mock-curl" \
  PICOCLAW_CONFIG_LOCK="$TMP/pico-cfg.lock" \
  PICOCLAW_MAGPIE_URL="http://127.0.0.1:3425/v1" \
  "$PKG/files/usr/libexec/picoclaw-magpie-sync"
grep -q 'magpie-automodel' "$TMP/data/agents/picoclaw/config/config.json"
grep -q 'auto/gpt-6.2-sol' "$TMP/data/agents/picoclaw/config/config.json"
grep -q 'DEFAULT:magpie-automodel' "$SYNC_LOG"
[ "$(jq -r '.agents.defaults.model_name' "$TMP/data/agents/picoclaw/config/config.json")" = "magpie-automodel" ]
[ "$(stat -c '%a' "$TMP/data/agents/picoclaw/config/config.json")" = "600" ]
# Re-run must be idempotent (0 new models added)
: > "$SYNC_LOG"
PATH="$TEST_PATH" PICOCLAW_DATA_ROOT="$TMP/data" \
  PICOCLAW_PROC_MOUNTS="$TMP/mounts.ok" \
  PICOCLAW_ETC_DIR="$TMP/etc" \
  PICOCLAW_HOME="$TMP/data/agents/picoclaw" \
  PICOCLAW_CONFIG="$TMP/data/agents/picoclaw/config/config.json" \
  PICOCLAW_BIN="$TMP/mock-pico-sync" \
  PICOCLAW_CURL_BIN="$TMP/mock-curl" \
  PICOCLAW_CONFIG_LOCK="$TMP/pico-cfg.lock" \
  PICOCLAW_MAGPIE_URL="http://127.0.0.1:3425/v1" \
  "$PKG/files/usr/libexec/picoclaw-magpie-sync"
[ ! -s "$SYNC_LOG" ]

# 5) Chat worker processes request cleanly without shell eval
cat <<'MOCK' > "$TMP/mock-picoclaw"
#!/bin/sh
printf 'mock-reply:%s\n' "$3"
MOCK
chmod +x "$TMP/mock-picoclaw"
SPOOL="$TMP/data/agents/picoclaw/state/chat"
printf 'hello $(id)' > "$SPOOL/req_1001_42.msg"
PICOCLAW_HOME="$TMP/data/agents/picoclaw" \
  PICOCLAW_CHAT_SPOOL="$SPOOL" \
  PICOCLAW_BIN="$TMP/mock-picoclaw" \
  PICOCLAW_CHAT_TIMEOUT=5 \
  "$PKG/files/usr/libexec/picoclaw-chat-worker" --once
[ "$(cat "$SPOOL/status_1001_42")" = "done" ]
[ "$(cat "$SPOOL/result_1001_42")" = 'mock-reply:hello $(id)' ]
[ "$(stat -c '%a' "$SPOOL/result_1001_42")" = "600" ]
[ ! -e "$SPOOL/run_1001_42.msg" ]

# 6) Optional QEMU fail-closed check when extracted binary is present
if command -v qemu-aarch64-static >/dev/null 2>&1 && [ -x /tmp/pico-upstream/dl/extract/picoclaw ]; then
  mkdir -p "$TMP/q/config" "$TMP/q/workspace"
  sed "s|/data/agents/picoclaw|$TMP/q|g" "$PKG/files/usr/share/picoclaw/config.template.json" > "$TMP/q/config/config.json"
  set +e
  out="$(timeout 10 env PICOCLAW_HOME="$TMP/q" PICOCLAW_CONFIG="$TMP/q/config/config.json" \
    qemu-aarch64-static /tmp/pico-upstream/dl/extract/picoclaw gateway --host 127.0.0.1 2>&1)"
  rc=$?
  set -e
  [ "$rc" -ne 0 ]
  echo "$out" | grep -q 'no providers configured'
fi

echo "PASS: test_picoclaw_package.sh"
