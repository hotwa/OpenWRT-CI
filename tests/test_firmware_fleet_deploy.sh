#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT_DIR/Scripts/FirmwareFleetDeploy.sh"
INVENTORY="$ROOT_DIR/Config/firmware-fleet.json"
CD_WORKFLOW="$ROOT_DIR/.github/workflows/FIRMWARE-FLEET-CD.yml"
SPACE_GUARD="$ROOT_DIR/files/usr/sbin/openwrt-upgrade-space"
SPACE_INIT="$ROOT_DIR/files/etc/init.d/upgrade-tmp-capacity"

[ -x "$SCRIPT" ] || { echo "firmware fleet deploy script is not executable" >&2; exit 1; }
[ -f "$INVENTORY" ] || { echo "firmware fleet inventory is missing" >&2; exit 1; }
[ -f "$CD_WORKFLOW" ] || { echo "default-off fleet CD workflow is missing" >&2; exit 1; }
[ -x "$SPACE_GUARD" ] || { echo "firmware upgrade-space guard is missing or not executable" >&2; exit 1; }
[ -x "$SPACE_INIT" ] || { echo "firmware upgrade tmpfs init service is missing or not executable" >&2; exit 1; }
bash -n "$SCRIPT"
# --help/-h must be read-only usage on stdout with exit code 0; unknown
# subcommands must keep usage on stderr with exit code 2.
HELP_WORK="$(mktemp -d)"
for help_flag in --help -h; do
	if ! (cd "$HELP_WORK" && bash "$SCRIPT" "$help_flag") >"$HELP_WORK/help.out" 2>"$HELP_WORK/help.err"; then
		echo "$help_flag did not exit 0" >&2
		exit 1
	fi
	[ ! -s "$HELP_WORK/help.err" ] || { echo "$help_flag wrote to stderr" >&2; exit 1; }
	grep -Fq 'Usage:' "$HELP_WORK/help.out" || { echo "$help_flag did not print usage" >&2; exit 1; }
	for subcmd in validate-inventory validate-run preflight fetch-verify upgrade; do
		grep -Fq "FirmwareFleetDeploy.sh $subcmd" "$HELP_WORK/help.out" || {
			echo "$help_flag usage is missing $subcmd" >&2
			exit 1
		}
	done
	for entry in "$HELP_WORK"/*; do
		[ -e "$entry" ] || continue
		case "$(basename "$entry")" in
			help.out|help.err) ;;
			*) echo "$help_flag had filesystem side effects: $entry" >&2; exit 1 ;;
		esac
	done
	rm -f "$HELP_WORK/help.out" "$HELP_WORK/help.err"
done

set +e
bash "$SCRIPT" unknown-subcommand >"$HELP_WORK/help.out" 2>"$HELP_WORK/help.err"
UNKNOWN_RC=$?
set -e
[ "$UNKNOWN_RC" -eq 2 ] || { echo "unknown subcommand exited $UNKNOWN_RC, expected 2" >&2; exit 1; }
[ ! -s "$HELP_WORK/help.out" ] || { echo "unknown subcommand wrote usage to stdout" >&2; exit 1; }
grep -Fq 'Usage:' "$HELP_WORK/help.err" || { echo "unknown subcommand did not print usage to stderr" >&2; exit 1; }
rm -rf "$HELP_WORK"
sh -n "$SPACE_GUARD"
sh -n "$SPACE_INIT"
grep -Fq 'jdcloud,re-ss-01)' "$SPACE_GUARD"
grep -Fq 'size=576m /tmp' "$SPACE_GUARD"
grep -Fq 'allocation_kib + config_kib + 98304' "$SPACE_GUARD"
grep -Fq 'MemAvailable=' "$SPACE_GUARD"
grep -Fq 'openwrt-upgrade-space prepare' "$SPACE_INIT"
grep -Fq 'guard_remote="$remote_path.space-check"' "$SCRIPT"
grep -Fq 'remote upgrade-space guard checksum mismatch' "$SCRIPT"
grep -Fq 'cat /etc/openwrt-ci/firmware-commit' "$SCRIPT"
grep -Fq '[ "$boot_commit" = "$expected_commit" ]' "$SCRIPT"

# The remote space guard must run after checksum verification but before either
# sysupgrade's image test or the mutating upgrade command.
space_first_line="$(grep -nF "\$guard_remote' check '\$remote_path" "$SCRIPT" | head -n 1 | cut -d: -f1)"
test_line="$(grep -nF 'sysupgrade -T' "$SCRIPT" | cut -d: -f1)"
space_last_line="$(grep -nF "\$guard_remote' check '\$verified_path" "$SCRIPT" | tail -n 1 | cut -d: -f1)"
upgrade_line="$(grep -nF "exec sysupgrade -f '\$backup_tar' '\$verified_path'" "$SCRIPT" | cut -d: -f1)"
[ "$space_first_line" -lt "$test_line" ] && [ "$test_line" -lt "$space_last_line" ] && [ "$space_last_line" -lt "$upgrade_line" ]
[ "$(grep -Fc "\$guard_remote' check '\$remote_path" "$SCRIPT")" -eq 1 ]

grep -Fq 'verified tmp image checksum mismatch' "$SCRIPT"
grep -Fq 'cpe5g-lucky-origin cpe6-route-audit-bootstrap edge-guard-cellular-keepalive cpe-esa-origin lucky haproxy' "$SCRIPT"
grep -Fq 'sysupgrade -b "$BACKUP_TAR"' "$SCRIPT"
grep -Fq "sysupgrade -l | grep -Ev '^/?data/'" "$SCRIPT"
grep -Fq '|| return 1' "$SCRIPT"
grep -Fq "nohup sh -c \\\"sleep 2; exec sysupgrade -f '\$backup_tar' '\$verified_path'\\\"" "$SCRIPT"
bash "$SCRIPT" validate-inventory --inventory "$INVENTORY" >/dev/null
# shellcheck source=/dev/null
. "$SCRIPT"

# Verify approved canary-first serial rollout order for `all`.
ROLLOUT_ORDER="$(records_for_target "$INVENTORY" all | jq -r '.id' | paste -sd ',' -)"
[ "$ROLLOUT_ORDER" = "cs07-10,ss01-12,cs02-11,cpe-5g-s13" ] || {
	echo "unexpected rollout order for all: $ROLLOUT_ORDER" >&2
	exit 1
}
CUSTOM_ORDER="$(records_for_target "$INVENTORY" "cs07-10,cs02-11" | jq -r '.id' | paste -sd ',' -)"
[ "$CUSTOM_ORDER" = "cs07-10,cs02-11" ] || {
	echo "unexpected custom rollout order: $CUSTOM_ORDER" >&2
	exit 1
}
if (records_for_target "$INVENTORY" "cs07-10,cs07-10") >/dev/null 2>&1; then
	echo "rollout target list accepted duplicates" >&2
	exit 1
fi

SOURCE_SHA=0123456789abcdef0123456789abcdef01234567
GOOD_RUN_JSON="$(jq -n \
	--arg sha "$SOURCE_SHA" \
	--arg repo hotwa/OpenWRT-CI \
	'{conclusion:"success",head_branch:"main",head_sha:$sha,head_repository:{full_name:$repo},path:".github/workflows/RE-Mesh-BUILD.yml@refs/heads/main"}')"
[ "$(validate_run_payload "$GOOD_RUN_JSON" cs02-11)" = "$SOURCE_SHA" ] || {
	echo "source build validation did not return the run head SHA" >&2
	exit 1
}
if bash -c 'set -euo pipefail; . "$1"; validate_run_payload "$2" cs02-11 >/dev/null' _ "$SCRIPT" "$(jq -n --argjson run "$GOOD_RUN_JSON" '$run | .path = ".github/workflows/RE-CS-07-BUILD.yml@refs/heads/main"')" >/dev/null 2>&1; then
	echo "source build validator accepted the wrong device workflow" >&2
	exit 1
fi
if bash -c 'set -euo pipefail; . "$1"; validate_run_payload "$2" cs02-11 >/dev/null' _ "$SCRIPT" "$(jq -n --argjson run "$GOOD_RUN_JSON" '$run | .head_sha = "not-a-sha"')" >/dev/null 2>&1; then
	echo "source build validator accepted a malformed SHA" >&2
	exit 1
fi
CPE5G_RUN_JSON="$(jq -n --argjson run "$GOOD_RUN_JSON" '$run | .path = ".github/workflows/CPE-5G.yml@refs/heads/main"')"
[ "$(validate_run_payload "$CPE5G_RUN_JSON" cpe-5g-s13)" = "$SOURCE_SHA" ] || {
	echo "source build validator rejected CPE-5G.yml for cpe-5g-s13" >&2
	exit 1
}
if bash -c 'set -euo pipefail; . "$1"; validate_run_payload "$2" cpe-5g-s13 >/dev/null' _ "$SCRIPT" "$GOOD_RUN_JSON" >/dev/null 2>&1; then
	echo "source build validator accepted RE-Mesh-BUILD.yml for cpe-5g-s13" >&2
	exit 1
fi
[ "$(CPE5G_BUILD_RUN_ID=51765770036 resolve_run_id_for_target cpe-5g-s13 auto)" = "51765770036" ] || {
	echo "resolve_run_id_for_target did not resolve CPE5G_BUILD_RUN_ID" >&2
	exit 1
}
grep -A8 '^      DEPLOY:' "$CD_WORKFLOW" | grep -Fq 'default: false'
if grep -Eq '^[[:space:]]*schedule:' "$CD_WORKFLOW"; then
	echo "fleet CD must remain unscheduled until explicitly approved" >&2
	exit 1
fi

WORK_DIR="$(mktemp -d)"
trap 'find "$WORK_DIR" -depth -delete' EXIT

jq '.devices += [.devices[0]]' "$INVENTORY" > "$WORK_DIR/duplicate-id.json"
if bash "$SCRIPT" validate-inventory --inventory "$WORK_DIR/duplicate-id.json" >/dev/null 2>&1; then
	echo "fleet validator accepted a duplicate device identity" >&2
	exit 1
fi

jq '(.devices[] | select(.id == "cs02-11").magicdns) = "cs02-12.hs.jmsu.top"' "$INVENTORY" > "$WORK_DIR/wrong-fqdn.json"
if bash "$SCRIPT" validate-inventory --inventory "$WORK_DIR/wrong-fqdn.json" >/dev/null 2>&1; then
	echo "fleet validator accepted a mismatched MagicDNS name" >&2
	exit 1
fi

jq '(.devices[] | select(.id == "ss01-12").lan_cidr) = "192.168.11.0/24"' "$INVENTORY" > "$WORK_DIR/overlap.json"
if bash "$SCRIPT" validate-inventory --inventory "$WORK_DIR/overlap.json" >/dev/null 2>&1; then
	echo "fleet validator accepted an overlapping LAN CIDR" >&2
	exit 1
fi

jq '(.devices[] | select(.id == "ss01-12").artifact_config) = "IPQ60XX-706-WIFI"' "$INVENTORY" > "$WORK_DIR/bad-cpe-cfg.json"
if bash "$SCRIPT" validate-inventory --inventory "$WORK_DIR/bad-cpe-cfg.json" >/dev/null 2>&1; then
	echo "fleet validator accepted IPQ60XX-706-WIFI on non-cpe-5g target" >&2
	exit 1
fi

ARTIFACT_DIR="$WORK_DIR/artifact"
mkdir -p "$ARTIFACT_DIR"
printf 'firmware\n' > "$ARTIFACT_DIR/openwrt-jdcloud_re-cs-02-squashfs-sysupgrade.bin"
jq -n \
	--arg config IPQ60XX-RE-CS-02 \
	--arg device jdcloud_re-cs-02 \
	--arg workflow_commit "$SOURCE_SHA" \
	--arg source_commit aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa \
	'{config:$config,required_device:$device,workflow_commit:$workflow_commit,source_commit:$source_commit}' > "$ARTIFACT_DIR/metadata.json"
(
	cd "$ARTIFACT_DIR"
	find . -maxdepth 1 -type f ! -name SHA256SUMS -printf '%f\n' | LC_ALL=C sort | xargs sha256sum > SHA256SUMS
)

[ "$(verify_extracted_artifact "$ARTIFACT_DIR" IPQ60XX-RE-CS-02 jdcloud_re-cs-02 "$SOURCE_SHA")" = "$ARTIFACT_DIR/openwrt-jdcloud_re-cs-02-squashfs-sysupgrade.bin" ] || {
	echo "artifact verifier did not return the exact sysupgrade image" >&2
	exit 1
}
if bash -c '
  set -euo pipefail
  . "$1"
  verify_extracted_artifact "$2" IPQ60XX-RE-CS-02 jdcloud_re-cs-02 aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa >/dev/null
' _ "$SCRIPT" "$ARTIFACT_DIR" >/dev/null 2>&1; then
	echo "artifact verifier accepted metadata from a different source commit" >&2
	exit 1
fi

# --- Gap 1 regression tests: age encrypted & unencrypted fetch_verify ---
AGE_BIN=""
if [ -n "${AGE_TEST_BINARY:-}" ] && [ -x "${AGE_TEST_BINARY:-}" ]; then
	AGE_BIN="$AGE_TEST_BINARY"
elif [ -x /tmp/cpe-age/age ]; then
	AGE_BIN=/tmp/cpe-age/age
else
	AGE_BIN="$WORK_DIR/mock-age"
	cat > "$AGE_BIN" <<'MOCK_AGE_EOF'
#!/usr/bin/env python3
import base64, hashlib, pathlib, subprocess, sys
args = sys.argv[1:]
if args == ['--version']:
    print('v1.3.2')
    sys.exit(0)
def value(k): return args[args.index(k) + 1]
try:
    src = pathlib.Path(args[-1])
    output = pathlib.Path(value('--output'))
    if '--encrypt' in args:
        key = value('--recipient').split()[1]
        tag = hashlib.sha256(base64.b64decode(key)).hexdigest().encode()
        output.write_bytes(b'MOCK-AGE\n' + tag + b'\n' + base64.b64encode(src.read_bytes()))
    else:
        key = subprocess.check_output(['ssh-keygen', '-y', '-f', value('--identity')], stderr=subprocess.DEVNULL).decode().split()[1]
        marker, tag, data = src.read_bytes().split(b'\n', 2)
        assert marker == b'MOCK-AGE' and tag == hashlib.sha256(base64.b64decode(key)).hexdigest().encode()
        output.write_bytes(base64.b64decode(data, validate=True))
except Exception:
    sys.exit(1)
MOCK_AGE_EOF
	chmod +x "$AGE_BIN"
fi

ssh-keygen -q -t ed25519 -N '' -C 'fleet-cd-test-good' -f "$WORK_DIR/age-good"
ssh-keygen -q -t ed25519 -N '' -C 'fleet-cd-test-wrong' -f "$WORK_DIR/age-wrong"
bash "$ROOT_DIR/Scripts/EncryptFirmwareArtifact.sh" "$AGE_BIN" "$ARTIFACT_DIR" "$WORK_DIR/age-good.pub" "$WORK_DIR/envelope"

# Build deterministic zip archives using python3 (no unzip/zip dependency required for creation).
python3 - "$ARTIFACT_DIR" "$WORK_DIR/plain.zip" "$WORK_DIR/envelope" "$WORK_DIR/enc.zip" <<'PYEOF'
import pathlib, sys, zipfile
for src_dir, out_zip in [(sys.argv[1], sys.argv[2]), (sys.argv[3], sys.argv[4])]:
    src = pathlib.Path(src_dir)
    with zipfile.ZipFile(out_zip, 'w', compression=zipfile.ZIP_STORED) as zf:
        for f in sorted(src.iterdir()):
            zf.write(f, arcname=f.name)
PYEOF

gh() {
	local endpoint="${!#}"
	case "$endpoint" in
		repos/*/actions/runs/9001)
			printf '%s' "$GOOD_RUN_JSON"
			;;
		repos/*/actions/runs/9001/artifacts)
			printf '{"artifacts":[{"id":701,"name":"%s","expired":false}]}' "$MOCK_ARTIFACT_NAME"
			;;
		repos/*/actions/artifacts/701/zip)
			cat "$MOCK_ARTIFACT_ZIP"
			;;
		*)
			echo "unexpected mock gh call: $*" >&2
			return 1
			;;
	esac
}

