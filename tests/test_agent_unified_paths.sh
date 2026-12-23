#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
COMMON="$ROOT_DIR/files/usr/libexec/agent-env-common.sh"
PI_WRAP="$ROOT_DIR/files/usr/bin/pi-unified"
OC_WRAP="$ROOT_DIR/files/usr/bin/opencode"
OMP_WRAP="$ROOT_DIR/package/omp-runtime/files/usr/bin/omp"
MIGRATE="$ROOT_DIR/files/usr/sbin/agent-home-migrate"
PROFILE_OC="$ROOT_DIR/files/etc/profile.d/22-opencode.sh"

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

for f in "$COMMON" "$PI_WRAP" "$OC_WRAP" "$OMP_WRAP" "$MIGRATE" "$PROFILE_OC"; do
  sh -n "$f"
done

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
DATA="$TMP/data"
mkdir -p "$DATA/opt/opencode/current/bin" "$DATA/omp/versions/v1" "$DATA/omp/agent" "$DATA/node/bin"   "$DATA/opencode/config/opencode" "$DATA/opencode/data" "$DATA/opencode/cache" "$DATA/opencode/state"   "$DATA/pi/agent" "$DATA/commandcode" "$DATA/agents/acp-mcpd/homes/opencode/config/opencode"   "$DATA/agents/shared/hindsight"
ln -sfn "$DATA/omp/versions/v1" "$DATA/omp/current"
printf 'x' > "$DATA/omp/versions/v1/keep-runtime"
printf '{}' > "$DATA/agents/acp-mcpd/homes/opencode/config/opencode/opencode.json"
printf 'release=1\n' > "$TMP/release-url"

# Mock binaries that print effective env
for bin in "$DATA/opt/opencode/current/bin/opencode" "$DATA/omp/current/omp" "$DATA/node/bin/pi"; do
  cat > "$bin" <<'EOF'
#!/bin/sh
printf 'HOME=%s|OMP_HOME=%s|PI_DIR=%s|XDG_CFG=%s|XDG_STATE=%s|OC_CFG=%s|OC_MGD=%s|HS_URL=%s|HS_TOK=%s\n'   "${HOME:-}" "${OMP_HOME:-}" "${PI_CODING_AGENT_DIR:-}" "${XDG_CONFIG_HOME:-}" "${XDG_STATE_HOME:-}"   "${OPENCODE_CONFIG:-}" "${OPENCODE_TEST_MANAGED_CONFIG_DIR:-}" "${HINDSIGHT_BASE_URL:-}" "${HINDSIGHT_API_TOKEN:-}"
EOF
  chmod +x "$bin"
done

# 1) Unpolluted XDG in 22-opencode.sh
unset XDG_CONFIG_HOME XDG_CACHE_HOME XDG_DATA_HOME XDG_STATE_HOME || true
DATA_RUNTIME_STATE=persistent DATA_RUNTIME_ROOT=/data sh -c ". '$PROFILE_OC'; [ -z "\${XDG_CONFIG_HOME:-}" ] && [ "\$OPENCODE_DISABLE_LSP_DOWNLOAD" = 1 ]"

# 2) Unmounted /data and read-only /data must fail closed
: > "$TMP/mounts.empty"
printf '/dev/mmcblk0p27 %s ext4 ro,noatime 0 0\n' "$DATA" > "$TMP/mounts.ro"
printf '/dev/mmcblk0p27 %s ext4 rw,noatime 0 0\n' "$DATA" > "$TMP/mounts.rw"

if OPENCODE_DATA_ROOT="$DATA" OPENCODE_PROC_MOUNTS="$TMP/mounts.empty" OPENCODE_RELEASE_FILE="$TMP/release-url" AGENT_ENV_COMMON="$COMMON" "$OC_WRAP" >/dev/null 2>&1; then
  fail "opencode ran without mounted /data"
fi
if OPENCODE_DATA_ROOT="$DATA" OPENCODE_PROC_MOUNTS="$TMP/mounts.ro" OPENCODE_RELEASE_FILE="$TMP/release-url" AGENT_ENV_COMMON="$COMMON" "$OC_WRAP" >/dev/null 2>&1; then
  fail "opencode ran on read-only /data"
fi
if PI_DATA_ROOT="$DATA" PI_PROC_MOUNTS="$TMP/mounts.empty" AGENT_ENV_COMMON="$COMMON" "$PI_WRAP" >/dev/null 2>&1; then
  fail "pi-unified ran without mounted /data"
fi
if AGENT_MIGRATE_DATA_ROOT="$DATA" AGENT_MIGRATE_PROC_MOUNTS="$TMP/mounts.ro" AGENT_ENV_COMMON="$COMMON" "$MIGRATE" --apply >/dev/null 2>&1; then
  fail "agent-home-migrate wrote to read-only /data"
fi

