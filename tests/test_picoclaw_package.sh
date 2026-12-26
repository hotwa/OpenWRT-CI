#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PKG="$ROOT_DIR/package/picoclaw"

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

grep -Eq '^PKG_VERSION:=[0-9]+[.][0-9]+[.][0-9]+$' "$PKG/Makefile"
grep -Eq '^PKG_SOURCE_VERSION:=[0-9a-f]{40}$' "$PKG/Makefile"
grep -Eq '^PKG_HASH:=[0-9a-f]{64}$' "$PKG/Makefile"
grep -Fxq 'PKG_SOURCE:=$(PKG_SOURCE_VERSION).tar.gz' "$PKG/Makefile"
grep -Fxq 'PKG_SOURCE_URL:=https://github.com/sipeed/picoclaw/archive' "$PKG/Makefile"
grep -Fq 'CGO_ENABLED=0 GOOS=linux GOARCH=arm64' "$PKG/Makefile"
grep -Fq 'go build -mod=readonly' "$PKG/Makefile"
grep -Fq '+	defer agentLoop.WaitForSummaries()' "$PKG/patches/010-wait-for-cli-summaries.patch"
grep -Fq 'PICOCLAW_CHAT_TIMEOUT:-255' "$PKG/files/usr/libexec/picoclaw-chat-worker"
grep -qx 'PKGARCH:=aarch64_cortex-a53' "$PKG/Makefile"
grep -qx 'RSTRIP:=:' "$PKG/Makefile"
! grep -q 'picoclaw-launcher.*$(1)' "$PKG/Makefile"
grep -q 'keep.d/picoclaw' "$PKG/Makefile"
grep -qx '/etc/config/picoclaw' "$PKG/files/lib/upgrade/keep.d/picoclaw"
! grep -q '^/data/' "$PKG/files/lib/upgrade/keep.d/picoclaw" || fail 'separate eMMC agent state must not enter sysupgrade archives'
grep -q 'picoclaw-magpie-sync' "$PKG/Makefile"
grep -q '99-picoclaw-magpie-cron' "$PKG/Makefile"
grep -q '26-picoclaw.sh' "$PKG/Makefile"
grep -q 'workspace/AGENTS.md' "$PKG/Makefile"
grep -q 'max_concurrency: 1' "$PKG/files/usr/share/picoclaw/workspace/AGENTS.md"
for marker in command-code opencode omp 14.37s 144.7 28.13s 504.0 36.28s 278.2; do
  grep -Fq "$marker" "$PKG/files/usr/share/picoclaw/workspace/AGENTS.md" || fail "AGENTS.md missing $marker"
done
grep -q "option auto_magpie_sync '1'" "$PKG/files/etc/config/picoclaw"
grep -q "option magpie_container 'magpie'" "$PKG/files/etc/config/picoclaw"
grep -q "option magpie_wait_seconds '30'" "$PKG/files/etc/config/picoclaw"
grep -q "option magpie_default_model 'group/automodel'" "$PKG/files/etc/config/picoclaw"

for f in \
  "$PKG/files/etc/init.d/picoclaw" \
  "$PKG/files/etc/uci-defaults/99-picoclaw-magpie-cron" \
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

# Confirm init fails closed on missing model_list, runs fail-closed magpie sync,
# enforces 127.0.0.1, and orders Magpie startup before PicoClaw.
grep -q 'has_provider=' "$PKG/files/etc/init.d/picoclaw"
grep -q 'picoclaw-magpie-sync' "$PKG/files/etc/init.d/picoclaw"
grep -q 'PICOCLAW_MAGPIE_CONTAINER' "$PKG/files/etc/init.d/picoclaw"
grep -q 'PICOCLAW_MAGPIE_WAIT_SECONDS' "$PKG/files/etc/init.d/picoclaw"
grep -q 'Magpie container/model sync failed; fail-closed' "$PKG/files/etc/init.d/picoclaw"
! grep -Eq 'picoclaw-magpie-sync.*\|\|[[:space:]]*true' "$PKG/files/etc/init.d/picoclaw" || fail 'init swallowed magpie sync failure'
grep -q '^START=99$' "$PKG/files/etc/init.d/picoclaw"
grep -q '^START=95$' "$ROOT_DIR/files-container-runtime-test/etc/init.d/containerd-test"
[ "$(sed -n 's/^START=//p' "$ROOT_DIR/files-container-runtime-test/etc/init.d/containerd-test")" -lt \
  "$(sed -n 's/^START=//p' "$PKG/files/etc/init.d/picoclaw")" ] || fail 'containerd-test must start before picoclaw'
