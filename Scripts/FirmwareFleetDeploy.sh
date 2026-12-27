#!/usr/bin/env bash
# Guarded firmware fleet preflight and deployment helper. It is intentionally
# inert without an explicit workflow dispatch and never obtains build secrets.
set -euo pipefail

REPOSITORY="${GITHUB_REPOSITORY:-hotwa/OpenWRT-CI}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

die() {
	echo "ERROR: firmware fleet deploy: $*" >&2
	exit 1
}

usage_text() {
	cat <<'EOF'
Usage:
  FirmwareFleetDeploy.sh --help|-h
  FirmwareFleetDeploy.sh validate-inventory --inventory PATH
  FirmwareFleetDeploy.sh validate-run --run-id ID --target ID
  FirmwareFleetDeploy.sh preflight --inventory PATH --target ID|ID1,ID2|all --ssh-config PATH
  FirmwareFleetDeploy.sh fetch-verify --inventory PATH --target ID|ID1,ID2|all --run-id ID|auto --output DIR
  FirmwareFleetDeploy.sh upgrade --inventory PATH --target ID|ID1,ID2|all --images-dir DIR --ssh-config PATH
EOF
}

usage() {
	usage_text >&2
	exit 2
}

print_help() {
	usage_text
	exit 0
}

need_command() {
	command -v "$1" >/dev/null 2>&1 || die "required command is unavailable: $1"
}

valid_target_id() {
	[[ "$1" =~ ^([a-z0-9]+-[0-9]{1,3}|cpe-5g-s[0-9]{1,3})$ ]]
}

valid_fqdn() {
	[[ "$1" =~ ^[a-z0-9-]+\.hs\.jmsu\.top$ ]]
}

valid_board() {
	case "$1" in
		jdcloud,re-cs-07|jdcloud,re-cs-02|jdcloud,re-ss-01) return 0 ;;
		*) return 1 ;;
	esac
}

validate_inventory() {
	local inventory="$1" suffix count record id short board cidr fqdn config device third
	local -A seen_ids=() seen_fqdns=() seen_cidrs=()

	need_command jq
	[ -f "$inventory" ] || die "inventory is missing: $inventory"
	jq -e '
		type == "object" and .schema_version == 1 and
		(.magicdns_suffix | type == "string" and length > 0) and
		(.devices | type == "array" and length > 0)
	' "$inventory" >/dev/null || die "inventory schema is invalid"
	suffix="$(jq -r '.magicdns_suffix' "$inventory")"
	[ "$suffix" = 'hs.jmsu.top' ] || die "inventory MagicDNS suffix is not the approved Tailnet suffix"
	count="$(jq '.devices | length' "$inventory")"

	while IFS= read -r record; do
		id="$(jq -r '.id // empty' <<<"$record")"
		short="$(jq -r '.model_short // empty' <<<"$record")"
		board="$(jq -r '.board // empty' <<<"$record")"
		cidr="$(jq -r '.lan_cidr // empty' <<<"$record")"
		fqdn="$(jq -r '.magicdns // empty' <<<"$record")"
		config="$(jq -r '.artifact_config // empty' <<<"$record")"
		device="$(jq -r '.artifact_device // empty' <<<"$record")"
		valid_target_id "$id" || die "invalid device id: $id"
		[[ "$short" =~ ^[a-z0-9]+$ ]] || die "invalid model_short for $id"
		valid_board "$board" || die "unapproved board for $id: $board"
		[[ "$cidr" =~ ^192\.168\.([0-9]{1,3})\.0/24$ ]] || die "invalid /24 LAN CIDR for $id: $cidr"
		third="${BASH_REMATCH[1]}"
		(( third <= 255 )) || die "LAN third octet is invalid for $id"
		if [ "$id" != "$short-$third" ]; then
			if ! { [ "$id" = "cpe-5g-s$third" ] && [ "$board" = "jdcloud,re-ss-01" ] && [ "$config" = "IPQ60XX-706-WIFI" ]; }; then
				die "device id must equal model-short plus LAN third octet (or approved cpe-5g-s<octet>): $id"
			fi
		fi
		valid_fqdn "$fqdn" || die "invalid MagicDNS name for $id: $fqdn"
		[ "$fqdn" = "$id.$suffix" ] || die "MagicDNS name does not match id for $id"
		[[ "$config" =~ ^IPQ60XX-(RE-(CS-07-NOWIFI|CS-02|SS-01)|706-WIFI)$ ]] || die "invalid artifact config for $id"
		if [ "$config" = "IPQ60XX-706-WIFI" ] && ! [[ "$id" =~ ^cpe-5g-s[0-9]{1,3}$ ]]; then
			die "IPQ60XX-706-WIFI is reserved for cpe-5g-s* targets: $id"
		fi
		[[ "$device" =~ ^jdcloud_re-(cs-07|cs-02|ss-01)$ ]] || die "invalid artifact device for $id"
		[ -z "${seen_ids[$id]:-}" ] || die "duplicate device id: $id"
		[ -z "${seen_fqdns[$fqdn]:-}" ] || die "duplicate MagicDNS name: $fqdn"
		[ -z "${seen_cidrs[$cidr]:-}" ] || die "overlapping LAN CIDR: $cidr"
		seen_ids["$id"]=1
		seen_fqdns["$fqdn"]=1
		seen_cidrs["$cidr"]=1
	done < <(jq -c '.devices[]' "$inventory")

	[ "${#seen_ids[@]}" -eq "$count" ] || die "inventory iteration did not cover every device"
	echo "fleet inventory validated: $count device(s)"
}

records_for_target() {
	local inventory="$1" target="$2" count item rec
	local -a preferred_order=(cs07-10 ss01-12 cs02-11 cpe-5g-s13) requested_ids=()
	local -A emitted=() seen_req=()

	validate_inventory "$inventory" >/dev/null
	if [ "$target" = all ]; then
		# Enforce approved canary-first serial rollout order: cs07-10 -> ss01-12 -> cs02-11 -> cpe-5g-s13.
		for item in "${preferred_order[@]}"; do
			count="$(jq --arg id "$item" '[.devices[] | select(.id == $id)] | length' "$inventory")"
			if [ "$count" = 1 ]; then
				jq -c --arg id "$item" '.devices[] | select(.id == $id)' "$inventory"
				emitted["$item"]=1
			fi
		done
		while IFS= read -r rec; do
			item="$(jq -r '.id' <<<"$rec")"
			if [ -z "${emitted[$item]:-}" ]; then
				printf '%s\n' "$rec"
				emitted["$item"]=1
			fi
		done < <(jq -c '.devices[]' "$inventory")
		return 0
	fi

	if [[ "$target" == *","* ]]; then
		IFS=',' read -r -a requested_ids <<<"$target"
		[ "${#requested_ids[@]}" -gt 0 ] || die "target list is empty"
		for item in "${requested_ids[@]}"; do
			valid_target_id "$item" || die "target must be a registry ID, comma-separated list, or all: $item"
			[ -z "${seen_req[$item]:-}" ] || die "duplicate target in rollout list: $item"
			count="$(jq --arg id "$item" '[.devices[] | select(.id == $id)] | length' "$inventory")"
			[ "$count" = 1 ] || die "target is not registered: $item"
			seen_req["$item"]=1
			jq -c --arg id "$item" '.devices[] | select(.id == $id)' "$inventory"
		done
		return 0
	fi

	valid_target_id "$target" || die "target must be a registry ID, comma-separated list, or all"
	count="$(jq --arg id "$target" '[.devices[] | select(.id == $id)] | length' "$inventory")"
	[ "$count" = 1 ] || die "target is not registered: $target"
	jq -c --arg id "$target" '.devices[] | select(.id == $id)' "$inventory"
}

