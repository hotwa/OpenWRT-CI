#!/bin/sh
# Stage CPE-5G S13-only event-driven Nikki gate:
# run Nikki only when wired wan is online (mwan3track connected + ubus up);
# stop Nikki when only usb0 (5G SIM) is active.
# Never affects non-S13 devices (including sibling RE-SS-01 ss01-12) or Config/GENERAL.txt.
set -eu

[ "$#" -ge 2 ] && [ "$#" -le 3 ] || {
	echo 'usage: ConfigureCpeNikkiWanSync.sh <overlay> <true|false> [expected_hostname]' >&2
	exit 1
}

FILES="$1"
ENABLE="$2"
EXPECTED_HOSTNAME="${3:-cpe-5g-s13}"

case "$ENABLE" in
	true|false) ;;
	*) echo "invalid enable flag: $ENABLE" >&2; exit 1 ;;
esac

[ -d "$FILES" ] || { echo "missing overlay directory: $FILES" >&2; exit 1; }
[ "$ENABLE" = true ] || exit 0

case "$EXPECTED_HOSTNAME" in
	cpe-5g-s[0-9]*)
		rest="${EXPECTED_HOSTNAME#cpe-5g-s}"
		case "$rest" in
			''|*[!0-9]*)
				echo "cpe5g-nikki-wan-sync: invalid expected hostname '$EXPECTED_HOSTNAME' (must match cpe-5g-s<num>)" >&2
				exit 1
				;;
		esac
		;;
	*)
		echo "cpe5g-nikki-wan-sync: refusing non-CPE expected hostname '$EXPECTED_HOSTNAME'" >&2
		exit 1
		;;
esac

[ -x "$FILES/usr/libexec/cpe5g-mwan3-gated-reconcile" ] || {
	echo 'cpe5g-nikki-wan-sync requires the CPE-5G B network overlay' >&2
	exit 1
}

SOURCE="$(CDPATH= cd -- "$(dirname "$0")/cpe5g-nikki-wan-sync" && pwd)"
mkdir -p \
	"$FILES/etc/config" \
	"$FILES/etc/uci-defaults" \
	"$FILES/lib/upgrade/keep.d" \
	"$FILES/usr/sbin"

cp -f "$SOURCE/sync.sh" "$FILES/usr/sbin/cpe5g-nikki-wan-sync"

cat > "$FILES/etc/config/cpe5g_nikki_wan_sync" <<EOF
config service 'main'
	option enabled '1'
	option expected_hostname '${EXPECTED_HOSTNAME}'
	option expected_board 'jdcloud,re-ss-01'
	option connect_debounce '5'
EOF

cat > "$FILES/etc/mwan3.user" <<'EOF'
#!/bin/sh
#
# This file is interpreted as shell script.
# Put your custom mwan3 action here, they will
# be executed with each netifd hotplug interface event
# on interfaces for which mwan3 is enabled.
#
# cpe-5g-s13 smart Nikki gate:
# Run Nikki ONLY when wired wan is online (mwan3track connected + ubus up);
# stop Nikki immediately when wan disconnects or only usb0 (5G SIM) is active.
# Always run asynchronously so 16-mwan3-user never blocks procd_lock.

[ "${INTERFACE:-}" = "wan" ] || exit 0
case "${ACTION:-}" in
	connected|disconnected|ifdown)
		if [ -x /usr/sbin/cpe5g-nikki-wan-sync ]; then
			/usr/sbin/cpe5g-nikki-wan-sync "$ACTION" </dev/null >/dev/null 2>&1 &
		fi
		;;
esac
exit 0
EOF

cat > "$FILES/etc/uci-defaults/99-cpe5g-nikki-wan-sync" <<'EOF'
#!/bin/sh
# Keep Nikki disabled at boot so usb0 5G never pays for idle mihomo polling
# before mwan3track confirms wired wan is online.
if [ -x /etc/init.d/nikki ]; then
	/etc/init.d/nikki disable >/dev/null 2>&1 || true
fi
if [ -x /etc/init.d/nikki-subscription-sync ]; then
	/etc/init.d/nikki-subscription-sync disable >/dev/null 2>&1 || true
fi
if command -v uci >/dev/null 2>&1 && [ "$(uci -q get nikki.config.enabled 2>/dev/null || echo 0)" = "1" ]; then
	uci set nikki.config.enabled='0'
	uci commit nikki
fi
exit 0
EOF

cat > "$FILES/lib/upgrade/keep.d/cpe5g-nikki-wan-sync" <<'EOF'
/etc/config/cpe5g_nikki_wan_sync
EOF

chmod 755 \
	"$FILES/usr/sbin/cpe5g-nikki-wan-sync" \
	"$FILES/etc/mwan3.user" \
	"$FILES/etc/uci-defaults/99-cpe5g-nikki-wan-sync"

echo "cpe5g-nikki-wan-sync: staged WAN-only Nikki gate for ${EXPECTED_HOSTNAME}"