# 1a. Missing FIRMWARE_CD_AGE_KEY_FILE must fail closed on encrypted artifact.
MOCK_ARTIFACT_NAME="IPQ60XX-RE-CS-02-private-encrypted"
MOCK_ARTIFACT_ZIP="$WORK_DIR/enc.zip"
if (unset FIRMWARE_CD_AGE_KEY_FILE; FIRMWARE_CD_AGE_BIN="$AGE_BIN" fetch_verify "$INVENTORY" cs02-11 9001 "$WORK_DIR/fv-nokey") >/dev/null 2>&1; then
	echo "fetch_verify accepted encrypted artifact without FIRMWARE_CD_AGE_KEY_FILE" >&2
	exit 1
fi

# 1b. Wrong private key must fail closed.
if (FIRMWARE_CD_AGE_BIN="$AGE_BIN" FIRMWARE_CD_AGE_KEY_FILE="$WORK_DIR/age-wrong" fetch_verify "$INVENTORY" cs02-11 9001 "$WORK_DIR/fv-wrong") >/dev/null 2>&1; then
	echo "fetch_verify accepted encrypted artifact with wrong private key" >&2
	exit 1
fi

# 1c. Correct private key decrypts, verifies SHA256SUMS + metadata.json, emits images.tsv.
FIRMWARE_CD_AGE_BIN="$AGE_BIN" FIRMWARE_CD_AGE_KEY_FILE="$WORK_DIR/age-good" \
	fetch_verify "$INVENTORY" cs02-11 9001 "$WORK_DIR/fv-enc" >/dev/null
