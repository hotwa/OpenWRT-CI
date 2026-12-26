#!/bin/sh
# Stage CPE-5G S13-only Tailscale Serve TCP 6677 auto-restore overlay.
# Never modifies firewall, DNAT, mwan3, routing table 5, Nikki, Lucky, or
# non-S13 devices (including sibling RE-SS-01 ss01-12).
set -eu

[ "$#" -ge 2 ] && [ "$#" -le 3 ] || {
	echo 'usage: ConfigureCpeTailnetUdx.sh <overlay> <true|false> [expected_hostname]' >&2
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
				echo "cpe5g-tailnet-udx: invalid expected hostname '$EXPECTED_HOSTNAME' (must match cpe-5g-s<num>)" >&2
				exit 1
				;;
		esac
		;;
	*)
		echo "cpe5g-tailnet-udx: refusing non-CPE expected hostname '$EXPECTED_HOSTNAME'" >&2
		exit 1
		;;
esac

[ -x "$FILES/usr/libexec/cpe5g-mwan3-gated-reconcile" ] || {
	echo 'cpe5g-tailnet-udx requires the CPE-5G B network overlay' >&2
	exit 1
}

SOURCE="$(CDPATH= cd -- "$(dirname "$0")/cpe5g-tailnet-udx" && pwd)"
mkdir -p \
	"$FILES/etc/config" \
	"$FILES/etc/init.d" \
	"$FILES/etc/uci-defaults" \
	"$FILES/etc/hotplug.d/iface" \
	"$FILES/lib/upgrade/keep.d" \
	"$FILES/usr/libexec"

cp -f "$SOURCE/worker.sh" "$FILES/usr/libexec/cpe5g-tailnet-udx"

cat > "$FILES/etc/config/cpe5g_tailnet_udx" <<EOF
config service 'main'
	option enabled '1'
	option expected_hostname '${EXPECTED_HOSTNAME}'
	option expected_board 'jdcloud,re-ss-01'
	option listen_port '6677'
	option target '192.168.66.1:6677'
	option target_dev 'usb0'
	option original_tailnet_ip '100.64.0.53'
	option retry_interval '15'
	option max_retries '20'
	option probe_timeout '5'
	option state_file '/data/tailscale/tailscaled.state'
	option ready_file '/var/run/tailscale-state-persist.ready'
	option data_root '/data'
EOF

cat > "$FILES/etc/init.d/cpe5g-tailnet-udx" <<'EOF'
#!/bin/sh /etc/rc.common
# Runs after S19emmc-data-provision, S90data-runtime,
# S96tailscale-state-persist, and S98headscale-auto-enroll.
# Bounded non-blocking worker so boot is never stalled by USB/Tailnet delay.
USE_PROCD=1
START=99
STOP=10

start_service() {
	enabled="$(uci -q get cpe5g_tailnet_udx.main.enabled 2>/dev/null || echo 1)"
	case "$enabled" in
		1|true|yes|on|enabled) ;;
		*) return 0 ;;
	esac
	procd_open_instance
	procd_set_param command /usr/libexec/cpe5g-tailnet-udx daemon
	procd_set_param stdout 1
	procd_set_param stderr 1
	procd_set_param term_timeout 5
	procd_close_instance
}

reload_service() {
	start
}
EOF

cat > "$FILES/etc/uci-defaults/99-cpe5g-tailnet-udx" <<'EOF'
#!/bin/sh
[ -x /etc/init.d/cpe5g-tailnet-udx ] || exit 0
/etc/init.d/cpe5g-tailnet-udx enable >/dev/null 2>&1 || true
/etc/init.d/cpe5g-tailnet-udx start >/dev/null 2>&1 || true
exit 0
EOF

cat > "$FILES/etc/hotplug.d/iface/99-cpe5g-tailnet-udx" <<'EOF'
#!/bin/sh
# Re-check Tailscale Serve TCP 6677 on delayed usb0/5G/tailscale ifup.
[ "${ACTION:-}" = "ifup" ] || exit 0
case "${DEVICE:-}${INTERFACE:-}" in
	*usb0*|*5G*|*tailscale*) ;;
	*) exit 0 ;;
esac
[ -x /etc/init.d/cpe5g-tailnet-udx ] || exit 0
/etc/init.d/cpe5g-tailnet-udx start >/dev/null 2>&1 &
EOF

cat > "$FILES/lib/upgrade/keep.d/cpe5g-tailnet-udx" <<'EOF'
/etc/config/cpe5g_tailnet_udx
EOF

chmod 755 \
	"$FILES/usr/libexec/cpe5g-tailnet-udx" \
	"$FILES/etc/init.d/cpe5g-tailnet-udx" \
	"$FILES/etc/uci-defaults/99-cpe5g-tailnet-udx" \
	"$FILES/etc/hotplug.d/iface/99-cpe5g-tailnet-udx"

echo "cpe5g-tailnet-udx: staged private Tailscale Serve TCP 6677 restore for ${EXPECTED_HOSTNAME}"
