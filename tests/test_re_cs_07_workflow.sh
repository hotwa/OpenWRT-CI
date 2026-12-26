#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CORE="$ROOT_DIR/.github/workflows/WRT-CORE.yml"
DEDICATED="$ROOT_DIR/.github/workflows/RE-CS-07-BUILD.yml"

[ -f "$CORE" ] || { echo "missing WRT-CORE workflow"; exit 1; }
[ -f "$DEDICATED" ] || { echo "missing RE-CS-07 dedicated workflow"; exit 1; }

grep -Fq 'WRT_BUILD_ONLY:' "$CORE"
grep -Fq 'WRT_EXPECTED_DEVICE:' "$CORE"
grep -Fq 'WRT_BUILD_ONLY: ${{inputs.WRT_BUILD_ONLY}}' "$CORE"
grep -Fq 'WRT_EXPECTED_DEVICE: ${{inputs.WRT_EXPECTED_DEVICE}}' "$CORE"
grep -Fq "if: inputs.WRT_EXPECTED_DEVICE != ''" "$CORE"
grep -Fq "if: inputs.WRT_ENCRYPT_ARTIFACT != true && env.WRT_PRIVATE_BUILD != 'true' && env.WRT_BUILD_ONLY != 'true' && env.WRT_TEST != 'true'" "$CORE"
grep -Fq 'mkdir -p ./wrt/files' "$CORE"
for runtime_fetch in fetch_node_runtime.sh fetch_multica_runtime.sh; do
	grep -Fq "$runtime_fetch \"\$GITHUB_WORKSPACE/wrt/files\"" "$CORE" || {
		echo "$runtime_fetch is not given the explicit firmware overlay target"
		exit 1
	}
done

if grep -Eq '(defconfig|stage)[[:space:]]+\+' "$CORE"; then
	echo "WRT-CORE contains a literal plus concatenated to a guard command"
	exit 1
fi

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

extract_run_block() {
	local step_name="$1" output="$2"
	awk -v wanted="      - name: $step_name" '
		$0 == wanted { in_step = 1; next }
		in_step && $0 == "        run: |" { in_run = 1; next }
		in_run && /^      - name:/ { exit }
		in_run && /^          / { sub(/^          /, ""); print; next }
		in_run && /^[[:space:]]*$/ { print ""; next }
		in_run { exit }
	' "$CORE" >"$output"
	[ -s "$output" ] || {
		echo "could not extract run block for $step_name"
		exit 1
	}
}

extract_run_block 'Guard Expected Device Config' "$WORK_DIR/guard-config.sh"
extract_run_block 'Package Firmware' "$WORK_DIR/package-firmware.sh"
bash -n "$WORK_DIR/guard-config.sh"
bash -n "$WORK_DIR/package-firmware.sh"
grep -Fq 'GuardReCs07Artifact.sh" defconfig \' "$WORK_DIR/guard-config.sh"
grep -Fq 'GuardReCs07Artifact.sh" stage \' "$WORK_DIR/package-firmware.sh"

grep -Fq 'name: RE-CS-07 Build Only' "$DEDICATED"
grep -Fq 'workflow_dispatch:' "$DEDICATED"
grep -Fq 'actions: read' "$DEDICATED"
grep -Fq 'contents: write' "$DEDICATED"
grep -Fq 'WRT_CONFIG: IPQ60XX-RE-CS-07-NOWIFI' "$DEDICATED"
grep -Fq 'WRT_REPO: https://github.com/VIKINGYFY/immortalwrt.git' "$DEDICATED"
grep -Fq 'WRT_BRANCH: owrt' "$DEDICATED"
grep -Fq 'WRT_COMMIT: 5670379077cfb33e56e15f68000625b8cff81773' "$DEDICATED"
grep -Fq 'WRT_BUILD_ONLY: true' "$DEDICATED"
grep -Fq 'WRT_ENCRYPT_ARTIFACT: true' "$DEDICATED"
grep -Fq 'WRT_EXPECTED_DEVICE: jdcloud_re-cs-07' "$DEDICATED"
grep -Fq 'WRT_REQUIRED_DEVICE: jdcloud_re-cs-07' "$DEDICATED"
grep -Fq 'WRT_EMMC_DATA_PROVISIONING: true' "$DEDICATED"

grep -Eq '^[[:space:]]*secrets:$' "$DEDICATED"
! grep -Fq 'secrets: inherit' "$DEDICATED"
grep -Fq 'WRT_IP: ${{ inputs.LAN_IP || '\''192.168.10.1'\'' }}' "$DEDICATED"

echo "RE-CS-07 workflow guards passed"