[ -s "$WORK_DIR/fv-enc/images.tsv" ]
grep -Fq "cs02-11	$WORK_DIR/fv-enc/cs02-11/openwrt-jdcloud_re-cs-02-squashfs-sysupgrade.bin	$SOURCE_SHA" "$WORK_DIR/fv-enc/images.tsv"

# 1d. Unencrypted artifact remains backward-compatible.
MOCK_ARTIFACT_NAME="IPQ60XX-RE-CS-02"
MOCK_ARTIFACT_ZIP="$WORK_DIR/plain.zip"
fetch_verify "$INVENTORY" cs02-11 9001 "$WORK_DIR/fv-plain" >/dev/null
grep -Fq "cs02-11	$WORK_DIR/fv-plain/cs02-11/openwrt-jdcloud_re-cs-02-squashfs-sysupgrade.bin	$SOURCE_SHA" "$WORK_DIR/fv-plain/images.tsv"

# Tampered checksum check.
printf 'tampered\n' >> "$ARTIFACT_DIR/openwrt-jdcloud_re-cs-02-squashfs-sysupgrade.bin"
if bash -c '
  set -euo pipefail
  . "$1"
  verify_extracted_artifact "$2" IPQ60XX-RE-CS-02 jdcloud_re-cs-02 0123456789abcdef0123456789abcdef01234567 >/dev/null
