#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "Scripts" / "patch_gecoosac_rpcd.py"

UCODE_FIXTURE = """#!/usr/bin/env ucode
'use strict';

import { popen } from 'fs';
import { init_action, process_list } from 'luci.sys';

function action() {
\treturn init_action('gecoosac', 'restart');
}

function cron() {
\treturn init_action('gecoosac', 'sync_cron');
}

export default { action, cron };
"""

SHELL_FIXTURE = """#!/bin/sh
case "$1" in
\tlist) printf '{ "clear_upload": {} }' ;;
esac
"""


class PatchGecoosacRpcdTest(unittest.TestCase):
    def run_patch(self, path: Path):
        return subprocess.run(
            [sys.executable, str(SCRIPT), str(path)],
            text=True,
            capture_output=True,
            timeout=20,
        )

    def make_plugin(self, directory: Path, text: str) -> Path:
        plugin = directory / "luci-app-gecoosac" / "root" / "usr" / "share" / "rpcd" / "ucode" / "luci.gecoosac"
        plugin.parent.mkdir(parents=True, exist_ok=True)
        plugin.write_text(text)
        plugin.chmod(0o755)
        return plugin

    def test_patches_ucode_plugin_and_is_idempotent(self):
        with tempfile.TemporaryDirectory() as tmp:
            plugin = self.make_plugin(Path(tmp), UCODE_FIXTURE)
            result = self.run_patch(Path(tmp))
            self.assertEqual(result.returncode, 0, result.stderr)
            patched = plugin.read_text()
            self.assertNotIn("init_action, process_list", patched)
            self.assertIn("import { process_list } from 'luci.sys';", patched)
            self.assertIn("function init_action(name, action) {", patched)
            lines = patched.splitlines()
            self.assertEqual(lines[1], "'use strict';")
            self.assertTrue(patched.startswith("#!/usr/bin/env ucode\n'use strict';\n"))
            self.assertGreater(
                patched.index("function init_action(name, action)"),
                patched.index("import { process_list } from 'luci.sys';"),
            )
            self.assertEqual(patched.count("function init_action(name, action)"), 1)
            self.assertEqual(patched.count("init_action('gecoosac'"), 2)
            self.assertEqual(plugin.stat().st_mode & 0o777, 0o755)

            second = self.run_patch(Path(tmp))
            self.assertEqual(second.returncode, 0, second.stderr)
            self.assertEqual(plugin.read_text(), patched)

    def test_shell_rpcd_plugin_is_left_untouched(self):
        with tempfile.TemporaryDirectory() as tmp:
            plugin = self.make_plugin(Path(tmp), SHELL_FIXTURE)
            result = self.run_patch(Path(tmp))
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(plugin.read_text(), SHELL_FIXTURE)

    def test_unexpected_ucode_plugin_fails_closed(self):
        with tempfile.TemporaryDirectory() as tmp:
            original = UCODE_FIXTURE.replace(
                "import { init_action, process_list } from 'luci.sys';",
                "import { process_list } from 'luci.sys';",
            )
            plugin = self.make_plugin(Path(tmp), original)
            result = self.run_patch(Path(tmp))
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(plugin.read_text(), original)

    def test_missing_popen_import_fails_closed(self):
        with tempfile.TemporaryDirectory() as tmp:
            original = UCODE_FIXTURE.replace("import { popen } from 'fs';", "// no fs import")
            plugin = self.make_plugin(Path(tmp), original)
            result = self.run_patch(Path(tmp))
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("popen", result.stderr)
            self.assertEqual(plugin.read_text(), original)


if __name__ == "__main__":
    unittest.main(verbosity=2)