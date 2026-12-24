#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORKFLOW="$ROOT_DIR/.github/workflows/WRT-CORE.yml"
HANDLES_SH="$ROOT_DIR/Scripts/Handles.sh"
URL_DEFAULTS="$ROOT_DIR/files/etc/uci-defaults/98-nikki-geodata-url-defaults"

[ -f "$WORKFLOW" ] || { echo "missing WRT-CORE workflow"; exit 1; }
[ -f "$HANDLES_SH" ] || { echo "missing Handles.sh"; exit 1; }

grep -q 'mkdir -p "\$GITHUB_WORKSPACE/files/etc/nikki/run"' "$HANDLES_SH" || {
  echo "Handles.sh does not create the Nikki geodata staging directory"
  exit 1
}

grep -q 'https://cdn.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/geoip.dat' "$HANDLES_SH" || {
  echo "Handles.sh does not download geoip.dat from jsDelivr"
  exit 1
}

grep -q 'https://cdn.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/geosite.dat' "$HANDLES_SH" || {
  echo "Handles.sh does not download geosite.dat from jsDelivr"
  exit 1
}

grep -q 'https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/geoip.metadb' "$HANDLES_SH" || {
  echo "Handles.sh does not download geoip.metadb from GitHub"
  exit 1
}

grep -q '\$GITHUB_WORKSPACE/files/etc/nikki/run/geoip.dat' "$HANDLES_SH" || {
  echo "Handles.sh does not stage geoip.dat into files/etc/nikki/run"
  exit 1
}

grep -q '\$GITHUB_WORKSPACE/files/etc/nikki/run/geosite.dat' "$HANDLES_SH" || {
  echo "Handles.sh does not stage geosite.dat into files/etc/nikki/run"
  exit 1
}

grep -q '\$GITHUB_WORKSPACE/files/etc/nikki/run/geoip.metadb' "$HANDLES_SH" || {
  echo "Handles.sh does not stage geoip.metadb into files/etc/nikki/run"
  exit 1
}

grep -Fq 'ZASHBOARD_VERSION="v3.30.0"' "$HANDLES_SH" || {
  echo "Handles.sh does not pin Zashboard v3.30.0"
  exit 1
}
grep -Fq 'https://github.com/Zephyruso/zashboard/releases/download/${ZASHBOARD_VERSION}/dist-cdn-fonts.zip' "$HANDLES_SH" || {
  echo "Handles.sh does not pin official Zashboard dist-cdn-fonts.zip release URL"
  exit 1
}
grep -Fq 'ZASHBOARD_SHA256="eb701f407523740cd725d5e4e737af7965d4d812eb23fc34d065e0cd06b7366e"' "$HANDLES_SH" || {
  echo "Handles.sh does not verify the pinned Zashboard v3.30.0 SHA256"
  exit 1
}
grep -Fq 'preload_nikki_zashboard' "$HANDLES_SH" || {
  echo "Handles.sh does not invoke preload_nikki_zashboard"
  exit 1
}

# Behavioral extraction test for preload_nikki_zashboard (dist/ prefix stripping + SHA256 fail-closed)
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/ws/wrt/package" "$tmp/mockbin"

python3 - "$tmp/fake-zashboard.zip" <<'PY'
from pathlib import Path
import sys
import zipfile

zp = Path(sys.argv[1])
with zipfile.ZipFile(zp, "w") as zf:
    zf.writestr("dist/index.html", "<!doctype html><title>zashboard</title>\n")
    zf.writestr("dist/assets/app.js", "console.log('ok');\n")
PY
FAKE_SHA="$(sha256sum "$tmp/fake-zashboard.zip" | awk '{print $1}')"

cat > "$tmp/mockbin/curl" <<SH
#!/bin/sh
out=""
while [ "\$#" -gt 0 ]; do
  if [ "\$1" = "-o" ]; then out="\$2"; shift 2; continue; fi
  shift
done
cp "$tmp/fake-zashboard.zip" "\$out"
SH
chmod +x "$tmp/mockbin/curl"

FUNC_BODY="$(awk '/^ZASHBOARD_VERSION=/{flag=1} flag{print} /^}$/ && flag && seen_func{exit} /^preload_nikki_zashboard\(\)/{seen_func=1}' "$HANDLES_SH")"

(
  export PATH="$tmp/mockbin:$PATH"
  export GITHUB_WORKSPACE="$tmp/ws"
  PKG_PATH="$tmp/ws/wrt/package"
  retry_cmd() { shift 2; "$@"; }
  eval "$FUNC_BODY"
  ZASHBOARD_SHA256="$FAKE_SHA"
  preload_nikki_zashboard >/dev/null
)
[ -f "$tmp/ws/files/etc/nikki/run/ui/index.html" ] || {
  echo "preload_nikki_zashboard did not strip dist/ into files/etc/nikki/run/ui/index.html"
  exit 1
}
[ -f "$tmp/ws/files/etc/nikki/run/ui/assets/app.js" ] || {
  echo "preload_nikki_zashboard did not preserve nested assets/"
  exit 1
}
[ ! -d "$tmp/ws/files/etc/nikki/run/ui/dist" ] || {
  echo "preload_nikki_zashboard left extra nested dist/ directory"
  exit 1
}

# Bad SHA-256 must fail closed
if (
  export PATH="$tmp/mockbin:$PATH"
  export GITHUB_WORKSPACE="$tmp/ws-bad"
  mkdir -p "$GITHUB_WORKSPACE/wrt/package"
  PKG_PATH="$GITHUB_WORKSPACE/wrt/package"
  retry_cmd() { shift 2; "$@"; }
  eval "$FUNC_BODY"
  ZASHBOARD_SHA256="0000000000000000000000000000000000000000000000000000000000000000"
  preload_nikki_zashboard >/dev/null 2>&1
); then
  echo "preload_nikki_zashboard accepted mismatched SHA256"
  exit 1
fi

grep -q 'mkdir -p ./wrt/files' "$WORKFLOW" || {
  echo "WRT-CORE.yml does not create the OpenWrt files overlay directory"
  exit 1
}

grep -q 'cp -rf ./files/. ./wrt/files/' "$WORKFLOW" || {
  echo "WRT-CORE.yml does not copy repository files overlays into ./wrt/files"
  exit 1
}

[ -x "$URL_DEFAULTS" ] || { echo "missing Nikki geodata UCI defaults"; exit 1; }
sh -n "$URL_DEFAULTS"
for option in geoip_dat_url geosite_url geoip_asn_url; do
  grep -q "nikki.mixin.$option" "$URL_DEFAULTS" || { echo "missing Nikki UCI default: $option"; exit 1; }
done
grep -q "https://cdn.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/GeoLite2-ASN.mmdb" "$URL_DEFAULTS" || { echo "missing jsDelivr ASN UCI default"; exit 1; }
! grep -Fq "gitea.jmsu.top" "$HANDLES_SH" "$URL_DEFAULTS" || { echo "Nikki geodata must not use gitea.jmsu.top"; exit 1; }

echo "nikki geodata and zashboard v3.30.0 preload test passed"
