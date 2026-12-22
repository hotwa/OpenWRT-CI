#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Validate every rpcd ucode plugin in the target rootfs with `ucode -c`.
# Missing imports (for example init_action from luci.sys) and syntax errors
# fail the firmware build instead of disabling an entire LuCI RPC object at runtime.
set -euo pipefail

usage() {
	cat <<'EOF'
Usage: validate_image_rpcd_ucode.sh [--wrt-dir DIR] [--rootfs DIR]
                                    [--ucode PATH] [--runner CMD]

Finds the OpenWrt target rootfs under DIR, runs the target-architecture
`ucode -c <plugin>` for every plugin in /usr/share/rpcd/ucode (and any ucode
scripts in /usr/libexec/rpcd), and fails on any compiler/import error.

--rootfs and --runner are primarily useful for diagnostics and tests.
EOF
}

die() {
	echo "ERROR: $*" >&2
	exit 1
}

WRT_DIR=
ROOTFS=
UCODE_BIN=
RUNNER=

while [ "$#" -gt 0 ]; do
	case "$1" in
		--wrt-dir)
			[ "$#" -ge 2 ] || die "--wrt-dir requires a value"
			WRT_DIR=$2
			shift 2
			;;
		--rootfs)
			[ "$#" -ge 2 ] || die "--rootfs requires a value"
			ROOTFS=$2
			shift 2
			;;
		--ucode)
			[ "$#" -ge 2 ] || die "--ucode requires a value"
			UCODE_BIN=$2
			shift 2
			;;
		--runner)
			[ "$#" -ge 2 ] || die "--runner requires a value"
			RUNNER=$2
			shift 2
			;;
		-h|--help)
			usage
			exit 0
			;;
		*)
			usage >&2
			die "unknown argument: $1"
			;;
	esac
done

if [ -z "$ROOTFS" ]; then
	[ -n "$WRT_DIR" ] || WRT_DIR=$PWD
	ROOTFS=$(
		shopt -s nullglob
		for base in \
			"$WRT_DIR"/build_dir/target-*/root-* \
			"$WRT_DIR"/staging_dir/target-*/root-*; do
			if [ ! -d "$base/usr/share/rpcd/ucode" ] && [ ! -d "$base/usr/libexec/rpcd" ]; then
				continue
			fi
			realpath "$base"
		done | awk '!seen[$0]++ { if (!printed) { print; printed = 1 } }'
	)
fi
[ -n "$ROOTFS" ] || die "target rootfs with rpcd plugin directories not found under ${WRT_DIR:-$PWD}"
[ -d "$ROOTFS" ] || die "target rootfs does not exist: $ROOTFS"
ROOTFS=$(realpath "$ROOTFS")

plugins=()
add_plugins_from_dir() {
	local dir=$1 extra=$2 file
	[ -d "$dir" ] || return 0
	shopt -s nullglob
	for file in "$dir"/*; do
		[ -f "$file" ] || continue
		if [ "$extra" = "ucode-only" ]; then
			head -n 1 "$file" 2>/dev/null | grep -q 'ucode' || continue
		fi
		plugins+=("$file")
	done
}
add_plugins_from_dir "$ROOTFS/usr/share/rpcd/ucode" all
add_plugins_from_dir "$ROOTFS/usr/libexec/rpcd" ucode-only

check_imports() {
	local plugin=$1
	python3 - "$ROOTFS" "$plugin" <<'PY'
import re
import sys
from pathlib import Path

rootfs = Path(sys.argv[1])
plugin = Path(sys.argv[2])
source = plugin.read_text(encoding="utf-8", errors="replace")

import_re = re.compile(
    r"\bimport\s*\{([^}]*)\}\s*from\s*(['\"])([^'\"]+)\2",
    re.DOTALL,
)
export_list_re = re.compile(r"\bexport\s*\{([^}]*)\}", re.DOTALL)
ident_re = re.compile(r"[A-Za-z_$][\w$]*")

def skip_expression(text, i):
    depth = 0
    quote = None
    while i < len(text):
        ch = text[i]
        if quote:
            if ch == "\\":
                i += 2
                continue
            if ch == quote:
                quote = None
            i += 1
            continue
        if ch in ("'", '"', "`"):
            quote = ch
            i += 1
            continue
        if ch == "/" and i + 1 < len(text) and text[i + 1] == "/":
            nl = text.find("\n", i + 2)
            i = len(text) if nl == -1 else nl
            continue
        if ch == "/" and i + 1 < len(text) and text[i + 1] == "*":
            end = text.find("*/", i + 2)
            i = len(text) if end == -1 else end + 2
            continue
        if ch in "([{":
            depth += 1
        elif ch in ")]}":
            depth = max(0, depth - 1)
        elif depth == 0 and ch in ",;\n":
            return i
        i += 1
    return i

def parse_exports(text: str):
    names = set()
    for match in export_list_re.finditer(text):
        for item in match.group(1).split(","):
            item = item.strip()
            if item:
                names.add(re.split(r"\s+as\s+", item)[-1].strip())
    if re.search(r"\bexport\s+default\b", text):
        names.add("default")
    pos = 0
    while True:
        match = re.search(r"\bexport\s+", text[pos:])
        if not match:
            break
        i = pos + match.end()
        if re.match(r"default\b", text[i:]):
            names.add("default")
            pos = i + 7
            continue
        async_match = re.match(r"async\s+", text[i:])
        if async_match:
            i += async_match.end()
        kw_match = re.match(r"(function|class|const|let|var)\b", text[i:])
        if not kw_match:
            pos = i
            continue
        kw = kw_match.group(1)
        i += kw_match.end()
        if kw in ("function", "class"):
            ident = ident_re.search(text, i)
            if ident:
                names.add(ident.group(0))
            pos = ident.end() if ident else i
            continue
        while i < len(text):
            while i < len(text) and text[i].isspace():
                i += 1
            ident = ident_re.match(text, i)
            if not ident:
                break
            names.add(ident.group(0))
            i = ident.end()
            while i < len(text) and text[i].isspace():
                i += 1
            if i < len(text) and text[i] == "=":
                i = skip_expression(text, i + 1)
            if i < len(text) and text[i] == ",":
                i += 1
                continue
            break
        pos = max(i, pos + match.end())
    return names

exports_cache = {}
def module_exports(module: str):
    if module in exports_cache:
        return exports_cache[module]
    rel = module.replace(".", "/")
    candidates = [
        rootfs / "usr/share/ucode" / f"{rel}.uc",
        rootfs / "usr/lib/ucode" / f"{rel}.uc",
    ]
    path = next((p for p in candidates if p.is_file()), None)
    if path is None:
        exports_cache[module] = None
        return None
    exports_cache[module] = parse_exports(path.read_text(encoding="utf-8", errors="replace"))
    return exports_cache[module]

failed = False
for match in import_re.finditer(source):
    raw, _, module = match.group(1), match.group(2), match.group(3)
    exports = module_exports(module)
    if exports is None:
        continue
    for item in raw.split(","):
        item = item.strip()
        if not item:
            continue
        symbol = re.split(r"\s+as\s+", item)[0].strip()
        if symbol and symbol not in exports:
            line = source.count("\n", 0, match.start()) + 1
            print(
                f"ERROR: {plugin}:{line}: '{module}' does not export '{symbol}'",
                file=sys.stderr,
            )
            failed = True
sys.exit(1 if failed else 0)
PY
}