' _ "$SCRIPT" "$ARTIFACT_DIR" >/dev/null 2>&1; then
	echo "artifact verifier accepted a checksum mismatch" >&2
	exit 1
fi

# --- Preflight tests ---
remote_exec() {
	printf '%s' "$3" >"$REMOTE_PREFLIGHT_COMMAND_FILE"
	printf 'jdcloud,re-cs-02\t192.168.11.1\t24\tcs02-11\tcs02-11.hs.jmsu.top\n'
}
REMOTE_PREFLIGHT_COMMAND_FILE="$WORK_DIR/cs02-remote-command"
CS02_RECORD="$(jq -c '.devices[] | select(.id == "cs02-11")' "$INVENTORY")"
preflight_record "$CS02_RECORD" "$WORK_DIR/unused-ssh-config" >/dev/null
grep -Fq '[ "$data_state" = persistent ]' "$REMOTE_PREFLIGHT_COMMAND_FILE"
grep -Fq 'block-backed /data mount is unavailable' "$REMOTE_PREFLIGHT_COMMAND_FILE"
if grep -Fq 'openwrt-ci-health' "$REMOTE_PREFLIGHT_COMMAND_FILE"; then
	echo "CD preflight unexpectedly runs service health checks" >&2
	exit 1
fi
remote_exec() {
	printf '%s' "$3" >"$REMOTE_PREFLIGHT_COMMAND_FILE"
	printf 'jdcloud,re-cs-07\t192.168.10.1\t24\tcs07-10\tcs07-10.hs.jmsu.top\n'
}
CS07_RECORD="$(jq -c '.devices[] | select(.id == "cs07-10")' "$INVENTORY")"
preflight_record "$CS07_RECORD" "$WORK_DIR/unused-ssh-config" >/dev/null
grep -Fq '[ "$data_state" = persistent ]' "$REMOTE_PREFLIGHT_COMMAND_FILE"
grep -Fq 'block-backed /data mount is unavailable' "$REMOTE_PREFLIGHT_COMMAND_FILE"
remote_exec() {
	printf 'jdcloud,re-cs-02\t192.168.13.1\t24\tcs02-11\tcs02-11.hs.jmsu.top\n'
}
if (preflight_record "$CS02_RECORD" "$WORK_DIR/unused-ssh-config") >/dev/null 2>&1; then
	echo "device preflight accepted a LAN address outside its registered /24" >&2
	exit 1
