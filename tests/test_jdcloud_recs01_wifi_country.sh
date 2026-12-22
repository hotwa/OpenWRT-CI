#!/usr/bin/env bash
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HOOK="$ROOT_DIR/files/etc/uci-defaults/99-jdcloud-re-ss-01-wifi-country"
[ -x "$HOOK" ] || { echo "missing executable RE-SS-01 wifi country hook"; exit 1; }
sh -n "$HOOK"
python3 "$ROOT_DIR/tests/test_jdcloud_recs01_wifi_country.py"
echo "JDCloud RE-SS-01 WiFi country hook passed"