validate_run_payload() {
	local run_json="$1" target="$2" conclusion branch head_sha repository workflow_path expected_workflow
	case "$target" in
		cs07-[0-9]*) expected_workflow='RE-CS-07-BUILD.yml' ;;
		cs02-[0-9]*|ss01-[0-9]*) expected_workflow='RE-Mesh-BUILD.yml' ;;
		cpe-5g-s[0-9]*) expected_workflow='CPE-5G.yml' ;;
		*) die "source build target is not a registered firmware family: $target" ;;
	esac
	conclusion="$(jq -r '.conclusion // empty' <<<"$run_json")"
	branch="$(jq -r '.head_branch // empty' <<<"$run_json")"
	head_sha="$(jq -r '.head_sha // empty' <<<"$run_json")"
	repository="$(jq -r '.head_repository.full_name // empty' <<<"$run_json")"
	workflow_path="$(jq -r '.path // empty' <<<"$run_json")"
	workflow_path="${workflow_path%%@*}"
	[ "$conclusion" = success ] || die "source workflow run is not successful"
	[ "$branch" = main ] || die "source workflow run is not from main: $branch"
	[ "$repository" = "$REPOSITORY" ] || die "source workflow run repository does not match $REPOSITORY"
	[[ "$head_sha" =~ ^[a-f0-9]{40}$ ]] || die "source workflow run has an invalid head SHA"
	[ "${workflow_path##*/}" = "$expected_workflow" ] || die "source workflow does not match $target (expected $expected_workflow, got ${workflow_path##*/})"
	printf '%s' "$head_sha"
}

resolve_run_id_for_target() {
	local id="$1" default_run_id="$2" resolved=""
	case "$id" in
		cs07-[0-9]*)
			if [ -n "${CS07_BUILD_RUN_ID:-}" ]; then
				resolved="$CS07_BUILD_RUN_ID"
			elif [ "$default_run_id" != auto ]; then
				resolved="$default_run_id"
			fi
			;;
		ss01-[0-9]*|cs02-[0-9]*)
			if [ -n "${MESH_BUILD_RUN_ID:-}" ]; then
				resolved="$MESH_BUILD_RUN_ID"
			elif [ "$default_run_id" != auto ]; then
				resolved="$default_run_id"
			fi
			;;
		cpe-5g-s[0-9]*)
			if [ -n "${CPE5G_BUILD_RUN_ID:-}" ]; then
				resolved="$CPE5G_BUILD_RUN_ID"
			elif [ "$default_run_id" != auto ]; then
				resolved="$default_run_id"
			fi
			;;
		*)
			die "cannot resolve build run ID for unregistered target family: $id"
			;;
	esac
	[[ "$resolved" =~ ^[1-9][0-9]*$ ]] || die "valid numeric build run id is required for $id (got: ${resolved:-empty})"
	printf '%s' "$resolved"
}

validate_run() {
	local run_id="$1" target="$2" run_json source_commit
	[[ "$run_id" =~ ^[1-9][0-9]*$ ]] || die "run id must be numeric"
	need_command gh
	run_json="$(gh api "repos/$REPOSITORY/actions/runs/$run_id")" || die "cannot read workflow run $run_id"
	source_commit="$(validate_run_payload "$run_json" "$target")"
	echo "source run validated: $run_id ($source_commit)"
}

remote_exec() {
	local ssh_config="$1" host="$2"
	shift 2
	ssh -F "$ssh_config" -o BatchMode=yes "root@$host" "$@"
}

