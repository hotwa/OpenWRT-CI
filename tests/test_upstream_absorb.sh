#!/bin/bash
# SPDX-License-Identifier: MIT
# Guards for Scripts/apply_upstream_absorb.sh: the absorbed backports must be
# well-formed kernel patches, must install exactly once, and must never shadow
# an existing patch file.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT_DIR/Scripts/apply_upstream_absorb.sh"
SRC_DIR="$ROOT_DIR/Scripts/patches/upstream-absorb"
WORK="$(mktemp -d)"
trap 'rm -rf -- "$WORK"' EXIT

fail() { echo "upstream-absorb guard: $*" >&2; exit 1; }

[ -f "$SCRIPT" ] || fail "missing $SCRIPT"
bash -n "$SCRIPT" || fail "apply_upstream_absorb.sh does not parse"

# Every shipped backport is a real unified diff with a plausible target path.
shipped=0
for patch_file in "$SRC_DIR"/*.patch; do
	[ -f "$patch_file" ] || continue
	shipped=$((shipped + 1))
	name="$(basename "$patch_file")"
	grep -q '^@@ ' "$patch_file" || fail "$name has no hunk"
	grep -q '^+++ b/' "$patch_file" || fail "$name has no target file"
	# The numbering must stay out of upstream's range (<= 1000 today) so a
	# future upstream landing cannot silently claim the same file name.
	case "$name" in
		7[0-9][0-9][0-9]-*) ;;
		*) fail "$name is not in the reserved 7xxx range" ;;
	esac
done
[ "$shipped" -ge 1 ] || fail "no backports shipped"

# A non-qualcommax tree must be left untouched and still succeed.
mkdir -p "$WORK/other/target/linux/rockchip"
bash "$SCRIPT" "$WORK/other" >/dev/null || fail "non-qualcommax tree must not fail"
[ ! -d "$WORK/other/target/linux/rockchip/patches-6.18/" ] || \
	[ "$(ls -A "$WORK/other/target/linux/rockchip/patches-6.18/" | wc -l)" -eq 0 ] || \
	fail "non-qualcommax tree received patches"

# First run installs the whole set, second run installs nothing.
mkdir -p "$WORK/wrt/target/linux/qualcommax/patches-6.18"
out_first="$(bash "$SCRIPT" "$WORK/wrt")" || fail "first run failed"
echo "$out_first" | grep -Fq "installed $shipped patch(es), 0 already present" ||
	fail "first run did not install the full set: $out_first"
out_second="$(bash "$SCRIPT" "$WORK/wrt")" || fail "second run failed"
echo "$out_second" | grep -Fq "installed 0 patch(es), $shipped already present" ||
	fail "second run was not idempotent: $out_second"
for patch_file in "$SRC_DIR"/*.patch; do
	[ -f "$WORK/wrt/target/linux/qualcommax/patches-6.18/$(basename "$patch_file")" ] ||
		fail "backport $(basename "$patch_file") was not installed"
done

# A colliding file with different content must abort instead of overwriting.
mkdir -p "$WORK/collide/target/linux/qualcommax/patches-6.18"
first_patch="$(basename "$(ls "$SRC_DIR"/*.patch | head -n1)")"
printf 'not the same patch\n' > "$WORK/collide/target/linux/qualcommax/patches-6.18/$first_patch"
if bash "$SCRIPT" "$WORK/collide" >/dev/null 2>&1; then
	fail "a colliding patch name must fail loudly"
fi

echo "upstream-absorb guards passed"
