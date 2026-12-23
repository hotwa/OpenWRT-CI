#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FIXER="$ROOT_DIR/Scripts/fix_luci_app_router_tool_patch.sh"

bash -n "$FIXER"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

PATCH_DIR="$TMP/package/emortal/luci-app-router-tool/patches"
UT_DIR="$TMP/feeds/luci/modules/luci-mod-status/ucode/template/admin_status"
TARGET_DIR="$TMP/work/root/usr/share/ucode/luci/template/admin_status"
mkdir -p "$PATCH_DIR" "$UT_DIR" "$TARGET_DIR"

# Synthetic admin_status/index.ut matching upstream LuCI with `statusUI = ui;`
cat > "$UT_DIR/index.ut" <<'UTEOF'
<script>
	L.require('ui').then(function(ui) {
		statusUI = ui;
		ui.instantiateView('status/index');
	});
</script>
UTEOF

# Place 63 blank lines before `<script>` so hunk offset matches real file
python3 - "$TARGET_DIR/overview-router-tool.ut" <<'PY'
import sys
from pathlib import Path
lines = ["// line\n"] * 64 + [
    "<script>\n",
    "\tL.require('ui').then(function(ui) {\n",
    "\t\tstatusUI = ui;\n",
    "\t\tui.instantiateView('status/index');\n",
    "\t});\n",
    "</script>\n",
    "\n",
]
Path(sys.argv[1]).write_text("".join(lines), encoding="utf-8")
PY

PATCH_FILE="$PATCH_DIR/003-align-overview-port-traffic-counters.patch"
cat > "$PATCH_FILE" <<'PEOF'
--- a/root/usr/share/ucode/luci/template/admin_status/overview-router-tool.ut
+++ b/root/usr/share/ucode/luci/template/admin_status/overview-router-tool.ut
@@ -62,7 +62,7 @@ function renderBadge(icon, title) {
 
 <script>
 	L.require('ui').then(function(ui) {
-		ui.instantiateView('status/index');
+		ui.instantiateView('status/index-router-tool');
 	});
 </script>
 
PEOF

# 1) Fixer updates patch cleanly and is idempotent
"$FIXER" "$TMP"
grep -Fq '		statusUI = ui;' "$PATCH_FILE"
"$FIXER" "$TMP"

# 2) Updated patch applies cleanly with zero fuzz
(cd "$TMP/work" && patch -p1 --dry-run -F0 < "$PATCH_FILE") >/dev/null

# 3) Legacy LuCI without `statusUI = ui;` is left untouched
cat > "$PATCH_FILE" <<'PEOF'
--- a/root/usr/share/ucode/luci/template/admin_status/overview-router-tool.ut
+++ b/root/usr/share/ucode/luci/template/admin_status/overview-router-tool.ut
@@ -62,7 +62,7 @@ function renderBadge(icon, title) {
 
 <script>
 	L.require('ui').then(function(ui) {
-		ui.instantiateView('status/index');
+		ui.instantiateView('status/index-router-tool');
 	});
 </script>
 
PEOF
printf '<script>\n\tL.require(\x27ui\x27).then(function(ui) {\n\t\tui.instantiateView(\x27status/index\x27);\n\t});\n</script>\n' > "$UT_DIR/index.ut"
"$FIXER" "$TMP"
! grep -Fq 'statusUI = ui;' "$PATCH_FILE"

echo "PASS: test_fix_luci_app_router_tool_patch.sh"
