#!/bin/sh
# Non-destructive post-boot acceptance checker for approved test device.
# Checks SSH, LuCI, OpenWrt-MCP loopback health/401, /data mount, Pi/Multica,
# and Magpie connectivity.  Does NOT flash or modify router configuration.
set -eu

HOST=""
DEVICE=""
CHECK_PICOCLAW=0
MAGPIE_URL="http://127.0.0.1:3425/v1/models"

usage() {
	cat <<'EOF'
Usage: fleet_acceptance_check.sh --host <ip-or-fqdn> --device <re-ss-01|re-cs-07|re-cs-02> [--check-picoclaw]
EOF
}

while [ $# -gt 0 ]; do
	case "$1" in
		--host) HOST="$2"; shift 2 ;;
		--device) DEVICE="$2"; shift 2 ;;
		--check-picoclaw) CHECK_PICOCLAW=1; shift ;;
		--help|-h) usage; exit 0 ;;
		*) echo "Unknown arg: $1" >&2; usage >&2; exit 2 ;;
	esac
done

[ -n "$HOST" ] && [ -n "$DEVICE" ] || { usage >&2; exit 2; }

echo "=== Read-only acceptance check: device=$DEVICE host=$HOST ==="
ssh -o BatchMode=yes -o ConnectTimeout=10 "root@$HOST" "
set -eu
echo '[1] Board & Kernel:'
cat /tmp/sysinfo/board_name 2>/dev/null || true
uname -a
echo '[2] /data mount check:'
awk '\$2 == "/data" {print}' /proc/mounts
echo '[3] LuCI local check:'
curl -s -o /dev/null -w 'LuCI HTTP: %{http_code}
' http://127.0.0.1/cgi-bin/luci/ || true
echo '[4] OpenWrt-MCP health & unauth 401:'
curl -fsS --max-time 5 http://127.0.0.1:8730/health || echo 'WARN: openwrt-mcp /health unreachable'
code=\$(curl -s --max-time 5 -o /dev/null -w '%{http_code}' -X POST http://127.0.0.1:8730/mcp || echo 000)
echo "MCP unauth HTTP: \$code"
echo '[5] Pi & Multica:'
[ -L /root/.pi ] && ls -ld /root/.pi || echo 'WARN: /root/.pi symlink missing'
pgrep -fa multica || echo 'INFO: multica not running'
command -v pi >/dev/null 2>&1 && echo 'pi CLI present' || echo 'WARN: pi CLI missing'
echo '[6] Magpie:'
curl -fsS --max-time 5 -o /dev/null -w 'Magpie /v1/models HTTP: %{http_code}
' '$MAGPIE_URL' || echo 'WARN: Magpie unreachable'
if [ '$CHECK_PICOCLAW' -eq 1 ]; then
	echo '[7] PicoClaw:'
	[ -x /usr/bin/picoclaw ] && /usr/bin/picoclaw version || echo 'WARN: picoclaw binary missing'
	pgrep -fa 'picoclaw gateway' || echo 'INFO: picoclaw gateway stopped (expected fail-closed when no model configured)'
fi
"