fi
remote_exec() {
	printf 'jdcloud,re-cs-02\t192.168.11.1\t16\tcs02-11\tcs02-11.hs.jmsu.top\n'
}
if (preflight_record "$CS02_RECORD" "$WORK_DIR/unused-ssh-config") >/dev/null 2>&1; then
	echo "device preflight accepted a non-/24 LAN mask" >&2
	exit 1
fi

# --- Gap 2 & 3 regression tests: sysupgrade -b/-f SOP, low-RAM retry, acceptance & circuit breaker ---
MOCK_BIN="$WORK_DIR/bin"
mkdir -p "$MOCK_BIN"
cat > "$MOCK_BIN/rsync" <<'RSYNC_EOF'
#!/usr/bin/env bash
exit 0
RSYNC_EOF
chmod +x "$MOCK_BIN/rsync"
PATH="$MOCK_BIN:$PATH"

UPGRADE_IMG="$WORK_DIR/openwrt-jdcloud_re-cs-02-squashfs-sysupgrade.bin"
printf 'verified-cs02-image\n' > "$UPGRADE_IMG"
UPGRADE_IMG_SHA="$(sha256sum "$UPGRADE_IMG" | awk '{print $1}')"
GUARD_SHA="$(sha256sum "$SPACE_GUARD" | awk '{print $1}')"