grep -q 'openwrt-mcp-bootstrap' "$PKG/files/etc/init.d/picoclaw"
grep -q 'picoclaw-config.lock' "$PKG/files/usr/libexec/picoclaw-magpie-sync"
grep -q 'nerdctl' "$PKG/files/usr/libexec/picoclaw-magpie-sync"
grep -q 'group/automodel' "$PKG/files/usr/libexec/picoclaw-magpie-sync"
grep -qx 'export PICOCLAW_HOME="\$HOME_DIR"' "$PKG/files/usr/libexec/picoclaw-magpie-sync"
grep -qx 'export PICOCLAW_CONFIG="\$CONF_FILE"' "$PKG/files/usr/libexec/picoclaw-magpie-sync"
grep -q 'forcing 127.0.0.1' "$PKG/files/etc/init.d/picoclaw"
grep -q 'procd_set_param user picoclaw' "$PKG/files/etc/init.d/picoclaw"
grep -q 'procd_set_param group picoclaw' "$PKG/files/etc/init.d/picoclaw"
! grep -q '\-E\|--allow-empty' "$PKG/files/etc/init.d/picoclaw"
! grep -q 'find .* -delete' "$PKG/files/usr/libexec/picoclaw-chat-worker"
grep -q '99-picoclaw-magpie-cron' "$PKG/files/etc/uci-defaults/99-picoclaw-magpie-cron" || true
grep -q '#picoclaw-magpie-sync' "$PKG/files/etc/uci-defaults/99-picoclaw-magpie-cron"
grep -q '\*/5 \* \* \* \*' "$PKG/files/etc/uci-defaults/99-picoclaw-magpie-cron"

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
  PICOCLAW_AGENTS_TEMPLATE="$PKG/files/usr/share/picoclaw/workspace/AGENTS.md" \
   PICOCLAW_MOUNT_WAIT=0 \
   "$PKG/files/usr/libexec/picoclaw-prepare" >/dev/null 2>&1; then
  fail 'picoclaw-prepare succeeded without mounted /data'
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
  PICOCLAW_AGENTS_TEMPLATE="$PKG/files/usr/share/picoclaw/workspace/AGENTS.md" \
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
[ -f "$TMP/data/agents/picoclaw/workspace/AGENTS.md" ]
[ "$(stat -c '%a' "$TMP/data/agents/picoclaw/workspace/AGENTS.md")" = "600" ]
grep -q 'max_concurrency: 1' "$TMP/data/agents/picoclaw/workspace/AGENTS.md"
printf 'custom-agent-note\n' >> "$TMP/data/agents/picoclaw/workspace/AGENTS.md"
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
  PICOCLAW_AGENTS_TEMPLATE="$PKG/files/usr/share/picoclaw/workspace/AGENTS.md" \
  PICOCLAW_MOUNT_WAIT=0 \
  "$PKG/files/usr/libexec/picoclaw-prepare"
grep -q '"custom_keep":true' "$TMP/data/agents/picoclaw/config/config.json"
grep -q 'custom-agent-note' "$TMP/data/agents/picoclaw/workspace/AGENTS.md"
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
  PICOCLAW_AGENTS_TEMPLATE="$PKG/files/usr/share/picoclaw/workspace/AGENTS.md" \
  PICOCLAW_MOUNT_WAIT=0 \
  "$PKG/files/usr/libexec/picoclaw-prepare" >/dev/null 2>&1
[ ! -L "$TMP/root-real/.picoclaw" ]
[ "$(cat "$TMP/root-real/.picoclaw/marker")" = "keep" ]