if [ "${#plugins[@]}" -eq 0 ]; then
	echo "validate_image_rpcd_ucode: no rpcd ucode plugins found in $ROOTFS"
	exit 0
fi

if [ -z "$UCODE_BIN" ]; then
	for candidate in "$ROOTFS/usr/bin/ucode" "$ROOTFS/bin/ucode"; do
		if [ -x "$candidate" ]; then
			UCODE_BIN=$candidate
			break
		fi
	done
fi
[ -n "$UCODE_BIN" ] && [ -x "$UCODE_BIN" ] || die "target ucode binary is missing or not executable${UCODE_BIN:+: $UCODE_BIN}"

if [ -z "$RUNNER" ]; then
	machine=$(readelf -h "$UCODE_BIN" 2>/dev/null | sed -n 's/^[[:space:]]*Machine:[[:space:]]*//p' | head -n 1 || true)
	[ -n "$machine" ] || die "unable to determine target architecture for $UCODE_BIN"
	class=$(readelf -h "$UCODE_BIN" 2>/dev/null | sed -n 's/^[[:space:]]*Class:[[:space:]]*//p' | head -n 1 || true)
	data=$(readelf -h "$UCODE_BIN" 2>/dev/null | sed -n 's/^[[:space:]]*Data:[[:space:]]*//p' | head -n 1 || true)
	case "$machine" in
		AArch64*) runners=(qemu-aarch64-static qemu-aarch64) ;;
		ARM*) runners=(qemu-arm-static qemu-arm) ;;
		*X86-64*) runners=(qemu-x86_64-static qemu-x86_64) ;;
		*80386*) runners=(qemu-i386-static qemu-i386) ;;
		*MIPS*)
			if [ "${class#ELF64}" != "$class" ]; then
				case "$data" in
					*big\ endian*) runners=(qemu-mips64-static qemu-mips64) ;;
					*) runners=(qemu-mips64el-static qemu-mips64el) ;;
				esac
			else
				case "$data" in
					*big\ endian*) runners=(qemu-mips-static qemu-mips) ;;
					*) runners=(qemu-mipsel-static qemu-mipsel) ;;
				esac
			fi
			;;
		*PowerPC*)
			if [ "${class#ELF64}" != "$class" ]; then
				runners=(qemu-ppc64-static qemu-ppc64)
			else
				runners=(qemu-ppc-static qemu-ppc)
			fi
			;;
		*)
			die "unsupported target architecture for ucode validation: $machine"
			;;
	esac
	for candidate in "${runners[@]}"; do
		if command -v "$candidate" >/dev/null 2>&1; then
			RUNNER=$candidate
			break
		fi
	done
	[ -n "$RUNNER" ] || die "no qemu user runner found for $machine (tried: ${runners[*]})"
fi

tmp_dir=$(mktemp -d "${TMPDIR:-/tmp}/rpcd-ucode-check.XXXXXX")
trap 'rm -rf "$tmp_dir"' EXIT
for plugin in "${plugins[@]}"; do
	echo "validate_image_rpcd_ucode: checking ${plugin#"$ROOTFS"}"
	if ! check_imports "$plugin"; then
		echo "ERROR: rpcd ucode import check failed: $plugin" >&2
		exit 1
	fi
	if ! (
		cd "$tmp_dir"
		"$RUNNER" -L "$ROOTFS" "$UCODE_BIN" \
			-L "$ROOTFS/usr/share/ucode" \
			-L "$ROOTFS/usr/lib/ucode" \
			-c "$plugin"
	); then
		echo "ERROR: rpcd ucode check failed (syntax/import error): $plugin" >&2
		exit 1
	fi
done
echo "validate_image_rpcd_ucode: ${#plugins[@]} rpcd ucode plugin(s) passed"