LOG_FILE="$WORK_DIR/remote-calls.log"
STATE_FILE="$WORK_DIR/remote-state"
: > "$LOG_FILE"
printf '0\n' > "$STATE_FILE"
BOOT_BEFORE="11111111-1111-1111-1111-111111111111"
BOOT_AFTER="22222222-2222-2222-2222-222222222222"
OLD_COMMIT="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

remote_exec() {
	shift 2; local cmd="$*" stdin_data=""
	if [[ "$cmd" == *"sh -s"* ]]; then
		stdin_data="$(cat)"
	fi
	printf 'CMD=%s\n' "$cmd" >> "$LOG_FILE"
	[ -n "$stdin_data" ] && printf 'STDIN=%s\n' "$stdin_data" >> "$LOG_FILE"

	case "$cmd" in
		*"ubus call system board"*)
			printf 'jdcloud,re-cs-02\t192.168.11.1\t24\tcs02-11\tcs02-11.hs.jmsu.top\n'
			;;
		*"install -d -m 700 /data/firmware-cd"*)
			return 0
			;;
		*"sha256sum '"*".space-check'"*)
			printf '%s\n' "$GUARD_SHA"
			;;
		*"sha256sum '/tmp/sysupgrade.img'"*)
			printf '%s\n' "$UPGRADE_IMG_SHA"
			;;
		*"sha256sum '"*".bin'"*)
			printf '%s\n' "$UPGRADE_IMG_SHA"
			;;
		*"MODE='pre'"*)
			printf 'QUIESCE_PRE\n' >> "$LOG_FILE"
			return 0
			;;
		*"MODE='lowmem'"*)
			printf 'QUIESCE_LOWMEM\n' >> "$LOG_FILE"
			return 0
			;;
		*"check '/data/firmware-cd/incoming/"*)
			local n
			n="$(cat "$STATE_FILE")"
			if [ "$MOCK_LOWMEM_ONCE" = 1 ] && [ "$n" = 0 ]; then
				printf '1\n' > "$STATE_FILE"
				echo "openwrt-upgrade-space: ERROR: MemAvailable=100000 KiB; 200000 KiB required" >&2
				return 1
			fi
			echo "upgrade space passed: board=jdcloud,re-cs-02"
			return 0
			;;
		*"cat /etc/openwrt-ci/firmware-commit"*)
			if [ "$MOCK_BOOTED" = 1 ]; then
				printf '%s\n' "$SOURCE_SHA"
			else
				printf '%s\n' "$OLD_COMMIT"
			fi
			;;
		*"BACKUP_TAR="*)
			printf 'BACKUP_CREATED\n' >> "$LOG_FILE"
			return 0
			;;
		*"sysupgrade -T"*)
			printf 'SYSUPGRADE_TEST\n' >> "$LOG_FILE"
			return 0
			;;
		*"check '/tmp/sysupgrade.img'"*)
			return 0
			;;
		*"gzip -t"*)
			return 0
			;;
		*"cat /proc/sys/kernel/random/boot_id"*)
			if [ "$MOCK_BOOTED" = 1 ]; then
				printf '%s\n' "$BOOT_AFTER"
			else
				printf '%s\n' "$BOOT_BEFORE"
			fi
			;;
		*"exec sysupgrade -f"*)
			MOCK_BOOTED=1
			printf 'FLASH_DETACHED\n' >> "$LOG_FILE"
			return 0
			;;
		*"EXPECTED_BOARD="*)
			if [ "$MOCK_HEALTH_FAIL" = 1 ]; then
				echo "services_not_running=nikki"
				return 1
			fi
			printf 'persistent(/dev/mmcblk0p27,free=200G)\t100.64.0.106(route=ok)\ttailscale,dropbear,nikki,openwrt-mcp,containerd-test,picoclaw,acp-mcpd\trom=clean\n'
			return 0
			;;
		*"rm -f '"*)
			return 0
			;;
		*)
			return 0
			;;
	esac
}

