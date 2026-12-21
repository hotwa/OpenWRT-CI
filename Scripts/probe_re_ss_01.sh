#!/bin/sh
set -eu
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
exec "$SCRIPT_DIR/fleet_resource_probe.sh" --device re-ss-01 "$@"
