#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT/Scripts/validate_image_rpcd_ucode.sh"
bash -n "$SCRIPT"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

ROOTFS="$TMP/wrt/build_dir/target-aarch64_cortex-a53_musl/root-test"
mkdir -p "$ROOTFS/usr/share/rpcd/ucode" "$ROOTFS/usr/libexec/rpcd" "$ROOTFS/usr/bin"
printf '#!/bin/sh\n' > "$ROOTFS/usr/bin/ucode"
chmod 0755 "$ROOTFS/usr/bin/ucode"
printf 'export const status = {};\n' > "$ROOTFS/usr/share/rpcd/ucode/luci.gecoosac"
printf '#!/bin/sh\n' > "$ROOTFS/usr/libexec/rpcd/shell-plugin"
printf '#!/usr/bin/env ucode\n' > "$ROOTFS/usr/libexec/rpcd/ucode-plugin"

LOG="$TMP/runner.log"
RUNNER="$TMP/fake-runner"
cat > "$RUNNER" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$RUNNER_LOG"
if [ "${FAKE_RUNNER_FAIL:-0}" = 1 ]; then
	echo 'Syntax error: fake failure' >&2
	exit 1
fi
exit 0
EOF
chmod 0755 "$RUNNER"

RUNNER_LOG="$LOG" bash "$SCRIPT" --wrt-dir "$TMP/wrt" --runner "$RUNNER"
grep -q -- "-c $ROOTFS/usr/share/rpcd/ucode/luci.gecoosac" "$LOG"
grep -q -- "-c $ROOTFS/usr/libexec/rpcd/ucode-plugin" "$LOG"
if grep -q 'shell-plugin' "$LOG"; then
	echo 'non-ucode shell rpcd plugin must not be passed to ucode -c' >&2
	exit 1
fi
grep -q -- "-L $ROOTFS $ROOTFS/usr/bin/ucode -L $ROOTFS/usr/share/ucode -L $ROOTFS/usr/lib/ucode -c" "$LOG"

: > "$LOG"
if RUNNER_LOG="$LOG" FAKE_RUNNER_FAIL=1 bash "$SCRIPT" --wrt-dir "$TMP/wrt" --runner "$RUNNER" >"$TMP/fail.out" 2>&1; then
	echo 'ucode syntax failure did not fail the validation command' >&2
	exit 1
fi
grep -q 'rpcd ucode check failed' "$TMP/fail.out"

# Target rootfs discovery must fail closed when no candidate exists.
mkdir -p "$TMP/empty-wrt"
if bash "$SCRIPT" --wrt-dir "$TMP/empty-wrt" >"$TMP/empty.out" 2>&1; then
	echo 'missing target rootfs did not fail closed' >&2
	exit 1
fi
grep -q 'target rootfs' "$TMP/empty.out"

# Missing export in a .uc module must fail even when ucode -c succeeds.
IMPORT_ROOTFS="$TMP/import-wrt/build_dir/target-aarch64_cortex-a53_musl/root-import"
mkdir -p "$IMPORT_ROOTFS/usr/share/rpcd/ucode" "$IMPORT_ROOTFS/usr/share/ucode/luci" "$IMPORT_ROOTFS/usr/bin"
printf '#!/bin/sh\n' > "$IMPORT_ROOTFS/usr/bin/ucode"
chmod 0755 "$IMPORT_ROOTFS/usr/bin/ucode"
printf 'export function process_list() {}\n' > "$IMPORT_ROOTFS/usr/share/ucode/luci/sys.uc"
cat > "$IMPORT_ROOTFS/usr/share/rpcd/ucode/luci.gecoosac" <<'EOF'
import { init_action, process_list } from 'luci.sys';
EOF
if RUNNER_LOG="$LOG" bash "$SCRIPT" --wrt-dir "$TMP/import-wrt" --runner "$RUNNER" >"$TMP/import.out" 2>&1; then
	echo 'missing imported export did not fail the validation command' >&2
	exit 1
fi
grep -q "does not export 'init_action'" "$TMP/import.out"

# Multi-declarator exports and valid imports must pass.
printf "export const revision = 'x', branch = 'y';\nexport function process_list() {}\n" > "$IMPORT_ROOTFS/usr/share/ucode/luci/version.uc"
cat > "$IMPORT_ROOTFS/usr/share/rpcd/ucode/luci.gecoosac" <<'EOF'
import { process_list } from 'luci.sys';
import { revision, branch } from 'luci.version';
EOF
RUNNER_LOG="$LOG" bash "$SCRIPT" --wrt-dir "$TMP/import-wrt" --runner "$RUNNER"

echo 'rpcd ucode build validation guards passed'