# 2a. Normal cs02-11 upgrade with low-memory retry on first check + detached sysupgrade -f + summary.
MOCK_LOWMEM_ONCE=1
MOCK_BOOTED=0
MOCK_HEALTH_FAIL=0
SUMMARY_OUT="$WORK_DIR/summary.md"
FIRMWARE_CD_INITIAL_BOOT_WAIT=0 \
FIRMWARE_CD_POLL_INTERVAL=0 \
FIRMWARE_CD_MAX_BOOT_ATTEMPTS=3 \
FIRMWARE_CD_SUMMARY_FILE="$SUMMARY_OUT" \
	upgrade_record "$CS02_RECORD" "$WORK_DIR/unused-ssh-config" "$UPGRADE_IMG" "$SOURCE_SHA" >/dev/null

grep -Fq 'QUIESCE_PRE' "$LOG_FILE"
grep -Fq 'QUIESCE_LOWMEM' "$LOG_FILE"
grep -Fq 'stop_and_record gecoosac' "$LOG_FILE"
grep -Fq 'BACKUP_CREATED' "$LOG_FILE"
grep -Fq 'SYSUPGRADE_TEST' "$LOG_FILE"
grep -Fq 'FLASH_DETACHED' "$LOG_FILE"
grep -Fq "sysupgrade -f '/data/backup/sysupgrade-pre-aaaaaaaaaaaa-to-0123456789ab.tar.gz' '/tmp/sysupgrade.img'" "$LOG_FILE"
grep -Fq 'picoclaw,acp-mcpd' "$SUMMARY_OUT"
grep -Fq 'rom=clean' "$SUMMARY_OUT"

# Verify backup retention is lowered to 5 and post-boot /data hygiene runs only
# after post-boot acceptance passes without touching protected /data directories.
grep -Fq "awk 'NR > 5'" "$SCRIPT"
if grep -Fq "awk 'NR > 10'" "$SCRIPT"; then
	echo "backup retention still uses NR > 10 instead of NR > 5" >&2
	exit 1
fi
[ "$(grep -Fc "awk 'NR > 5'" "$SCRIPT")" -eq 2 ] || {
	echo "expected NR > 5 retention in both backup creation and post-boot hygiene" >&2
	exit 1
}
accept_line="$(grep -nF 'echo "post-boot acceptance passed: $id"' "$SCRIPT" | cut -d: -f1)"
hygiene_call_line="$(grep -nF 'prune_remote_data_hygiene "$ssh_config" "$fqdn"' "$SCRIPT" | cut -d: -f1)"
[ -n "$accept_line" ] && [ -n "$hygiene_call_line" ] && [ "$accept_line" -lt "$hygiene_call_line" ] || {
	echo "prune_remote_data_hygiene must run after post-boot acceptance passes" >&2
	exit 1
}
hygiene_body="$(sed -n '/^prune_remote_data_hygiene() {/,/^}/p' "$SCRIPT")"
printf '%s\n' "$hygiene_body" | grep -Fq "find /data -mindepth 1 -maxdepth 1 -type d \\( -name 'upgrade-*' -o -name 'cpe-upgrade-*' \\) -mtime +7 -exec rm -rf {} +"
for protected in agent-runtime containerd tailscale opt uv multica compose lucky gecoosac cpe5g pi opencode commandcode cache; do
	if printf '%s\n' "$hygiene_body" | grep -Eq "(/data/${protected}|\b${protected}\b)"; then
		echo "prune_remote_data_hygiene must not reference protected /data/${protected}" >&2
		exit 1
	fi
