#!/bin/bash
set -euo pipefail

WRT_ROOT="${1:-./wrt}"
PATCH_DIR="$WRT_ROOT/package/emortal/luci-app-router-tool/patches"
INDEX_UT="$WRT_ROOT/feeds/luci/modules/luci-mod-status/ucode/template/admin_status/index.ut"
WIRELESS_JS="$WRT_ROOT/feeds/luci/modules/luci-mod-network/htdocs/luci-static/resources/view/network/wireless.js"

# Upstream LuCI (immortalwrt/luci 6527a60) added `statusUI = ui;` inside
# admin_status/index.ut and migrated `L.itemlist` -> `ui.itemlist` in
# network/wireless.js, breaking context hunks in VIKINGYFY's
# luci-app-router-tool patches 003 and 004. Adapt them idempotently only when
# the new upstream signatures are present.

PATCH_003="$PATCH_DIR/003-align-overview-port-traffic-counters.patch"
if [ -f "$PATCH_003" ] && [ -f "$INDEX_UT" ] && grep -Fq 'statusUI = ui;' "$INDEX_UT"; then
	python3 - "$PATCH_003" <<'PY'
import sys
from pathlib import Path

path = Path(sys.argv[1])
txt = path.read_text(encoding="utf-8")

old_hunk = """@@ -62,7 +62,7 @@ function renderBadge(icon, title) {
 
 <script>
 \tL.require('ui').then(function(ui) {
-\t\tui.instantiateView('status/index');
+\t\tui.instantiateView('status/index-router-tool');
 \t});
 </script>"""

new_hunk = """@@ -64,7 +64,7 @@ function renderBadge(icon, title) {
 <script>
 \tL.require('ui').then(function(ui) {
 \t\tstatusUI = ui;
-\t\tui.instantiateView('status/index');
+\t\tui.instantiateView('status/index-router-tool');
 \t});
 </script>"""

if new_hunk in txt:
    print("luci-app-router-tool patch 003 already adapted for statusUI = ui;")
elif old_hunk in txt:
    path.write_text(txt.replace(old_hunk, new_hunk, 1), encoding="utf-8")
    print("Updated luci-app-router-tool patch 003 context for upstream LuCI statusUI = ui;")
else:
    print("luci-app-router-tool patch 003 does not match legacy hunk; leaving untouched")
PY
fi

PATCH_004="$PATCH_DIR/004-integrate-wireless-settings.patch"
if [ -f "$PATCH_004" ] && [ -f "$WIRELESS_JS" ] && grep -Fq 'ui.itemlist(node.lastElementChild,' "$WIRELESS_JS"; then
	python3 - "$PATCH_004" <<'PY'
import sys
from pathlib import Path

path = Path(sys.argv[1])
txt = path.read_text(encoding="utf-8")

pairs = [
    ("-\t\tL.itemlist(node.lastElementChild, [", "-\t\tui.itemlist(node.lastElementChild, ["),
    ("-\treturn L.itemlist(E('div'), [", "-\treturn ui.itemlist(E('div'), ["),
    ("+\tL.itemlist(node.lastElementChild, [", "+\tui.itemlist(node.lastElementChild, ["),
    ("+\tconst node = L.itemlist(E('div'), [", "+\tconst node = ui.itemlist(E('div'), ["),
    ("+\t\tnode.appendChild(L.itemlist(E('div'), [", "+\t\tnode.appendChild(ui.itemlist(E('div'), ["),
]

changed = 0
for old, new in pairs:
    if old in txt:
        txt = txt.replace(old, new)
        changed += 1

if changed:
    path.write_text(txt, encoding="utf-8")
    print(f"Updated luci-app-router-tool patch 004 for upstream LuCI ui.itemlist ({changed} replacements)")
else:
    print("luci-app-router-tool patch 004 already adapted or does not match legacy L.itemlist hunk")
PY
fi
