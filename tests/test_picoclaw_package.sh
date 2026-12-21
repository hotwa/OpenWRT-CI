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

for f in \
  "$PKG/files/etc/init.d/picoclaw" \
  "$PKG/files/usr/libexec/picoclaw-prepare" \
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

# Confirm init fails closed on missing model_list and enforces 127.0.0.1
grep -q 'has_provider=' "$PKG/files/etc/init.d/picoclaw"
grep -q 'forcing 127.0.0.1' "$PKG/files/etc/init.d/picoclaw"
grep -q 'procd_set_param user picoclaw' "$PKG/files/etc/init.d/picoclaw"
grep -q 'procd_set_param group picoclaw' "$PKG/files/etc/init.d/picoclaw"
! grep -q '\-E\|--allow-empty' "$PKG/files/etc/init.d/picoclaw"
! grep -q 'find .* -delete' "$PKG/files/usr/libexec/picoclaw-chat-worker"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# Non-root CI runners cannot chown to uid/gid 65532; shim chown in tests only
# while still recording every requested ownership change for verification.
TEST_PATH="$PATH"
if [ "$(id -u)" -ne 0 ]; then
  mkdir -p "$TMP/bin"
  cat <<'MOCK' > "$TMP/bin/chown"
#!/bin/sh
printf '%s
' "$*" >> "${CHOWN_LOG:?}"
exit 0
MOCK
  chmod +x "$TMP/bin/chown"
  export CHOWN_LOG="$TMP/chown.log"
  TEST_PATH="$TMP/bin:$PATH"
fi

# 1) Unmounted /data must fail and never write overlay
: > "$TMP/mounts.empty"
if PICOCLAW_DATA_ROOT="$TMP/data" \
   PICOCLAW_PROC_MOUNTS="$TMP/mounts.empty" \
   PICOCLAW_ETC_DIR="$TMP/etc" \
   PICOCLAW_TEMPLATE="$PKG/files/usr/share/picoclaw/config.template.json" \
   PICOCLAW_MOUNT_WAIT=0 \
   "$PKG/files/usr/libexec/picoclaw-prepare" >/dev/null 2>&1; then
  echo "FAIL: picoclaw-prepare succeeded without mounted /data" >&2
  exit 1
fi
[ ! -e "$TMP/data/agents/picoclaw/config/config.json" ]

# 2) Mounted /data initializes once, idempotently, preserves existing config, tightens .security.yml
printf '/dev/mmcblk0p5 %s ext4 rw,relatime 0 0\n' "$TMP/data" > "$TMP/mounts.ok"
PATH="$TEST_PATH" PICOCLAW_DATA_ROOT="$TMP/data" \
  PICOCLAW_PROC_MOUNTS="$TMP/mounts.ok" \
  PICOCLAW_ETC_DIR="$TMP/etc" \
  PICOCLAW_TEMPLATE="$PKG/files/usr/share/picoclaw/config.template.json" \
  PICOCLAW_MOUNT_WAIT=0 \
  "$PKG/files/usr/libexec/picoclaw-prepare"

if [ "$(id -u)" -ne 0 ]; then
  grep -q '^65532:65532 ' "$CHOWN_LOG"
fi
grep -qx 'picoclaw:x:65532:' "$TMP/etc/group"
grep -q '^picoclaw:x:65532:65532:' "$TMP/etc/passwd"
[ "$(stat -c '%a' "$TMP/data/agents/picoclaw/config/config.json")" = "600" ]
[ "$(stat -c '%a' "$TMP/data/agents/picoclaw/state/chat")" = "700" ]
jq -e '.agents.defaults.workspace == "'"$TMP"'/data/agents/picoclaw/workspace"' \
  "$TMP/data/agents/picoclaw/config/config.json" >/dev/null

# Modify config and add loose .security.yml; re-run must keep content and tighten mode
printf '{"custom_keep":true}\n' > "$TMP/data/agents/picoclaw/config/config.json"
printf 'model_list: {}\n' > "$TMP/data/agents/picoclaw/config/.security.yml"
chmod 0644 "$TMP/data/agents/picoclaw/config/.security.yml"
PATH="$TEST_PATH" PICOCLAW_DATA_ROOT="$TMP/data" \
  PICOCLAW_PROC_MOUNTS="$TMP/mounts.ok" \
  PICOCLAW_ETC_DIR="$TMP/etc" \
  PICOCLAW_TEMPLATE="$PKG/files/usr/share/picoclaw/config.template.json" \
  PICOCLAW_MOUNT_WAIT=0 \
  "$PKG/files/usr/libexec/picoclaw-prepare"
grep -q '"custom_keep":true' "$TMP/data/agents/picoclaw/config/config.json"
[ "$(stat -c '%a' "$TMP/data/agents/picoclaw/config/.security.yml")" = "600" ]
[ "$(grep -c '^picoclaw:' "$TMP/etc/passwd")" -eq 1 ]

# 3) Symlinked home must be refused
ln -s "$TMP/elsewhere" "$TMP/data/agents/symlink-pico"
if PICOCLAW_DATA_ROOT="$TMP/data" \
   PICOCLAW_HOME="$TMP/data/agents/symlink-pico" \
   PICOCLAW_PROC_MOUNTS="$TMP/mounts.ok" \
   PICOCLAW_ETC_DIR="$TMP/etc" \
   PICOCLAW_TEMPLATE="$PKG/files/usr/share/picoclaw/config.template.json" \
   PICOCLAW_MOUNT_WAIT=0 \
   "$PKG/files/usr/libexec/picoclaw-prepare" >/dev/null 2>&1; then
  echo "FAIL: picoclaw-prepare allowed symlinked home" >&2
  exit 1
fi

# 4) Chat worker processes request cleanly without shell eval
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

# 5) Optional QEMU fail-closed check when extracted binary is present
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