preflight_record() {
	local record="$1" ssh_config="$2" id board cidr fqdn output remote_board remote_ip remote_mask remote_cidr remote_pref remote_dns remote_prefix remote_command
	id="$(jq -r '.id' <<<"$record")"
	board="$(jq -r '.board' <<<"$record")"
	cidr="$(jq -r '.lan_cidr' <<<"$record")"
	fqdn="$(jq -r '.magicdns' <<<"$record")"
	valid_fqdn "$fqdn" || die "unsafe registry FQDN: $fqdn"
	remote_command='set -eu
board="$(ubus call system board | jsonfilter -e "@.board_name")"
status="$(ubus call network.interface.lan status)"
lan_ip="$(printf "%s" "$status" | jsonfilter -e "@[\"ipv4-address\"][0].address")"
lan_mask="$(printf "%s" "$status" | jsonfilter -e "@[\"ipv4-address\"][0].mask")"
data_state="$(sed -n "s/^state=//p" /var/run/data-runtime.status 2>/dev/null | head -n 1)"
[ "$data_state" = persistent ] || { echo "persistent /data runtime is unavailable" >&2; exit 1; }
awk '\''$2 == "/data" && $1 ~ /^\/dev\// && $3 !~ /^(overlay|tmpfs|ramfs|squashfs)$/ { found = 1 } END { exit !found }'\'' /proc/mounts || { echo "block-backed /data mount is unavailable" >&2; exit 1; }
pref="$(tailscale debug prefs | jsonfilter -e "@.Hostname")"
dns="$(tailscale status --json | jsonfilter -e "@.Self.DNSName")"
dns="${dns%.}"
printf "%s\t%s\t%s\t%s\t%s\n" "$board" "$lan_ip" "$lan_mask" "$pref" "$dns"'
	output="$(remote_exec "$ssh_config" "$fqdn" "$remote_command" </dev/null)" || die "cannot complete read-only preflight for $id ($fqdn)"
	IFS=$'\t' read -r remote_board remote_ip remote_mask remote_pref remote_dns <<<"$output"
	case "$remote_mask" in
		24|255.255.255.0) remote_prefix=24 ;;
		*) die "$id active LAN mask is not the registered /24: $remote_mask" ;;
	esac
	[[ "$remote_ip" =~ ^192\.168\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || die "$id active LAN address is invalid: $remote_ip"
	(( 10#${BASH_REMATCH[1]} <= 255 && 10#${BASH_REMATCH[2]} <= 255 )) || die "$id active LAN address has an invalid octet"
	remote_cidr="${remote_ip%.*}.0/$remote_prefix"
	[ "$remote_board" = "$board" ] || die "$id board mismatch: expected $board, got $remote_board"
	[ "$remote_cidr" = "$cidr" ] || die "$id active LAN mismatch: expected $cidr, got $remote_cidr"
	[ "$remote_pref" = "$id" ] || die "$id local Tailscale preference mismatch: got $remote_pref"
	[ "$remote_dns" = "$fqdn" ] || die "$id Headscale MagicDNS is not reconciled: got $remote_dns"
	echo "preflight passed: $id ($fqdn)"
}

preflight() {
	local inventory="$1" target="$2" ssh_config="$3" record
	local -a _records=()
	[ -f "$ssh_config" ] || die "SSH config is missing"
	mapfile -t _records < <(records_for_target "$inventory" "$target")
	for record in "${_records[@]}"; do
		[ -n "$record" ] || continue
		preflight_record "$record" "$ssh_config" </dev/null
	done
}

safe_artifact_members() {
	local archive="$1" member
	while IFS= read -r member; do
		case "$member" in
			''|/*|../*|*/../*|*/..|.) die "unsafe artifact archive member: $member" ;;
		esac
	done < <(unzip -Z1 "$archive")
}

ensure_age_binary() {
	local age_cache_dir="$1" parent_dir
	if [ -n "${FIRMWARE_CD_AGE_BIN:-}" ]; then
		[ -x "$FIRMWARE_CD_AGE_BIN" ] || die "FIRMWARE_CD_AGE_BIN is not executable: $FIRMWARE_CD_AGE_BIN"
		printf '%s' "$FIRMWARE_CD_AGE_BIN"
		return 0
	fi
	if [ -x "$age_cache_dir/age" ]; then
		printf '%s' "$age_cache_dir/age"
		return 0
	fi
	# FetchAge.sh uses atomic renameat2(NOREPLACE), so the target directory must not exist.
	rm -rf "$age_cache_dir"
	parent_dir="$(dirname "$age_cache_dir")"
	mkdir -p "$parent_dir"
	bash "$SCRIPT_DIR/FetchAge.sh" "$age_cache_dir" >/dev/null || die "failed to fetch pinned age binary"
	[ -x "$age_cache_dir/age" ] || die "fetched age binary is missing or not executable"
	printf '%s' "$age_cache_dir/age"
}

prepare_extracted_artifact_dir() {
	local raw_dir="$1" clear_dir="$2" age_cache_dir="$3" id="$4" age_key age_bin
	[ -d "$raw_dir" ] || die "raw artifact directory is missing for $id"
	if [ -f "$raw_dir/firmware.tar.age" ]; then
		age_key="${FIRMWARE_CD_AGE_KEY_FILE:-}"
		[ -n "$age_key" ] && [ -f "$age_key" ] || die "encrypted artifact for $id requires FIRMWARE_CD_AGE_KEY_FILE"
		age_bin="$(ensure_age_binary "$age_cache_dir")"
		# DecryptFirmwareArtifact.sh requires a non-existent output directory outside raw_dir.
		rm -rf "$clear_dir"
		bash "$SCRIPT_DIR/DecryptFirmwareArtifact.sh" "$age_bin" "$raw_dir" "$age_key" "$clear_dir" >/dev/null ||
			die "failed to decrypt encrypted artifact for $id"
		rm -rf "$raw_dir"
	else
		if [ -f "$raw_dir/ENCRYPTION.json" ]; then
			die "incomplete encrypted artifact envelope for $id"
		fi
		rm -rf "$clear_dir"
		mv "$raw_dir" "$clear_dir"
	fi
}

verify_extracted_artifact() {
	local artifact_dir="$1" config="$2" device="$3" expected_commit="$4"
	local expected listed sorted_listed line digest filename image_count image
	[ -d "$artifact_dir" ] || die "artifact extraction directory is missing"
	[ -f "$artifact_dir/SHA256SUMS" ] || die "artifact SHA256SUMS is missing"
	[ -f "$artifact_dir/metadata.json" ] || die "artifact metadata is missing"
	[ -z "$(find "$artifact_dir" -mindepth 1 -maxdepth 1 ! -type f -print -quit)" ] || die "artifact has nested or non-regular files"
	[ -z "$(find "$artifact_dir" -mindepth 2 -print -quit)" ] || die "artifact has nested files"
	expected="$(mktemp)"
	listed="$(mktemp)"
	sorted_listed="$(mktemp)"
	trap 'rm -f "$expected" "$listed" "$sorted_listed"' RETURN
	find "$artifact_dir" -maxdepth 1 -type f ! -name SHA256SUMS -printf '%f\n' | LC_ALL=C sort > "$expected"
	while IFS= read -r line || [ -n "$line" ]; do
		digest="${line%%  *}"
		filename="${line#"$digest  "}"
		[ "$line" = "$digest  $filename" ] || die "malformed SHA256SUMS line"
		[[ "$digest" =~ ^[A-Fa-f0-9]{64}$ ]] || die "invalid SHA256SUMS digest"
		case "$filename" in ''|-*|.|..|*/*|*\\*) die "unsafe SHA256SUMS filename" ;; esac
		grep -Fxq -- "$filename" "$listed" && die "duplicate SHA256SUMS filename"
		printf '%s\n' "$filename" >> "$listed"
	done < "$artifact_dir/SHA256SUMS"
	LC_ALL=C sort "$listed" > "$sorted_listed"
	cmp -s "$expected" "$sorted_listed" || die "SHA256SUMS does not cover exactly the artifact payload"
	(cd "$artifact_dir" && sha256sum --check --strict -- SHA256SUMS >/dev/null) || die "artifact checksum verification failed"
	jq -e --arg config "$config" --arg device "$device" --arg commit "$expected_commit" '
		(.config == $config) and (.required_device == $device) and
		(.workflow_commit == $commit) and
		(.source_commit | type == "string" and test("^[0-9a-f]{40}$"))
	' "$artifact_dir/metadata.json" >/dev/null || die "artifact metadata does not match registry"
	image_count="$(find "$artifact_dir" -maxdepth 1 -type f -name "*${device}*sysupgrade*.bin" | wc -l | tr -d ' ')"
	[ "$image_count" = 1 ] || die "artifact must contain exactly one $device sysupgrade image"
	image="$(find "$artifact_dir" -maxdepth 1 -type f -name "*${device}*sysupgrade*.bin" -print -quit)"
	printf '%s' "$image"
}

download_artifact_archive() {
	local artifact_id="$1" archive="$2" id="$3" gh_path token attempt redirect_url
	gh_path="$(command -v gh 2>/dev/null || true)"
	token="${GH_TOKEN:-${GITHUB_TOKEN:-}}"
	# Preserve unit-test mock `gh` fixtures; use segmented SAS HTTP download only with system gh + token.
	case "$gh_path" in
		/usr/bin/gh|/usr/local/bin/gh) ;;
		*)
			gh api "repos/$REPOSITORY/actions/artifacts/$artifact_id/zip" > "$archive" || die "failed to download artifact for $id"
			return 0
			;;
	esac
	if [ -z "$token" ] || ! command -v curl >/dev/null 2>&1; then
		gh api "repos/$REPOSITORY/actions/artifacts/$artifact_id/zip" > "$archive" || die "failed to download artifact for $id"
		return 0
	fi
	for attempt in 1 2 3; do
		rm -f "$archive" "${archive}.aria2"
		# Resolve fresh 302 Azure Blob SAS URL without forwarding GitHub Bearer header to Azure SAS.
		redirect_url="$(curl -fsS --retry 2 --connect-timeout 15 --max-time 30 -o /dev/null -w '%{redirect_url}' \
			-H "Authorization: Bearer $token" \
			-H "Accept: application/vnd.github+json" \
			"https://api.github.com/repos/$REPOSITORY/actions/artifacts/$artifact_id/zip" || true)"
		if [ -z "$redirect_url" ]; then
			echo "WARN: failed to resolve 302 artifact URL for $id (attempt $attempt/3)" >&2
			sleep 3
			continue
		fi
		echo "downloading encrypted artifact $artifact_id for $id (attempt $attempt/3)..." >&2
		if command -v aria2c >/dev/null 2>&1; then
			if aria2c \
				--allow-overwrite=true \
				--auto-file-renaming=false \
				--max-connection-per-server=16 \
				--split=16 \
				--min-split-size=4M \
				--connect-timeout=15 \
				--timeout=30 \
				--max-tries=3 \
				--retry-wait=2 \
				--summary-interval=15 \
				--console-log-level=warn \
				-d "$(dirname "$archive")" \
				-o "$(basename "$archive")" \
				"$redirect_url" 2>&1 | sed 's/?[^[:space:])]*/?<redacted>/g' >&2 && [ -s "$archive" ]; then
				return 0
			fi
		fi
		if curl -fSL --retry 2 --connect-timeout 20 --speed-time 30 --speed-limit 65536 -o "$archive" "$redirect_url" && [ -s "$archive" ]; then
			return 0
		fi
		echo "WARN: artifact download attempt $attempt/3 failed for $id; retrying with fresh SAS URL..." >&2
		sleep 3
	done
	die "failed to download artifact for $id"
}

fetch_verify() {
	local inventory="$1" target="$2" default_run_id="$3" output_dir="$4"
	local record id config device resolved_run_id artifact_json artifact_count artifact_id archive raw_dir clear_dir age_cache_dir image run_json source_commit fleet_commit=""
	need_command unzip
	mkdir -p "$output_dir"
	age_cache_dir="$output_dir/.age-tool"
	: > "$output_dir/images.tsv"
	local -a _records=()
	mapfile -t _records < <(records_for_target "$inventory" "$target")
	for record in "${_records[@]}"; do
		[ -n "$record" ] || continue
		id="$(jq -r '.id' <<<"$record")"
		config="$(jq -r '.artifact_config' <<<"$record")"
		device="$(jq -r '.artifact_device' <<<"$record")"
		resolved_run_id="$(resolve_run_id_for_target "$id" "$default_run_id")"
		run_json="$(gh api "repos/$REPOSITORY/actions/runs/$resolved_run_id")" || die "cannot read workflow run $resolved_run_id for $id"
		source_commit="$(validate_run_payload "$run_json" "$id")"
		if [ -n "$fleet_commit" ] && [ "$source_commit" != "$fleet_commit" ]; then
			die "mismatched workflow_commit across fleet targets: expected $fleet_commit, got $source_commit for $id"
		fi
		fleet_commit="$source_commit"
		artifact_json="$(gh api --paginate "repos/$REPOSITORY/actions/runs/$resolved_run_id/artifacts")"
		artifact_count="$(jq --arg config "$config" '[.artifacts[] | select(.expired == false and (.name | contains($config)))] | length' <<<"$artifact_json")"
		[ "$artifact_count" = 1 ] || die "$id requires exactly one unexpired artifact for $config, found $artifact_count"
		artifact_id="$(jq -r --arg config "$config" '.artifacts[] | select(.expired == false and (.name | contains($config))) | .id' <<<"$artifact_json")"
		archive="$output_dir/$id.zip"
		download_artifact_archive "$artifact_id" "$archive" "$id"
		[ -s "$archive" ] || die "downloaded artifact is empty for $id"
		safe_artifact_members "$archive"
		raw_dir="$output_dir/$id.raw"
		clear_dir="$output_dir/$id"
		rm -rf "$raw_dir"
		mkdir -p "$raw_dir"
		unzip -q "$archive" -d "$raw_dir"
		prepare_extracted_artifact_dir "$raw_dir" "$clear_dir" "$age_cache_dir" "$id"
		image="$(verify_extracted_artifact "$clear_dir" "$config" "$device" "$source_commit")"
		printf '%s\t%s\t%s\n' "$id" "$image" "$source_commit" >> "$output_dir/images.tsv"
		echo "artifact verified: $id (run=$resolved_run_id commit=${source_commit:0:12})"
	done
}

quiesce_remote_for_upgrade() {
	local ssh_config="$1" fqdn="$2" mode="$3"
	remote_exec "$ssh_config" "$fqdn" "MODE='$mode' sh -s" <<'REMOTE_EOF'
set -eu
state_file=/tmp/fw-cd-quiesced.state
ctr_state=/tmp/fw-cd-containers.state
touch "$state_file"

stop_and_record() {
	svc="$1"
	if [ -x "/etc/init.d/$svc" ] && "/etc/init.d/$svc" running >/dev/null 2>&1; then
		if ! grep -Fxq "$svc" "$state_file" 2>/dev/null; then
			printf '%s\n' "$svc" >>"$state_file"
		fi
		"/etc/init.d/$svc" stop >/dev/null 2>&1 || true
	fi
}

stop_running_containers() {
	if command -v nerdctl >/dev/null 2>&1 && [ -S /run/containerd/containerd.sock ]; then
		ns_list="$(nerdctl --address /run/containerd/containerd.sock --data-root /data/containerd/nerdctl namespace ls -q 2>/dev/null || printf 'default\n')"
		[ -n "$ns_list" ] || ns_list="default"
		for ns in $ns_list; do
			for cid in $(nerdctl --address /run/containerd/containerd.sock --data-root /data/containerd/nerdctl -n "$ns" ps -q 2>/dev/null || true); do
				printf '%s\t%s\n' "$ns" "$cid" >>"$ctr_state"
				nerdctl --address /run/containerd/containerd.sock --data-root /data/containerd/nerdctl -n "$ns" stop -t 3 "$cid" >/dev/null 2>&1 || true
			done
		done
	fi
}

board="$(cat /tmp/sysinfo/board_name 2>/dev/null || true)"
if [ "$MODE" = pre ]; then
	if [ -x /etc/init.d/gecoosac ]; then
		stop_and_record gecoosac
		i=0
		while [ "$i" -lt 5 ]; do
			/etc/init.d/gecoosac running >/dev/null 2>&1 || break
			sleep 1
			i=$((i + 1))
		done
	fi
	if [ "$board" = jdcloud,re-ss-01 ]; then
		stop_running_containers
		for svc in multica openwrt-mcp samba4 containerd-test nikki cpe5g-lucky-origin cpe6-route-audit-bootstrap edge-guard-cellular-keepalive cpe-esa-origin lucky haproxy; do
			stop_and_record "$svc"
		done
		sync
		echo 3 >/proc/sys/vm/drop_caches 2>/dev/null || true
		sleep 1
	else
		sync
	fi
elif [ "$MODE" = lowmem ]; then
	stop_running_containers
	for svc in cron uhttpd wpad multica openwrt-mcp samba4 containerd-test nikki cpe5g-lucky-origin cpe6-route-audit-bootstrap edge-guard-cellular-keepalive cpe-esa-origin lucky haproxy ttyd gecoosac; do
		stop_and_record "$svc"
	done
	if [ -x /sbin/ifdown ] && ubus call network.interface.cpe6 status >/dev/null 2>&1; then
		if ! grep -Fxq "__if_cpe6__" "$state_file" 2>/dev/null; then
			printf '__if_cpe6__\n' >>"$state_file"
		fi
		/sbin/ifdown cpe6 >/dev/null 2>&1 || true
	fi
	sleep 2
	for proc in mihomo lucky haproxy gecoosac; do
		killall -q "$proc" 2>/dev/null || true
	done
	# Also stop any orphaned node helpers spawned by stopped CPE services (never touch dropbear/tailscaled/netifd).
	for pid in $(ps w 2>/dev/null | awk '/\/usr\/libexec\/cpe5g-ipv6\/(lucky-origin|audit-bootstrap|edge-guard-cellular-keepalive|worker)\.mjs/ && !/awk/ {print $1}'); do
		kill "$pid" 2>/dev/null || true
	done
	sync
	echo 3 >/proc/sys/vm/drop_caches 2>/dev/null || true
	sleep 2
else
	echo "invalid quiesce mode: $MODE" >&2
	exit 1
fi
REMOTE_EOF
}

restore_remote_quiesced_services() {
	local ssh_config="$1" fqdn="$2"
	remote_exec "$ssh_config" "$fqdn" 'sh -s' >/dev/null 2>&1 <<'REMOTE_EOF' || true
state_file=/tmp/fw-cd-quiesced.state
ctr_state=/tmp/fw-cd-containers.state
if [ -f "$state_file" ]; then
	if grep -Fxq "__if_cpe6__" "$state_file" 2>/dev/null && [ -x /sbin/ifup ]; then
		/sbin/ifup cpe6 >/dev/null 2>&1 || true
	fi
	for svc in cron uhttpd wpad samba4 openwrt-mcp nikki containerd-test multica gecoosac haproxy lucky cpe-esa-origin cpe5g-lucky-origin cpe6-route-audit-bootstrap edge-guard-cellular-keepalive ttyd; do
		if grep -Fxq "$svc" "$state_file" 2>/dev/null && [ -x "/etc/init.d/$svc" ]; then
			"/etc/init.d/$svc" start >/dev/null 2>&1 || true
		fi
	done
	rm -f "$state_file"
fi
if [ -f "$ctr_state" ] && command -v nerdctl >/dev/null 2>&1; then
	i=0
	while [ "$i" -lt 5 ] && [ ! -S /run/containerd/containerd.sock ]; do
		sleep 1
		i=$((i + 1))
	done
	if [ -S /run/containerd/containerd.sock ]; then
		while IFS="$(printf '\t')" read -r ns cid; do
			[ -n "$ns" ] && [ -n "$cid" ] || continue
			nerdctl --address /run/containerd/containerd.sock --data-root /data/containerd/nerdctl -n "$ns" start "$cid" >/dev/null 2>&1 || true
		done <"$ctr_state"
	fi
	rm -f "$ctr_state"
fi
REMOTE_EOF
}

create_verified_remote_backup() {
	local ssh_config="$1" fqdn="$2" expected_commit="$3" new_short old_raw old_short backup_tar
	old_raw="$(remote_exec "$ssh_config" "$fqdn" 'cat /etc/openwrt-ci/firmware-commit 2>/dev/null || true' | tr -d '[:space:]' | tr 'A-F' 'a-f')"
	if [[ "$old_raw" =~ ^[0-9a-f]{12,40}$ ]]; then
		old_short="${old_raw:0:12}"
	else
		old_short="unknown"
	fi
	new_short="${expected_commit:0:12}"
	backup_tar="/data/backup/sysupgrade-pre-${old_short}-to-${new_short}.tar.gz"
	remote_exec "$ssh_config" "$fqdn" "BACKUP_TAR='$backup_tar' sh -s" <<'REMOTE_EOF' || return 1
set -eu
mkdir -p /data/backup
rm -f "$BACKUP_TAR"
if sysupgrade -l | grep -Eq '^/?data/'; then
	# Devices such as CPE-5G intentionally list /data/lucky and /data/cpe5g-quota
	# in keep.d. Filter /data/ out of the config tarball so persistent eMMC /data
	# is never duplicated or overwritten during sysupgrade -f.
	filtered_list="/tmp/fw-cd-filtered.$$"
	trap 'rm -f "$filtered_list"' EXIT
	sysupgrade -l | grep -Ev '^/?data/' | LC_ALL=C sort -u >"$filtered_list"
	[ -s "$filtered_list" ] || { echo "filtered keep list is empty" >&2; exit 1; }
	tar -czf "$BACKUP_TAR" -T "$filtered_list"
	rm -f "$filtered_list"
	trap - EXIT
else
	sysupgrade -b "$BACKUP_TAR"
fi
[ -s "$BACKUP_TAR" ] || { echo "backup archive is empty: $BACKUP_TAR" >&2; exit 1; }
gzip -t "$BACKUP_TAR" || { echo "backup archive failed gzip integrity check: $BACKUP_TAR" >&2; exit 1; }
list_file="/tmp/fw-cd-backup.$$"
trap 'rm -f "$list_file"' EXIT
tar -tzf "$BACKUP_TAR" >"$list_file"
[ -s "$list_file" ] || { echo "backup archive member list is empty" >&2; exit 1; }
if grep -Eq '^/?data/' "$list_file"; then
	echo "backup archive unexpectedly contains /data entries" >&2
	exit 1
fi
ls -1t /data/backup/sysupgrade-pre-*.tar.gz 2>/dev/null | awk 'NR > 5' | while IFS= read -r old_bak; do
	[ -n "$old_bak" ] && rm -f "$old_bak"
done
sync
REMOTE_EOF
	printf '%s' "$backup_tar"
}

prune_remote_data_hygiene() {
	local ssh_config="$1" fqdn="$2"
	remote_exec "$ssh_config" "$fqdn" 'sh -s' <<'REMOTE_EOF'
set -eu
find /data -mindepth 1 -maxdepth 1 -type d \( -name 'upgrade-*' -o -name 'cpe-upgrade-*' \) -mtime +7 -exec rm -rf {} + 2>/dev/null || true
ls -1t /data/backup/sysupgrade-pre-*.tar.gz 2>/dev/null | awk 'NR > 5' | while IFS= read -r old_bak; do
	[ -n "$old_bak" ] && rm -f "$old_bak"
done
REMOTE_EOF
}

verify_post_boot_business_health() {
	local record="$1" ssh_config="$2" id board fqdn
	id="$(jq -r '.id' <<<"$record")"
	board="$(jq -r '.board' <<<"$record")"
	fqdn="$(jq -r '.magicdns' <<<"$record")"
	remote_exec "$ssh_config" "$fqdn" "EXPECTED_BOARD='$board' TARGET_ID='$id' sh -s" <<'REMOTE_EOF'
set -eu
data_state="$(sed -n 's/^state=//p' /var/run/data-runtime.status 2>/dev/null | head -n 1)"
[ "$data_state" = persistent ] || { echo "data_runtime=$data_state"; exit 1; }
data_dev="$(awk '$2 == "/data" && $1 ~ /^\/dev\// && $3 !~ /^(overlay|tmpfs|ramfs|squashfs)$/ { print $1; exit }' /proc/mounts)"
[ -n "$data_dev" ] || { echo "data_mount=missing"; exit 1; }
data_free="$(df -Ph /data 2>/dev/null | awk 'NR == 2 { print $4 }')"
[ -n "$data_free" ] || data_free="unknown"
data_summary="persistent(${data_dev},free=${data_free})"

ts_ip="$(ip -4 -o addr show dev tailscale0 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | grep '^100\.64\.' | head -n 1 || true)"
if [ -z "$ts_ip" ]; then
	ts_ip="$(tailscale ip -4 2>/dev/null | grep '^100\.64\.' | head -n 1 || true)"
fi
[ -n "$ts_ip" ] || { echo "tailscale0_ipv4=missing"; exit 1; }
ts_route_state="ok"
if ! ip route show table 52 2>/dev/null | grep -q .; then
	ts_backend="$(tailscale status --json 2>/dev/null | jsonfilter -e '@.BackendState' 2>/dev/null || true)"
	if [ "$ts_backend" = Running ]; then
		ts_route_state="running-no-table52"
	else
		echo "tailscale_route_state=${ts_backend:-down}"
		exit 1
	fi
fi
ts_summary="${ts_ip}(route=${ts_route_state})"

not_running=""
ok_services=""
for svc in tailscale dropbear nikki openwrt-mcp containerd-test; do
	if [ -x "/etc/init.d/$svc" ] && "/etc/init.d/$svc" enabled >/dev/null 2>&1; then
		if "/etc/init.d/$svc" running >/dev/null 2>&1; then
			ok_services="${ok_services:+${ok_services},}${svc}"
		else
			not_running="${not_running:+${not_running},}${svc}"
		fi
	fi
done

if [ "$EXPECTED_BOARD" = jdcloud,re-cs-02 ]; then
	for svc in picoclaw acp-mcpd; do
		if [ ! -x "/etc/init.d/$svc" ] || ! "/etc/init.d/$svc" enabled >/dev/null 2>&1; then
			echo "cs02_required_service_missing_or_disabled=${svc}"
			exit 1
		fi
		if "/etc/init.d/$svc" running >/dev/null 2>&1; then
			ok_services="${ok_services:+${ok_services},}${svc}"
		else
			not_running="${not_running:+${not_running},}${svc}"
		fi
	done
elif [ "$EXPECTED_BOARD" = jdcloud,re-ss-01 ]; then
	if [ -x /usr/bin/picoclaw ] || [ -x /usr/sbin/acp-mcpd ]; then
		echo "ss01_forbidden_heavy_binary_present"
		exit 1
	fi
fi

case "${TARGET_ID:-}" in
	cpe-5g-s*)
		for svc in lucky mwan3 haproxy cpe5g-lucky-origin cpe6-route-audit-bootstrap edge-guard-cellular-keepalive; do
			if [ -x "/etc/init.d/$svc" ] && "/etc/init.d/$svc" enabled >/dev/null 2>&1; then
				if "/etc/init.d/$svc" running >/dev/null 2>&1; then
					ok_services="${ok_services:+${ok_services},}${svc}"
				else
					not_running="${not_running:+${not_running},}${svc}"
				fi
			fi
		done
		if [ -r /var/run/cpe5g-ipv6/status.json ]; then
			cpe_phase="$(jsonfilter -i /var/run/cpe5g-ipv6/status.json -e '@.phase' 2>/dev/null || true)"
			[ -n "$cpe_phase" ] && ok_services="${ok_services:+${ok_services},}cpe5g-ipv6(${cpe_phase})"
		fi
		# S13-specific Tailscale Serve TCP 6677 acceptance gates (no secrets emitted)
		[ -e /data/tailscale/tailscaled.state ] && [ ! -L /data/tailscale/tailscaled.state ] && [ -s /data/tailscale/tailscaled.state ] || { echo "tailscaled_state=missing_or_empty"; exit 1; }
		state_mode="$(stat -c '%a' /data/tailscale/tailscaled.state 2>/dev/null || stat -f '%Lp' /data/tailscale/tailscaled.state 2>/dev/null || true)"
		case "$state_mode" in 600|400) ;; *) echo "tailscaled_state_mode=${state_mode:-unknown}"; exit 1 ;; esac
		ts_backend_udx="$(tailscale status --json 2>/dev/null | jsonfilter -e '@.BackendState' 2>/dev/null || true)"
		[ "$ts_backend_udx" = Running ] || { echo "tailscale_udx_backend=${ts_backend_udx:-unknown}"; exit 1; }
		serve_json_tmp="/tmp/fleet-serve-check.$$.json"
		trap 'rm -f "$serve_json_tmp"' EXIT
		tailscale serve status --json >"$serve_json_tmp" 2>/dev/null || { echo "tailscale_serve_status=failed"; exit 1; }
		serve_fwd="$(jsonfilter -i "$serve_json_tmp" -e '@.TCP["6677"].TCPForward' 2>/dev/null || true)"
		[ "$serve_fwd" = "192.168.66.1:6677" ] || { echo "tailscale_serve_6677=${serve_fwd:-missing}"; exit 1; }
		if [ "$(jsonfilter -i "$serve_json_tmp" -e '@.AllowFunnel["6677"]' 2>/dev/null || true)" = "true" ] || grep -Eq '"[^":]*:6677"[[:space:]]*:[[:space:]]*true' "$serve_json_tmp" 2>/dev/null; then
			echo "tailscale_funnel_6677=enabled"
			exit 1
		fi
		rm -f "$serve_json_tmp"
		trap - EXIT
		listen_6677="$( (ss -ltn 2>/dev/null || netstat -ltn 2>/dev/null || true) | awk 'NR > 1 { if ($4 ~ /:6677$/ || $4 ~ /:6677[^0-9]/) print $4; else if ($5 ~ /:6677$/ || $5 ~ /:6677[^0-9]/) print $5 }')"
		for laddr in $listen_6677; do
			case "$laddr" in
				0.0.0.0:6677|:::6677|'[::]:6677'|192.168.13.1:6677)
					echo "public_or_lan_listen_6677=${laddr}"
					exit 1
					;;
			esac
		done
		local_udx_body="$(curl -fsS --noproxy '*' --connect-timeout 3 --max-time 6 http://192.168.66.1:6677/ 2>/dev/null || true)"
		printf '%s' "$local_udx_body" | grep -q '5G-MIFI' || { echo "local_udx_6677_page=invalid"; exit 1; }
		ok_services="${ok_services:+${ok_services},}udx-serve(6677,no-funnel)"
		;;
