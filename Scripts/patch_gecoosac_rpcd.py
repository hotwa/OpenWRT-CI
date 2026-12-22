#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Repair the luci.gecoosac rpcd ucode plugin at build time.

The package's ucode RPC plugin must not import init_action from luci.sys:
the OpenWrt/ImmortalWrt ucode module only exports process_list, conntrack_list,
init_list, init_index and init_enabled.  This script removes that import and
adds the small local helper used by the action and cron RPC branches.

The current upstream repository may ship a shell rpcd plugin instead of an
ucode plugin.  In that case there is nothing to patch and the script exits 0.
"""

from __future__ import annotations

import argparse
import os
import re
import stat
import sys
import tempfile
from pathlib import Path

IMPORT_RE = re.compile(
    r"import\s*\{([^}]*)\}\s*from\s*(['\"])luci\.sys\2\s*;?",
    re.MULTILINE,
)
FUNCTION_RE = re.compile(r"(?m)^\s*function\s+init_action\s*\(")
CALL_RE = re.compile(r"\binit_action\s*\(")
INIT_ACTION_FUNC = """function init_action(name, action) {
\tlet fd = popen('/etc/init.d/' + name + ' ' + action + ' 2>/dev/null');
\tif (!fd) return 1;
\tfd.read('all');
\tlet rc = fd.close();
\treturn (rc == null) ? 0 : rc;
}
"""


class PatchError(Exception):
    pass


def _import_names(raw: str) -> list[str]:
    return [part.strip() for part in raw.split(",") if part.strip()]


def _is_init_action(item: str) -> bool:
    return item.split(" as ", 1)[0].strip() == "init_action"


def _insert_after_imports(lines: list[str]) -> int:
    index = 0
    if lines and lines[0].startswith("#!"):
        index = 1
    insert_at = None
    in_block_comment = False
    while index < len(lines):
        stripped = lines[index].strip()
        if in_block_comment:
            if "*/" in stripped:
                in_block_comment = False
            index += 1
            continue
        if not stripped or stripped.startswith("//"):
            index += 1
            continue
        if stripped in ("'use strict';", '"use strict";', "'use strict'", '"use strict"'):
            index += 1
            continue
        if stripped.startswith("/*"):
            if "*/" not in stripped:
                in_block_comment = True
            index += 1
            continue
        if stripped.startswith("import "):
            end = index
            while end < len(lines) and ";" not in lines[end]:
                end += 1
            insert_at = min(end + 1, len(lines))
            index = insert_at
            continue
        break
    return insert_at if insert_at is not None else index


def patch_text(source: str) -> tuple[str, bool]:
    if not re.search(r"(?m)^\s*import\b", source):
        raise PatchError("luci.gecoosac is ucode but contains no import statements")

    has_function = bool(FUNCTION_RE.search(source))
    match = IMPORT_RE.search(source)
    if not match:
        if has_function:
            return source, False
        raise PatchError("luci.gecoosac does not import symbols from luci.sys")

    names = _import_names(match.group(1))
    if not any(_is_init_action(name) for name in names):
        if has_function:
            return source, False
        raise PatchError("luci.gecoosac does not import init_action from luci.sys")

    if not re.search(r"(?m)^\s*import\b[^;]*\bpopen\b[^;]*;", source):
        raise PatchError("luci.gecoosac does not import popen required by init_action")

    remaining = [name for name in names if not _is_init_action(name)]
    replacement = ""
    if remaining:
        replacement = f"import {{ {', '.join(remaining)} }} from 'luci.sys';"

    before_calls = len(CALL_RE.findall(source))
    if before_calls < 1:
        raise PatchError("luci.gecoosac does not call init_action")

    updated = source[: match.start()] + replacement + source[match.end() :]
    lines = updated.splitlines(keepends=True)

    if not has_function:
        insert_at = _insert_after_imports(lines)
        if insert_at > 0 and not lines[insert_at - 1].endswith("\n"):
            lines[insert_at - 1] += "\n"
        block = INIT_ACTION_FUNC.splitlines(keepends=True)
        lines[insert_at:insert_at] = ["\n", *block, "\n"]
        updated = "".join(lines)
    elif updated == source:
        return source, False

    if IMPORT_RE.search(updated) and any(
        _is_init_action(name) for name in _import_names(IMPORT_RE.search(updated).group(1))
    ):
        raise PatchError("init_action import is still present after patching")
    if not FUNCTION_RE.search(updated):
        raise PatchError("init_action local implementation is missing after patching")
    after_calls = len(CALL_RE.findall(updated))
    expected_calls = before_calls + (0 if has_function else 1)
    if after_calls != expected_calls:
        raise PatchError("init_action call sites changed while patching")
    return updated, updated != source


def patch_file(path: Path) -> bool:
    if path.is_symlink() or not path.is_file():
        raise PatchError(f"refusing non-regular plugin file: {path}")
    source = path.read_text(encoding="utf-8")
    first_line = source.splitlines()[0] if source.splitlines() else ""
    is_ucode = "ucode" in first_line or bool(IMPORT_RE.search(source))
    if not is_ucode:
        print(f"patch_gecoosac_rpcd: skipping non-ucode plugin {path}", file=sys.stderr)
        return False
    updated, changed = patch_text(source)
    if not changed:
        print(f"patch_gecoosac_rpcd: already patched {path}", file=sys.stderr)
        return False
    mode = stat.S_IMODE(path.stat().st_mode)
    fd, tmp_name = tempfile.mkstemp(prefix=f".{path.name}.", dir=path.parent)
    try:
        os.fchmod(fd, mode)
        with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as handle:
            handle.write(updated)
        os.replace(tmp_name, path)
    except BaseException:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise
    print(f"patch_gecoosac_rpcd: patched {path}", file=sys.stderr)
    return True


def locate_plugins(package_root: Path) -> list[Path]:
    if package_root.is_file():
        return [package_root]
    if not package_root.exists():
        raise PatchError(f"package root does not exist: {package_root}")
    candidates = sorted(package_root.rglob("luci.gecoosac"))
    if not candidates:
        raise PatchError(f"luci.gecoosac not found under {package_root}")
    return candidates


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("package_root", type=Path, help="cloned luci-app-gecoosac repository root")
    args = parser.parse_args(argv)
    try:
        plugins = locate_plugins(args.package_root)
        patched = sum(1 for plugin in plugins if patch_file(plugin))
        if patched == 0:
            print("patch_gecoosac_rpcd: no ucode patch needed", file=sys.stderr)
        return 0
    except (OSError, UnicodeError, PatchError) as error:
        print(f"ERROR: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())