# 2b) Legacy uid/gid 65532 account (kept by sysupgrade -c) is migrated to 65530 and re-owned
mkdir -p "$TMP/etc-legacy"
printf 'root:x:0:0:root:/root:/bin/ash\npicoclaw:x:65532:65532:picoclaw:/data/agents/picoclaw:/bin/false\n' > "$TMP/etc-legacy/passwd"
printf 'root:x:0:\npicoclaw:x:65532:\n' > "$TMP/etc-legacy/group"
printf '/dev/mmcblk0p5 %s ext4 rw,relatime 0 0\n' "$TMP/data-legacy" > "$TMP/mounts.legacy"
mkdir -p "$TMP/data-legacy/agents/picoclaw/workspace"
printf 'old' > "$TMP/data-legacy/agents/picoclaw/workspace/old-file"
: > "${CHOWN_LOG:-/dev/null}"
PATH="$TEST_PATH" PICOCLAW_DATA_ROOT="$TMP/data-legacy" \
  PICOCLAW_ROOT_HOME="$TMP/root-legacy" \
  PICOCLAW_PROC_MOUNTS="$TMP/mounts.legacy" \
  PICOCLAW_ETC_DIR="$TMP/etc-legacy" \
  PICOCLAW_TEMPLATE="$PKG/files/usr/share/picoclaw/config.template.json" \
  PICOCLAW_AGENTS_TEMPLATE="$PKG/files/usr/share/picoclaw/workspace/AGENTS.md" \
  PICOCLAW_MOUNT_WAIT=0 \
  "$PKG/files/usr/libexec/picoclaw-prepare"
grep -qx 'picoclaw:x:65530:65530:picoclaw:/data/agents/picoclaw:/bin/false' "$TMP/etc-legacy/passwd"
grep -qx 'picoclaw:x:65530:' "$TMP/etc-legacy/group"
[ "$(grep -c '^picoclaw:' "$TMP/etc-legacy/passwd")" -eq 1 ]
if [ "$(id -u)" -eq 0 ]; then
  [ "$(stat -c '%u:%g' "$TMP/data-legacy/agents/picoclaw/workspace/old-file")" = "65530:65530" ]
else
  grep -qx -- "-R 65530:65530 $TMP/data-legacy/agents/picoclaw" "$CHOWN_LOG"
fi
# Second run must be a no-op (no second -R chown) and keep a single account entry.
: > "${CHOWN_LOG:-/dev/null}"
PATH="$TEST_PATH" PICOCLAW_DATA_ROOT="$TMP/data-legacy" \
  PICOCLAW_ROOT_HOME="$TMP/root-legacy" \
  PICOCLAW_PROC_MOUNTS="$TMP/mounts.legacy" \
  PICOCLAW_ETC_DIR="$TMP/etc-legacy" \
  PICOCLAW_TEMPLATE="$PKG/files/usr/share/picoclaw/config.template.json" \
  PICOCLAW_AGENTS_TEMPLATE="$PKG/files/usr/share/picoclaw/workspace/AGENTS.md" \
  PICOCLAW_MOUNT_WAIT=0 \
  "$PKG/files/usr/libexec/picoclaw-prepare"
[ "$(grep -c '^picoclaw:' "$TMP/etc-legacy/passwd")" -eq 1 ]
grep -q '^picoclaw:x:65530:65530:' "$TMP/etc-legacy/passwd"
if [ "$(id -u)" -ne 0 ]; then
  ! grep -q -- '^\-R ' "$CHOWN_LOG" || fail 'legacy account migration re-ran chown -R on the second pass'
fi

# 3) Symlinked home must be refused
ln -s "$TMP/elsewhere" "$TMP/data/agents/symlink-pico"
if PATH="$TEST_PATH" PICOCLAW_DATA_ROOT="$TMP/data" \
   PICOCLAW_ROOT_HOME="$TMP/root" \
   PICOCLAW_HOME="$TMP/data/agents/symlink-pico" \
   PICOCLAW_PROC_MOUNTS="$TMP/mounts.ok" \
   PICOCLAW_ETC_DIR="$TMP/etc" \
   PICOCLAW_TEMPLATE="$PKG/files/usr/share/picoclaw/config.template.json" \
  PICOCLAW_AGENTS_TEMPLATE="$PKG/files/usr/share/picoclaw/workspace/AGENTS.md" \
   PICOCLAW_MOUNT_WAIT=0 \
   "$PKG/files/usr/libexec/picoclaw-prepare" >/dev/null 2>&1; then
  fail 'picoclaw-prepare allowed symlinked home'
