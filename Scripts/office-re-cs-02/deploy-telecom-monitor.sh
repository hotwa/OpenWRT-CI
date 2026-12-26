#!/bin/sh
# Deploy Cp0204/ChinaTelecomMonitor on RE-CS-02 (cs02-11) bound strictly to
# tailscale0 IPv4 so carrier query credentials and JSON API are never exposed
# on LAN/WAN or public Internet.
set -eu

IMAGE="${TELECOM_MONITOR_IMAGE:-docker.io/cp0204/chinatelecommonitor:main}"
CONTAINER_NAME="${TELECOM_MONITOR_NAME:-china-telecom-monitor}"
DATA_DIR="${TELECOM_MONITOR_DATA_DIR:-/data/telecom-monitor}"
PORT="${TELECOM_MONITOR_PORT:-10000}"
NERDCTL_ARGS="--address /run/containerd/containerd.sock --data-root /data/containerd/nerdctl"

board="$(cat /tmp/sysinfo/board_name 2>/dev/null || true)"
if [ "$board" != jdcloud,re-cs-02 ]; then
	echo "ERROR: ChinaTelecomMonitor host deployment is restricted to jdcloud,re-cs-02 (got: ${board:-unknown})" >&2
	exit 1
fi

ts_ip="${TELECOM_MONITOR_BIND_IP:-$(ip -4 -o addr show dev tailscale0 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | grep '^100\.64\.' | head -n 1 || true)}"
case "$ts_ip" in
	100.64.*|100.65.*|100.66.*|100.67.*|100.68.*|100.69.*|100.7[0-9].*|100.8[0-9].*|100.9[0-9].*|100.1[01][0-9].*|100.12[0-7].*) ;;
	*)
		echo "ERROR: refusing non-Tailnet bind IP: ${ts_ip:-empty} (must be 100.64.0.0/10)" >&2
		exit 1
		;;
esac

mkdir -p -m 700 "$DATA_DIR/config"
if [ ! -f "$DATA_DIR/config/config.yaml" ] && [ ! -f "$DATA_DIR/config/config.json" ]; then
	cat > "$DATA_DIR/config/README.txt" <<'EOF'
Place your ChinaTelecomMonitor configuration locally inside this 0700 directory
(never commit phone numbers, service passwords, or tokens into Git).
Reference: https://github.com/Cp0204/ChinaTelecomMonitor
EOF
	chmod 600 "$DATA_DIR/config/README.txt"
fi

# shellcheck disable=SC2086
nerdctl $NERDCTL_ARGS pull "$IMAGE"
# shellcheck disable=SC2086
nerdctl $NERDCTL_ARGS rm -f "$CONTAINER_NAME" >/dev/null 2>&1 || true
# shellcheck disable=SC2086
nerdctl $NERDCTL_ARGS run -d \
	--name "$CONTAINER_NAME" \
	--restart unless-stopped \
	-p "${ts_ip}:${PORT}:10000" \
	-v "$DATA_DIR/config:/app/config" \
	"$IMAGE"

echo "ChinaTelecomMonitor deployed on Tailnet endpoint http://${ts_ip}:${PORT}/summary"