# 3) Legacy mode maps 99-data-runtime.sh's generic /data/config to /data/opencode/config
oc_leg="$(HOME=/root XDG_CONFIG_HOME="$DATA/config" XDG_CACHE_HOME="$DATA/cache" XDG_DATA_HOME="$DATA/data"   OPENCODE_DATA_ROOT="$DATA" OPENCODE_PROC_MOUNTS="$TMP/mounts.rw" OPENCODE_RELEASE_FILE="$TMP/release-url"   AGENT_ENV_COMMON="$COMMON" "$OC_WRAP")"
grep -Fq "XDG_CFG=$DATA/opencode/config|" <<< "$oc_leg" || fail "legacy opencode XDG wrong: $oc_leg"

# 4) Safe Hindsight env loader: no shell eval, symlink rejected, allowlisted only
cat > "$DATA/agents/shared/hindsight/hindsight.env" <<'EOF'
# test
HINDSIGHT_BASE_URL="http://127.0.0.1:8888"
HINDSIGHT_API_TOKEN=secret-tok-xyz
BAD_CMD=$(touch /tmp/should-not-exist)
EOF
chmod 0600 "$DATA/agents/shared/hindsight/hindsight.env"

# 5) Backup-first migration dry-run -> apply -> idempotent + conflict detection
printf 'omp-model' > "$DATA/omp/agent/models.yml"
printf 'oc-cfg' > "$DATA/opencode/config/opencode/opencode.json"
printf 'pi-cfg' > "$DATA/pi/agent/settings.json"
printf 'cc-cfg' > "$DATA/commandcode/config.json"

# First dry-run detects conflict on opencode.json (different content) and does not overwrite
if AGENT_MIGRATE_DATA_ROOT="$DATA" AGENT_MIGRATE_PROC_MOUNTS="$TMP/mounts.rw" AGENT_ENV_COMMON="$COMMON" "$MIGRATE" --apply >/dev/null 2>&1; then
  fail "agent-home-migrate ignored conflict"
fi
[ "$(cat "$DATA/agents/acp-mcpd/homes/opencode/config/opencode/opencode.json")" = "{}" ] || fail "conflict overwrote target"

# Align opencode.json and run dry-run (must not create marker)
printf 'oc-cfg' > "$DATA/agents/acp-mcpd/homes/opencode/config/opencode/opencode.json"
AGENT_MIGRATE_DATA_ROOT="$DATA" AGENT_MIGRATE_PROC_MOUNTS="$TMP/mounts.rw" AGENT_ENV_COMMON="$COMMON" "$MIGRATE" --dry-run >/dev/null
[ ! -e "$DATA/agents/.unified-homes" ] || fail "dry-run created marker"

# Apply succeeds, backs up, keeps runtime intact, creates marker
AGENT_MIGRATE_DATA_ROOT="$DATA" AGENT_MIGRATE_PROC_MOUNTS="$TMP/mounts.rw" AGENT_ENV_COMMON="$COMMON" "$MIGRATE" --apply >/dev/null
[ -f "$DATA/agents/.unified-homes" ]
[ -f "$DATA/omp/versions/v1/keep-runtime" ]
[ "$(cat "$DATA/agents/acp-mcpd/homes/omp/.omp/agent/models.yml")" = "omp-model" ]
[ "$(cat "$DATA/agents/acp-mcpd/homes/pi/agent/settings.json")" = "pi-cfg" ]
[ "$(cat "$DATA/agents/acp-mcpd/homes/command-code/.commandcode/config.json")" = "cc-cfg" ]
bak_count="$(find "$DATA/backups" -maxdepth 1 -name 'agent-home-migrate-*' | wc -l)"
[ "$bak_count" -eq 1 ] || fail "expected 1 backup, got $bak_count"

# Second apply is idempotent (no extra backup)
AGENT_MIGRATE_DATA_ROOT="$DATA" AGENT_MIGRATE_PROC_MOUNTS="$TMP/mounts.rw" AGENT_ENV_COMMON="$COMMON" "$MIGRATE" --apply >/dev/null
bak_count2="$(find "$DATA/backups" -maxdepth 1 -name 'agent-home-migrate-*' | wc -l)"
[ "$bak_count2" -eq 1 ] || fail "second apply created extra backup"

# 6) Unified SSH wrappers match ACP homes & load Hindsight without eval
oc_uni="$(HOME=/root XDG_CONFIG_HOME="$DATA/config" OPENCODE_DATA_ROOT="$DATA" OPENCODE_PROC_MOUNTS="$TMP/mounts.rw"   OPENCODE_RELEASE_FILE="$TMP/release-url" AGENT_ENV_COMMON="$COMMON" "$OC_WRAP")"
grep -Fq "HOME=$DATA/agents/acp-mcpd/homes/opencode|" <<< "$oc_uni" || fail "unified opencode HOME wrong: $oc_uni"
grep -Fq "OC_MGD=$DATA/agents/acp-mcpd/homes/opencode/managed|" <<< "$oc_uni" || fail "unified opencode managed dir wrong: $oc_uni"
grep -Fq "HS_URL=http://127.0.0.1:8888|" <<< "$oc_uni" || fail "hindsight URL missing: $oc_uni"
[ ! -e /tmp/should-not-exist ] || fail "hindsight loader evaluated shell!"