fi

# 4) Magpie sync mocks and fail-closed behavior
cat > "$TMP/mock-curl" <<'MOCK'
#!/bin/sh
cat "${MOCK_MODELS_FILE:?}"
MOCK
cat > "$TMP/mock-nerdctl" <<'MOCK'
#!/bin/sh
printf '%s\n' "$*" >> "${NERDCTL_LOG:?}"
case " $* " in
  *" ps "*)
    [ "${NERDCTL_PS_FAIL:-0}" = "1" ] && exit 1
    printf '%s\n' "${NERDCTL_PS_OUTPUT-magpie}"
    exit 0
    ;;
esac
exit 0
MOCK
cat > "$TMP/mock-pico-sync" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
[ "${1:-}" = "--no-color" ] && shift
if [ "${1:-}" = "model" ] && [ "${2:-}" = "add" ]; then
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
  jq --arg m "$m" --arg n "$n" --arg b "$b" \
    '.model_list += [{"model_name":$n,"model":$m,"api_base":$b,"enabled":true}] | .agents.defaults.model_name = $n' \
    "$PICOCLAW_CONFIG" > "$PICOCLAW_CONFIG.tmp"
  mv "$PICOCLAW_CONFIG.tmp" "$PICOCLAW_CONFIG"
elif [ "${1:-}" = "model" ] && [ $# -eq 2 ]; then
  echo "DEFAULT:$2" >> "${SYNC_LOG:?}"
  jq --arg d "$2" '.agents.defaults.model_name = $d' "$PICOCLAW_CONFIG" > "$PICOCLAW_CONFIG.tmp"
  mv "$PICOCLAW_CONFIG.tmp" "$PICOCLAW_CONFIG"
else
  exit 1
fi
MOCK
chmod +x "$TMP/mock-curl" "$TMP/mock-nerdctl" "$TMP/mock-pico-sync"

cat > "$TMP/models-good.json" <<'JSON'
{"data":[{"id":"auto-server"},{"id":"group/automodel"},{"id":"auto/gpt-6.2-sol"}]}
JSON
cat > "$TMP/models-fallback.json" <<'JSON'
{"data":[{"id":"auto/gpt-6.2-sol"},{"id":"openai/gpt-6.1-sol"}]}
JSON
cat > "$TMP/models-empty.json" <<'JSON'
{"data":[]}
JSON
printf 'not-json\n' > "$TMP/models-bad.json"

export SYNC_LOG="$TMP/sync.log"
export NERDCTL_LOG="$TMP/nerdctl.log"
: > "$SYNC_LOG"
: > "$NERDCTL_LOG"
export MOCK_MODELS_FILE="$TMP/models-good.json"
export NERDCTL_PS_OUTPUT="magpie"
unset NERDCTL_PS_FAIL || true

export PATH="$TEST_PATH"
export PICOCLAW_DATA_ROOT="$TMP/data"
export PICOCLAW_PROC_MOUNTS="$TMP/mounts.ok"
export PICOCLAW_ETC_DIR="$TMP/etc"
export PICOCLAW_HOME="$TMP/data/agents/picoclaw"
export PICOCLAW_CONFIG="$TMP/data/agents/picoclaw/config/config.json"
export PICOCLAW_BIN="$TMP/mock-pico-sync"
export PICOCLAW_CURL_BIN="$TMP/mock-curl"
export PICOCLAW_NERDCTL_BIN="$TMP/mock-nerdctl"
export PICOCLAW_NERDCTL_ADDRESS="/run/containerd/containerd.sock"
export PICOCLAW_NERDCTL_NAMESPACE="default"
export PICOCLAW_CONFIG_LOCK="$TMP/pico-cfg.lock"
export PICOCLAW_MAGPIE_URL="http://127.0.0.1:3425/v1"
export PICOCLAW_MAGPIE_CONTAINER="magpie"
export PICOCLAW_MAGPIE_WAIT_SECONDS="0"
export PICOCLAW_MAGPIE_DEFAULT_MODEL="group/automodel"

mkdir -p "$TMP/pico-cfg.lock"
printf '999999\n' > "$TMP/pico-cfg.lock/pid"

run_sync() { "$PKG/files/usr/libexec/picoclaw-magpie-sync" "$@"; }

if PICOCLAW_MAGPIE_URL="http://192.168.1.2:3425/v1" run_sync >/dev/null 2>&1; then
  fail 'picoclaw-magpie-sync accepted non-loopback URL'
fi

before="$(sha256sum "$PICOCLAW_CONFIG" | awk '{print $1}')"
if NERDCTL_PS_OUTPUT="" run_sync >/dev/null 2>&1; then
  fail 'magpie sync succeeded with missing container'
fi
[ "$(sha256sum "$PICOCLAW_CONFIG" | awk '{print $1}')" = "$before" ] || fail 'missing container modified config'
if NERDCTL_PS_FAIL=1 run_sync >/dev/null 2>&1; then
  fail 'magpie sync succeeded when nerdctl ps failed'
fi
[ "$(sha256sum "$PICOCLAW_CONFIG" | awk '{print $1}')" = "$before" ] || fail 'nerdctl failure modified config'
if MOCK_MODELS_FILE="$TMP/models-empty.json" run_sync >/dev/null 2>&1; then
  fail 'magpie sync succeeded with empty model list'
fi
[ "$(sha256sum "$PICOCLAW_CONFIG" | awk '{print $1}')" = "$before" ] || fail 'empty model list modified config'
if MOCK_MODELS_FILE="$TMP/models-bad.json" run_sync >/dev/null 2>&1; then
  fail 'magpie sync succeeded with invalid JSON'
fi
[ "$(sha256sum "$PICOCLAW_CONFIG" | awk '{print $1}')" = "$before" ] || fail 'invalid JSON modified config'

# Successful refresh adds models and selects group/automodel (magpie-automodel) when empty.
: > "$SYNC_LOG"
: > "$NERDCTL_LOG"
run_sync
jq -e '.agents.defaults.model_name == "magpie-automodel"' "$PICOCLAW_CONFIG" >/dev/null
jq -e '[.model_list[] | select(.model_name == "auto-server" and .model == "auto-server" and .api_base == "http://127.0.0.1:3425/v1")] | length == 1' "$PICOCLAW_CONFIG" >/dev/null
jq -e '[.model_list[] | select(.model_name == "magpie-automodel" and .model == "group/automodel" and .api_base == "http://127.0.0.1:3425/v1")] | length == 1' "$PICOCLAW_CONFIG" >/dev/null
jq -e '[.model_list[] | select(.model == "auto/gpt-6.2-sol")] | length == 1' "$PICOCLAW_CONFIG" >/dev/null
grep -q -- '--address /run/containerd/containerd.sock --namespace default ps' "$NERDCTL_LOG"
grep -q '^DEFAULT:magpie-automodel$' "$SYNC_LOG"
[ "$(stat -c '%a' "$PICOCLAW_CONFIG")" = "600" ]
[ "$(jq -r '.model_list | length' "$PICOCLAW_CONFIG")" -eq 3 ]

# Existing valid user-selected default is preserved on refresh (even when new models are added).
jq '.agents.defaults.model_name = "magpie-auto-gpt-6.2-sol"' "$PICOCLAW_CONFIG" > "$PICOCLAW_CONFIG.tmp"
mv "$PICOCLAW_CONFIG.tmp" "$PICOCLAW_CONFIG"
: > "$SYNC_LOG"
MOCK_MODELS_FILE="$TMP/models-fallback.json" run_sync
[ "$(jq -r '.agents.defaults.model_name' "$PICOCLAW_CONFIG")" = "magpie-auto-gpt-6.2-sol" ]
grep -q '^DEFAULT:magpie-auto-gpt-6.2-sol$' "$SYNC_LOG"

# Dangling default (not in model_list) is repaired to magpie-automodel.
jq '.agents.defaults.model_name = "deleted-model"' "$PICOCLAW_CONFIG" > "$PICOCLAW_CONFIG.tmp"
mv "$PICOCLAW_CONFIG.tmp" "$PICOCLAW_CONFIG"
: > "$SYNC_LOG"
run_sync
[ "$(jq -r '.agents.defaults.model_name' "$PICOCLAW_CONFIG")" = "magpie-automodel" ]
grep -q '^DEFAULT:magpie-automodel$' "$SYNC_LOG"

# Compose-prefixed container names such as magpie-magpie-1 are detected.
NERDCTL_PS_OUTPUT="magpie-magpie-1" run_sync
[ "$(jq -r '.agents.defaults.model_name' "$PICOCLAW_CONFIG")" = "magpie-automodel" ]

# Re-run is idempotent and performs no CLI writes.
: > "$SYNC_LOG"
run_sync
[ ! -s "$SYNC_LOG" ] || fail 'idempotent sync wrote config again'

# Fallback default when group/automodel is not advertised: first model wins.
jq '.model_list = [] | .agents.defaults.model_name = ""' "$PICOCLAW_CONFIG" > "$PICOCLAW_CONFIG.tmp"
mv "$PICOCLAW_CONFIG.tmp" "$PICOCLAW_CONFIG"
: > "$SYNC_LOG"
MOCK_MODELS_FILE="$TMP/models-fallback.json" run_sync
[ "$(jq -r '.agents.defaults.model_name' "$PICOCLAW_CONFIG")" = "magpie-auto-gpt-6.2-sol" ]
grep -q '^DEFAULT:magpie-auto-gpt-6.2-sol$' "$SYNC_LOG"

# 4b) Cron installer is idempotent and preserves existing crontab content.
: > "$TMP/crontab"
printf 'MAILTO=""\n*/1 * * * * /bin/true #existing\n' > "$TMP/crontab"
PICOCLAW_MAGPIE_SYNC_BIN="$TMP/mock-pico-sync" \
  CRONTAB_FILE="$TMP/crontab" CRON_INIT=/nonexistent LOCK_FILE="$TMP/cron.lock" \
  "$PKG/files/etc/uci-defaults/99-picoclaw-magpie-cron"
PICOCLAW_MAGPIE_SYNC_BIN="$TMP/mock-pico-sync" \
  CRONTAB_FILE="$TMP/crontab" CRON_INIT=/nonexistent LOCK_FILE="$TMP/cron.lock" \
  "$PKG/files/etc/uci-defaults/99-picoclaw-magpie-cron"
[ "$(grep -c '#picoclaw-magpie-sync$' "$TMP/crontab")" -eq 1 ] || fail 'cron entry not idempotent'
grep -q '^\*/5 \* \* \* \* .*mock-pico-sync >/dev/null 2>&1 #picoclaw-magpie-sync$' "$TMP/crontab"
grep -q '^MAILTO=""$' "$TMP/crontab"
grep -q '#existing$' "$TMP/crontab"
[ "$(stat -c '%a' "$TMP/crontab")" = "600" ]

# 4c) init must not start procd when Magpie sync fails closed.
cat > "$TMP/ok-prepare" <<'MOCK'
#!/bin/sh
exit 0
MOCK
cat > "$TMP/fail-sync" <<'MOCK'
#!/bin/sh
exit 1
MOCK
chmod +x "$TMP/ok-prepare" "$TMP/fail-sync"
sed -e "s|/usr/libexec/picoclaw-prepare|$TMP/ok-prepare|g" \
    -e "s|/usr/libexec/picoclaw-magpie-sync|$TMP/fail-sync|g" \
    -e "s|/usr/libexec/openwrt-mcp-bootstrap|$TMP/missing-bootstrap|g" \
    -e "s|/etc/rc.common||g" \
    "$PKG/files/etc/init.d/picoclaw" > "$TMP/picoclaw.init"
(
  # shellcheck disable=SC1090
  source "$TMP/picoclaw.init"
  logger() { printf '%s\n' "$*" >> "$TMP/init.log"; }
  uci() {
    case "$*" in
      *auto_magpie_sync*) printf '1\n' ;;
      *) printf '\n' ;;
    esac
  }
  procd_open_instance() { printf 'PROCD_STARTED\n' >> "$TMP/init.log"; }
  procd_set_param() { :; }
  procd_close_instance() { :; }
  start_service
)
grep -q 'Magpie container/model sync failed; fail-closed' "$TMP/init.log"
! grep -q PROCD_STARTED "$TMP/init.log" || fail 'init started procd despite sync failure'

# 5) Chat worker processes request cleanly without shell eval
cat > "$TMP/mock-picoclaw" <<'MOCK'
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

echo 'PASS: test_picoclaw_package.sh'