done
# Verify post-boot hygiene executed after FLASH_DETACHED in the mock run log.
flash_log_line="$(grep -nF 'FLASH_DETACHED' "$LOG_FILE" | head -n 1 | cut -d: -f1)"
hygiene_log_line="$(grep -nF "find /data -mindepth 1 -maxdepth 1 -type d" "$LOG_FILE" | head -n 1 | cut -d: -f1)"
[ -n "$flash_log_line" ] && [ -n "$hygiene_log_line" ] && [ "$flash_log_line" -lt "$hygiene_log_line" ] || {
	echo "prune_remote_data_hygiene did not run after post-boot acceptance in mock upgrade" >&2
	exit 1
}

# 2b. Post-boot business health failure must abort (circuit breaker) and never advance to next device.
MOCK_LOWMEM_ONCE=0
MOCK_BOOTED=0
MOCK_HEALTH_FAIL=1
printf '0\n' > "$STATE_FILE"
printf 'cs07-10\t%s\t%s\ncs02-11\t%s\t%s\n' "$UPGRADE_IMG" "$SOURCE_SHA" "$UPGRADE_IMG" "$SOURCE_SHA" > "$WORK_DIR/images.tsv"
: > "$LOG_FILE"
if (
	FIRMWARE_CD_INITIAL_BOOT_WAIT=0 \
	FIRMWARE_CD_POLL_INTERVAL=0 \
	FIRMWARE_CD_MAX_BOOT_ATTEMPTS=2 \
	upgrade "$INVENTORY" "cs07-10,cs02-11" "$WORK_DIR" "$WORK_DIR/unused-ssh-config"
) >/dev/null 2>&1; then
	echo "upgrade did not trip circuit breaker when post-boot health check failed" >&2
	exit 1
fi
if grep -Fq 'cs02-11' "$LOG_FILE"; then
	echo "circuit breaker failed: proceeded to second device after first failed health acceptance" >&2
	exit 1
fi

# Verify preflight `all` executes on all 3 devices in canary-first order even when remote_exec reads stdin.
PF_ALL_LOG="$WORK_DIR/pf-all.log"
: > "$PF_ALL_LOG"
touch "$WORK_DIR/ssh-cfg-dummy"
remote_exec() {
	cat >/dev/null
	local host="$2"
	printf '%s\n' "$host" >> "$PF_ALL_LOG"
	case "$host" in
		cs07-10.hs.jmsu.top) printf 'jdcloud,re-cs-07\t192.168.10.1\t24\tcs07-10\tcs07-10.hs.jmsu.top\n' ;;
		ss01-12.hs.jmsu.top) printf 'jdcloud,re-ss-01\t192.168.12.1\t24\tss01-12\tss01-12.hs.jmsu.top\n' ;;
		cs02-11.hs.jmsu.top) printf 'jdcloud,re-cs-02\t192.168.11.1\t24\tcs02-11\tcs02-11.hs.jmsu.top\n' ;;
		cpe-5g-s13.hs.jmsu.top) printf 'jdcloud,re-ss-01\t192.168.13.1\t24\tcpe-5g-s13\tcpe-5g-s13.hs.jmsu.top\n' ;;
	esac
}
preflight "$INVENTORY" all "$WORK_DIR/ssh-cfg-dummy" >/dev/null
PF_ORDER="$(paste -sd ',' "$PF_ALL_LOG")"
[ "$PF_ORDER" = "cs07-10.hs.jmsu.top,ss01-12.hs.jmsu.top,cs02-11.hs.jmsu.top,cpe-5g-s13.hs.jmsu.top" ] || {
	echo "preflight all did not visit every device in order: $PF_ORDER" >&2
	exit 1
}

echo "firmware fleet deploy test passed"