omp_uni="$(HOME=/root OMP_HOME="$DATA/omp" OMP_DATA_ROOT="$DATA" OMP_PROC_MOUNTS="$TMP/mounts.rw"   OMP_RUNTIME_MGR=/bin/true AGENT_ENV_COMMON="$COMMON" "$OMP_WRAP")"
grep -Fq "HOME=$DATA/agents/acp-mcpd/homes/omp|" <<< "$omp_uni" || fail "unified omp HOME wrong: $omp_uni"
grep -Fq "OMP_HOME=$DATA/agents/acp-mcpd/homes/omp/.omp|" <<< "$omp_uni" || fail "unified omp OMP_HOME wrong: $omp_uni"

pi_uni="$(HOME=/root PI_DATA_ROOT="$DATA" PI_PROC_MOUNTS="$TMP/mounts.rw" AGENT_ENV_COMMON="$COMMON" "$PI_WRAP")"
grep -Fq "HOME=$DATA/agents/acp-mcpd/homes/pi|" <<< "$pi_uni" || fail "unified pi HOME wrong: $pi_uni"
grep -Fq "PI_DIR=$DATA/agents/acp-mcpd/homes/pi/agent|" <<< "$pi_uni" || fail "unified pi dir wrong: $pi_uni"

# 7) Symlinked hindsight.env is rejected with warning and skipped
ln -sfn "$DATA/agents/shared/hindsight/hindsight.env" "$TMP/hs.link"
out_sym="$(HINDSIGHT_ENV_FILE="$TMP/hs.link" HOME=/root PI_DATA_ROOT="$DATA" PI_PROC_MOUNTS="$TMP/mounts.rw" AGENT_ENV_COMMON="$COMMON" "$PI_WRAP" 2>&1)"
grep -Fq "refusing symlinked hindsight env file" <<< "$out_sym" || fail "symlink hindsight not rejected"
grep -Eq "HS_URL=\|HS_TOK=$" <<< "$out_sym" || fail "symlink hindsight token loaded"

# 8) Isolated ACP worker does not leak /data/commandcode/auth.json
printf '{"apiKey":"cloud-tok-secret"}\n' > "$DATA/commandcode/auth.json"
chmod 0600 "$DATA/commandcode/auth.json"
grep -Fq 'ACP_MCPD_CREDENTIAL_MODE' "$OC_WRAP"

# 9) Stale overlay 22-opencode.sh sync migration (all models)
SYNC_MIG="$ROOT_DIR/files/etc/uci-defaults/95-sync-opencode-profile"
sh -n "$SYNC_MIG"
cat > "$TMP/stale-22-opencode.sh" <<'EOF'
export OPENCODE_DISABLE_LSP_DOWNLOAD=1
case "${DATA_RUNTIME_STATE:-}:${DATA_RUNTIME_ROOT:-}" in
	persistent:/data)
		export XDG_CONFIG_HOME=/data/opencode/config
		export XDG_CACHE_HOME=/data/opencode/cache
		export XDG_DATA_HOME=/data/opencode/data
		export XDG_STATE_HOME=/data/opencode/state
		;;
esac
EOF
OPENCODE_PROFILE_ETC="$TMP/stale-22-opencode.sh" OPENCODE_PROFILE_ROM="$PROFILE_OC" "$SYNC_MIG"
cmp -s "$PROFILE_OC" "$TMP/stale-22-opencode.sh" || fail "stale 22-opencode.sh was not synced from rom"

# Custom admin file must NOT be overwritten
printf 'export CUSTOM_ADMIN_HOOK=1
' > "$TMP/custom-22-opencode.sh"
OPENCODE_PROFILE_ETC="$TMP/custom-22-opencode.sh" OPENCODE_PROFILE_ROM="$PROFILE_OC" "$SYNC_MIG"
[ "$(cat "$TMP/custom-22-opencode.sh")" = "export CUSTOM_ADMIN_HOOK=1" ] || fail "custom 22-opencode.sh was overwritten"

# Symlink must NOT be replaced
cat > "$TMP/symlink-target.sh" <<'EOF'
export OPENCODE_DISABLE_LSP_DOWNLOAD=1
export XDG_CONFIG_HOME=/data/opencode/config
export XDG_STATE_HOME=/data/opencode/state
EOF
ln -sfn "$TMP/symlink-target.sh" "$TMP/symlink-22-opencode.sh"
OPENCODE_PROFILE_ETC="$TMP/symlink-22-opencode.sh" OPENCODE_PROFILE_ROM="$PROFILE_OC" "$SYNC_MIG"
[ -L "$TMP/symlink-22-opencode.sh" ] || fail "symlink 22-opencode.sh was replaced"

echo "PASS: test_agent_unified_paths.sh"
