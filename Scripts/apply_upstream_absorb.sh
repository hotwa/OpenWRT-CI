#!/bin/bash
# SPDX-License-Identifier: MIT
#
# Install the selectively absorbed upstream net/DSA backports into the cloned
# ImmortalWrt tree.  The patches live in Scripts/patches/upstream-absorb and are
# kernel patches (target/linux/qualcommax/patches-6.18), i.e. the same mechanism
# OpenWrt itself uses, so nothing has to be rewritten into a quilt series here.
#
# Design rules:
#   * only qualcommax trees get them (other targets are left untouched);
#   * idempotent: a second run installs nothing;
#   * never overwrite a patch file that is already there with other content --
#     an upstream renumber collision must fail loudly instead of silently
#     shadowing someone else's fix;
#   * a backport must be a well-formed unified diff, otherwise fail.
set -euo pipefail

WRT_ROOT="${1:-./wrt}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC_DIR="$SCRIPT_DIR/patches/upstream-absorb"
TARGET_PATCH_DIR="$WRT_ROOT/target/linux/qualcommax/patches-6.18"

[ -d "$SRC_DIR" ] || {
	echo "ERROR: missing upstream-absorb patch directory: $SRC_DIR" >&2
	exit 1
}

if [ ! -d "$TARGET_PATCH_DIR" ]; then
	echo "upstream-absorb: $TARGET_PATCH_DIR not present (non-qualcommax tree); skipping"
	exit 0
fi

installed=0
skipped=0

for patch_file in "$SRC_DIR"/*.patch; do
	[ -f "$patch_file" ] || continue
	name="$(basename "$patch_file")"

	if ! grep -q '^@@ ' "$patch_file" || ! grep -q '^+++ b/' "$patch_file"; then
		echo "ERROR: $name is not a well-formed unified diff" >&2
		exit 1
	fi

	dest="$TARGET_PATCH_DIR/$name"
	if [ -f "$dest" ]; then
		if cmp -s "$patch_file" "$dest"; then
			skipped=$((skipped + 1))
			continue
		fi
		echo "ERROR: $dest already exists with different content; refusing to overwrite" >&2
		exit 1
	fi

	cp "$patch_file" "$dest"
	installed=$((installed + 1))
done

echo "upstream-absorb: installed $installed patch(es), $skipped already present"