esac

if [ -n "$not_running" ]; then
	echo "services_not_running=${not_running}"
	exit 1
fi

shadowed=""
for svc in nikki openwrt-mcp containerd-test picoclaw acp-mcpd lucky mwan3; do
	if [ -f "/etc/init.d/$svc" ] && [ -f "/rom/etc/init.d/$svc" ]; then
		if ! cmp -s "/etc/init.d/$svc" "/rom/etc/init.d/$svc"; then
			shadowed="${shadowed:+${shadowed},}${svc}"
		fi
	fi
done
if [ -n "$shadowed" ]; then
	rom_summary="rom_shadowed=${shadowed}"
else
	rom_summary="rom=clean"
fi

printf '%s\t%s\t%s\t%s\n' "$data_summary" "$ts_summary" "${ok_services:-none}" "$rom_summary"
REMOTE_EOF
}

emit_acceptance_summary() {
	local id="$1" board="$2" boot_before="$3" boot_after="$4" boot_commit="$5" health_tsv="$6"
	local data_summary ts_summary services_summary rom_summary summary_file block
	IFS=$'\t' read -r data_summary ts_summary services_summary rom_summary <<<"$health_tsv"
	block="$(printf '%s\n' \
		"| Device | Board | Commit | Boot ID | /data | tailscale0 | Services | /rom Check |" \
		"| --- | --- | --- | --- | --- | --- | --- | --- |" \
		"| \`${id}\` | \`${board}\` | \`${boot_commit:0:12}\` | \`${boot_before:0:8}\` -> \`${boot_after:0:8}\` | ${data_summary} | ${ts_summary} | ${services_summary} | ${rom_summary} |")"
	printf '%s\n' "$block"
	summary_file="${FIRMWARE_CD_SUMMARY_FILE:-${GITHUB_STEP_SUMMARY:-}}"
	if [ -n "$summary_file" ]; then
		printf '\n### Acceptance: %s\n\n%s\n' "$id" "$block" >> "$summary_file"
	fi
}

verify_cpe_tailnet_udx_from_runner() {
	local fqdn="$1" html asset_js asset_css js_code css_code
	# Independent Tailnet-client verification: verify real UDX710 HTML plus
	# referenced JS/CSS static assets load cleanly. If runner has no Tailnet
	# reachability, report explicitly as unverified instead of faking pass.
	command -v curl >/dev/null 2>&1 || { printf 'unverified(curl-missing)\n'; return 0; }
	html="$(curl -fsS --noproxy '*' --connect-timeout 4 --max-time 8 "http://${fqdn}:6677/" 2>/dev/null || true)"
	if [ -z "$html" ]; then
		printf 'unverified(runner-cannot-reach-tailnet)\n'
		return 0
	fi
	if ! printf '%s' "$html" | grep -q '5G-MIFI'; then
		echo "ERROR: http://${fqdn}:6677/ did not return expected UDX710 page marker" >&2
		return 1
	fi
	asset_js="$(printf '%s' "$html" | grep -oE 'assets/index-[^"]+\.js' | head -n 1 || true)"
	asset_css="$(printf '%s' "$html" | grep -oE 'assets/index-[^"]+\.css' | head -n 1 || true)"
	if [ -n "$asset_js" ]; then
		js_code="$(curl -sS --noproxy '*' --connect-timeout 4 --max-time 8 -o /dev/null -w '%{http_code}' "http://${fqdn}:6677/${asset_js}" 2>/dev/null || echo 000)"
		[ "$js_code" = "200" ] || { echo "ERROR: UDX710 JS asset ${asset_js} returned HTTP ${js_code}" >&2; return 1; }
	fi
	if [ -n "$asset_css" ]; then
		css_code="$(curl -sS --noproxy '*' --connect-timeout 4 --max-time 8 -o /dev/null -w '%{http_code}' "http://${fqdn}:6677/${asset_css}" 2>/dev/null || echo 000)"
		[ "$css_code" = "200" ] || { echo "ERROR: UDX710 CSS asset ${asset_css} returned HTTP ${css_code}" >&2; return 1; }
	fi
	printf 'verified(html+js+css)\n'
}

upgrade_record() {
	local record="$1" ssh_config="$2" image="$3" expected_commit="$4"
	local id board fqdn image_name remote_path verified_path local_sha remote_sha guard_local guard_remote local_guard_sha remote_guard_sha
	local space_try check_output backup_tar boot_before boot_after boot_commit health_tsv last_health_detail=""
	local initial_wait poll_interval max_attempts attempt=0

	id="$(jq -r '.id' <<<"$record")"
	board="$(jq -r '.board' <<<"$record")"
	fqdn="$(jq -r '.magicdns' <<<"$record")"
	[ -f "$image" ] || die "verified image is missing for $id"
	[[ "$expected_commit" =~ ^[a-f0-9]{40}$ ]] || die "verified workflow commit is missing or invalid for $id"
	image_name="$(basename "$image")"
	[[ "$image_name" =~ ^[A-Za-z0-9._-]+$ ]] || die "unsafe image filename"
	remote_path="/data/firmware-cd/incoming/$image_name"

	initial_wait="${FIRMWARE_CD_INITIAL_BOOT_WAIT:-5}"
	poll_interval="${FIRMWARE_CD_POLL_INTERVAL:-10}"
	max_attempts="${FIRMWARE_CD_MAX_BOOT_ATTEMPTS:-60}"

	preflight_record "$record" "$ssh_config"
	remote_exec "$ssh_config" "$fqdn" 'install -d -m 700 /data/firmware-cd /data/firmware-cd/incoming /data/backup'
	RSYNC_RSH="ssh -F $ssh_config -o BatchMode=yes" rsync --partial --checksum --protect-args "$image" "root@$fqdn:$remote_path"
	guard_local="$SCRIPT_DIR/../files/usr/sbin/openwrt-upgrade-space"
	[ -x "$guard_local" ] || die "local upgrade-space guard is missing"
	guard_remote="$remote_path.space-check"
	RSYNC_RSH="ssh -F $ssh_config -o BatchMode=yes" rsync --checksum --protect-args "$guard_local" "root@$fqdn:$guard_remote"
	local_sha="$(sha256sum "$image" | awk '{print $1}')"
	remote_sha="$(remote_exec "$ssh_config" "$fqdn" "sha256sum '$remote_path' | awk '{print \$1}'")"
	[ "$local_sha" = "$remote_sha" ] || die "$id remote image checksum mismatch"
	local_guard_sha="$(sha256sum "$guard_local" | awk '{print $1}')"
	remote_guard_sha="$(remote_exec "$ssh_config" "$fqdn" "sha256sum '$guard_remote' | cut -d ' ' -f1")"
	[ "$local_guard_sha" = "$remote_guard_sha" ] || die "$id remote upgrade-space guard checksum mismatch"

	quiesce_remote_for_upgrade "$ssh_config" "$fqdn" pre
	for space_try in 1 2; do
		if check_output="$(remote_exec "$ssh_config" "$fqdn" "chmod 0755 '$guard_remote' && '$guard_remote' check '$remote_path'" 2>&1)"; then
			printf '%s\n' "$check_output"
			break
		fi
		if [ "$space_try" -eq 1 ] && [[ "$check_output" == *"MemAvailable="* ]]; then
			echo "low MemAvailable on $id; pausing heavy userland services before retry" >&2
			quiesce_remote_for_upgrade "$ssh_config" "$fqdn" lowmem
			continue
		fi
		printf '%s\n' "$check_output" >&2
		restore_remote_quiesced_services "$ssh_config" "$fqdn"
		die "$id failed pre-upgrade space/memory gate"
	done

	if ! backup_tar="$(create_verified_remote_backup "$ssh_config" "$fqdn" "$expected_commit")"; then
		restore_remote_quiesced_services "$ssh_config" "$fqdn"
		die "$id failed to create verified pre-upgrade backup"
	fi
	echo "verified pre-upgrade backup ready: $id ($backup_tar)"

	if ! remote_exec "$ssh_config" "$fqdn" "sysupgrade -T '$remote_path'"; then
		restore_remote_quiesced_services "$ssh_config" "$fqdn"
		die "$id image validation failed"
	fi
	# The pinned platform stages the image here even during -T. Verify and reuse
	# that copy; missing or different bytes must abort before a flash command.
	verified_path=/tmp/sysupgrade.img
	remote_sha="$(remote_exec "$ssh_config" "$fqdn" "sha256sum '$verified_path' | cut -d ' ' -f1")"
	if [ "$local_sha" != "$remote_sha" ]; then
		restore_remote_quiesced_services "$ssh_config" "$fqdn"
		die "$id verified tmp image checksum mismatch"
	fi
	# Reclaim page/slab cache created during tmpfs image staging before re-checking MemAvailable.
	remote_exec "$ssh_config" "$fqdn" "sync; echo 3 >/proc/sys/vm/drop_caches 2>/dev/null || true; sleep 1" >/dev/null 2>&1 || true
	if ! remote_exec "$ssh_config" "$fqdn" "'$guard_remote' check '$verified_path'"; then
		restore_remote_quiesced_services "$ssh_config" "$fqdn"
		die "$id post-test space/memory gate failed"
	fi
	if ! remote_exec "$ssh_config" "$fqdn" "[ -s '$backup_tar' ] && gzip -t '$backup_tar'"; then
		restore_remote_quiesced_services "$ssh_config" "$fqdn"
		die "$id backup integrity re-check failed before flash"
	fi
	boot_before="$(remote_exec "$ssh_config" "$fqdn" cat /proc/sys/kernel/random/boot_id)"
	echo "sysupgrade starting: $id (backup=$backup_tar)"
	set +e
	remote_exec "$ssh_config" "$fqdn" \
		"nohup sh -c \"sleep 2; exec sysupgrade -f '$backup_tar' '$verified_path'\" >/data/firmware-cd/last-upgrade.log 2>&1 </dev/null &"
	set -e

	[ "$initial_wait" -le 0 ] || sleep "$initial_wait"
	while [ "$attempt" -lt "$max_attempts" ]; do
		if boot_after="$(remote_exec "$ssh_config" "$fqdn" cat /proc/sys/kernel/random/boot_id 2>/dev/null)"; then
			if [ "$boot_after" != "$boot_before" ] &&
				boot_commit="$(remote_exec "$ssh_config" "$fqdn" cat /etc/openwrt-ci/firmware-commit 2>/dev/null)" &&
				[ "$boot_commit" = "$expected_commit" ] &&
				preflight_record "$record" "$ssh_config" >/dev/null; then
				if health_tsv="$(verify_post_boot_business_health "$record" "$ssh_config" 2>&1)"; then
					case "$id" in
						cpe-5g-s*)
							if client_udx="$(verify_cpe_tailnet_udx_from_runner "$fqdn" 2>&1)"; then
								echo "tailnet_udx_client=${client_udx}"
							else
								last_health_detail="$client_udx"
								attempt=$((attempt + 1))
								[ "$poll_interval" -le 0 ] || sleep "$poll_interval"
								continue
							fi
							;;
					esac
					remote_exec "$ssh_config" "$fqdn" "rm -f '$remote_path' '$guard_remote'" >/dev/null 2>&1 || true
					emit_acceptance_summary "$id" "$board" "$boot_before" "$boot_after" "$boot_commit" "$health_tsv"
					echo "post-boot acceptance passed: $id"
					prune_remote_data_hygiene "$ssh_config" "$fqdn" >/dev/null 2>&1 || true
					return 0
				else
					last_health_detail="$health_tsv"
				fi
			fi
		fi
		attempt=$((attempt + 1))
		[ "$poll_interval" -le 0 ] || sleep "$poll_interval"
	done
	if [ -n "$last_health_detail" ]; then
		echo "ERROR: last business health failure for $id: $last_health_detail" >&2
	fi
	die "post-boot acceptance timed out for $id"
}

upgrade() {
	local inventory="$1" target="$2" images_dir="$3" ssh_config="$4" record id image expected_commit
	local -a _records=()
	[ -f "$images_dir/images.tsv" ] || die "verified image manifest is missing"
	mapfile -t _records < <(records_for_target "$inventory" "$target")
	for record in "${_records[@]}"; do
		[ -n "$record" ] || continue
		id="$(jq -r '.id' <<<"$record")"
		image="$(awk -F '\t' -v id="$id" '$1 == id { print $2 }' "$images_dir/images.tsv")"
		expected_commit="$(awk -F '\t' -v id="$id" '$1 == id { print $3 }' "$images_dir/images.tsv")"
		[ -n "$image" ] || die "verified image is missing from manifest for $id"
		upgrade_record "$record" "$ssh_config" "$image" "$expected_commit"
	done
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
	command="${1:-}"
	shift || true
	case "$command" in
		--help|-h)
			print_help
			;;
		validate-inventory)
			[ "${1:-}" = --inventory ] && [ -n "${2:-}" ] || usage
			validate_inventory "$2"
			;;
		validate-run)
			[ "${1:-}" = --run-id ] && [ -n "${2:-}" ] && [ "${3:-}" = --target ] && [ -n "${4:-}" ] || usage
			validate_run "$2" "$4"
			;;
		preflight)
			[ "${1:-}" = --inventory ] && inventory="${2:-}" && [ "${3:-}" = --target ] && target="${4:-}" && [ "${5:-}" = --ssh-config ] && ssh_config="${6:-}" || usage
			preflight "$inventory" "$target" "$ssh_config"
			;;
		fetch-verify)
			[ "${1:-}" = --inventory ] && inventory="${2:-}" && [ "${3:-}" = --target ] && target="${4:-}" && [ "${5:-}" = --run-id ] && run_id="${6:-}" && [ "${7:-}" = --output ] && output_dir="${8:-}" || usage
			fetch_verify "$inventory" "$target" "$run_id" "$output_dir"
			;;
		upgrade)
			[ "${1:-}" = --inventory ] && inventory="${2:-}" && [ "${3:-}" = --target ] && target="${4:-}" && [ "${5:-}" = --images-dir ] && images_dir="${6:-}" && [ "${7:-}" = --ssh-config ] && ssh_config="${8:-}" || usage
			upgrade "$inventory" "$target" "$images_dir" "$ssh_config"
			;;
		*) usage ;;
	esac
fi
