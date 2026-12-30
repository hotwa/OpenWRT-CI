#!/usr/bin/env bash
# CNB-side controller for Wuhan Headscale Tailnet preflight and guarded serial
# OpenWrt sysupgrade -b/-f rollout. All secrets come from CNB keystore imports
# and are written exclusively to an ephemeral 0700 temp directory cleaned on EXIT.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
INVENTORY="$ROOT_DIR/Config/firmware-fleet.json"
FLEET_SCRIPT="$SCRIPT_DIR/FirmwareFleetDeploy.sh"

die() {
  echo "ERROR: cnb-cd: $*" >&2
  exit 1
}

send_cd_alert() {
  local level="$1" title="$2" body="$3"
  local url="${CD_ALERT_WEBHOOK_URL:-}"
  [ -n "$url" ] || return 0
  command -v curl >/dev/null 2>&1 || return 0
  local fmt="${CD_ALERT_FORMAT:-auto}"
  if [ "$fmt" = "auto" ]; then
    case "$url" in
      *qyapi.weixin.qq.com*) fmt="wecom" ;;
      *ntfy*|*notify.*|*/openwrt-cd*|*/alerts*) fmt="ntfy" ;;
      *) fmt="json" ;;
    esac
  fi
  if [ "$fmt" = "ntfy" ]; then
    local prio="default" tag="white_check_mark"
    local -a auth_args=()
    if [ "$level" = "error" ]; then
      prio="high"
      tag="rotating_light"
    fi
    if [ -n "${CD_ALERT_TOKEN:-}" ]; then
      auth_args=(-H "Authorization: Bearer ${CD_ALERT_TOKEN}")
    fi
    local http_code
    http_code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 \
      "${auth_args[@]}" \
      -H "Title: ${title}" \
      -H "Priority: ${prio}" \
      -H "Tags: ${tag}" \
      -d "$body" "$url" 2>/dev/null || echo "curl_err")"
    if [ "$http_code" != "200" ] && [ "$http_code" != "201" ] && [ "$http_code" != "204" ]; then
      echo "WARN: cnb-cd: alert webhook failed (http=${http_code}, ignored)" >&2
    fi
  elif [ "$fmt" = "wecom" ]; then
    local payload
    payload="$(jq -cn --arg title "$title" --arg text "$body" \
      '{msgtype: "text", text: {content: ($title + "\n" + $text)}}' 2>/dev/null || true)"
    [ -n "$payload" ] || return 0
    curl -fsS --max-time 10 -H "Content-Type: application/json" -d "$payload" "$url" >/dev/null 2>&1 \
      || echo "WARN: cnb-cd: alert webhook failed (ignored)" >&2
  else
    local payload http_code
    payload="$(jq -cn --arg level "$level" --arg title "$title" --arg text "$body" \
      '{level: $level, title: $title, text: $text, msgtype: "text", content: ($title + "\n" + $text)}' 2>/dev/null || true)"
    [ -n "$payload" ] || return 0
    http_code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 -H "Content-Type: application/json" -d "$payload" "$url" 2>/dev/null || echo "curl_err")"
    if [ "$http_code" != "200" ] && [ "$http_code" != "201" ] && [ "$http_code" != "204" ]; then
      echo "WARN: cnb-cd: alert webhook failed (http=${http_code}, ignored)" >&2
    fi
  fi
}

need_build_run_ids() {
  local target="$1" need_cs07=0 need_mesh=0 need_cpe5g=0 item
  case "$target" in
    all) need_cs07=1; need_mesh=1; need_cpe5g=1 ;;
    *)
      IFS=',' read -r -a _items <<<"$target"
      for item in "${_items[@]}"; do
        case "$item" in
          cs07-[0-9]*) need_cs07=1 ;;
          ss01-[0-9]*|cs02-[0-9]*) need_mesh=1 ;;
          cpe-5g-s[0-9]*) need_cpe5g=1 ;;
          *) die "unregistered target: $item" ;;
        esac
      done
      ;;
  esac
  if [ "$need_cs07" -eq 1 ]; then
    [[ "${CS07_BUILD_RUN_ID:-}" =~ ^[1-9][0-9]*$ ]] || die "CS07_BUILD_RUN_ID is required for target $target"
  fi
  if [ "$need_mesh" -eq 1 ]; then
    [[ "${MESH_BUILD_RUN_ID:-}" =~ ^[1-9][0-9]*$ ]] || die "MESH_BUILD_RUN_ID is required for target $target"
  fi
  if [ "$need_cpe5g" -eq 1 ]; then
    [[ "${CPE5G_BUILD_RUN_ID:-}" =~ ^[1-9][0-9]*$ ]] || die "CPE5G_BUILD_RUN_ID is required for target $target"
  fi
}

check_deploy_approval() {
  local event="${CNB_BUILD_EVENT:-}"
  case "$event" in
    tag_deploy.canary-cs07|tag_deploy.fleet-serial-prod)
      echo "Approval gate verified via CNB tag deployment event: $event"
      return 0
      ;;
  esac
  if [ "${CONFIRM_FLASH:-}" = "FLASH-APPROVED" ]; then
    echo "Approval gate verified via explicit CONFIRM_FLASH token."
    return 0
  fi
  die "deploy refused: use an approved tag_deploy environment or set CONFIRM_FLASH=FLASH-APPROVED"
}

write_secret_files() {
  local secret_dir="$1"
  umask 077
  install -d -m 700 "$secret_dir"
  printf '%s\n' "$FIRMWARE_CD_SSH_PRIVATE_KEY" > "$secret_dir/id_ed25519"
  printf '%s\n' "$FIRMWARE_CD_KNOWN_HOSTS" > "$secret_dir/known_hosts"
  chmod 0600 "$secret_dir/id_ed25519" "$secret_dir/known_hosts"
  if [ -n "${FIRMWARE_CD_AGE_PRIVATE_KEY:-}" ]; then
    printf '%s\n' "$FIRMWARE_CD_AGE_PRIVATE_KEY" > "$secret_dir/age.key"
    chmod 0600 "$secret_dir/age.key"
    export FIRMWARE_CD_AGE_KEY_FILE="$secret_dir/age.key"
  fi
  cat > "$secret_dir/ssh_config" <<EOF
Host *
  IdentityFile $secret_dir/id_ed25519
  UserKnownHostsFile $secret_dir/known_hosts
  StrictHostKeyChecking yes
  IdentitiesOnly yes
  ConnectTimeout 20
  ServerAliveInterval 15
  ServerAliveCountMax 4
  ProxyCommand nc -x 127.0.0.1:1055 -X 5 %h %p
EOF
  chmod 0600 "$secret_dir/ssh_config"
}

main() {
  local mode="${CNB_CD_MODE:-preflight}" target="${TARGET:-all}" event="${CNB_BUILD_EVENT:-}"
  local work_dir secret_dir artifacts_dir ts_env_file

  case "$mode" in
    preflight|deploy) ;;
    *) die "invalid CNB_CD_MODE: $mode" ;;
  esac

  if [ "$event" = "tag_deploy.canary-cs07" ]; then
    target="cs07-10"
  elif [ "$event" = "tag_deploy.fleet-serial-prod" ]; then
    target="all"
  fi

  : "${HEADSCALE_AUTHKEY:?HEADSCALE_AUTHKEY is required from CNB keystore}"
  : "${HEADSCALE_LOGIN:?HEADSCALE_LOGIN is required from CNB keystore}"
  : "${FIRMWARE_CD_SSH_PRIVATE_KEY:?FIRMWARE_CD_SSH_PRIVATE_KEY is required from CNB keystore}"
  : "${FIRMWARE_CD_KNOWN_HOSTS:?FIRMWARE_CD_KNOWN_HOSTS is required from CNB keystore}"

  if [ "$mode" = deploy ]; then
    check_deploy_approval
    : "${GITHUB_READ_PAT:?GITHUB_READ_PAT is required to download private-encrypted artifacts}"
    : "${FIRMWARE_CD_AGE_PRIVATE_KEY:?FIRMWARE_CD_AGE_PRIVATE_KEY is required to decrypt artifacts}"
    need_build_run_ids "$target"
  fi

  bash "$FLEET_SCRIPT" validate-inventory --inventory "$INVENTORY"

  work_dir="$(mktemp -d "${RUNNER_TEMP:-/tmp}/cnb-fleet-cd-XXXXXX")"
  secret_dir="$work_dir/secrets"
  artifacts_dir="$work_dir/artifacts"
  ts_env_file="$work_dir/tailscale-env"
  _CNB_CD_CLEANUP_DIR="$work_dir"
  _CNB_CD_ALERT_MODE="$mode"
  _CNB_CD_ALERT_TARGET="$target"
  _CNB_CD_ALERT_SN="${CNB_BUILD_SN:-${CNB_BUILD_NUMBER:-${CNB_PIPELINE_ID:-local}}}"
  cleanup() {
    local rc=$?
    bash "$SCRIPT_DIR/cleanup_ci_tailscale.sh" >/dev/null 2>&1 || true
    if [ "$rc" -ne 0 ]; then
      send_cd_alert error \
        "OpenWrt CD failed (${_CNB_CD_ALERT_MODE}: ${_CNB_CD_ALERT_TARGET})" \
        "mode=${_CNB_CD_ALERT_MODE} target=${_CNB_CD_ALERT_TARGET} sn=${_CNB_CD_ALERT_SN} rc=${rc} (no secret included; inspect CNB build log)"
    fi
    [ -n "${_CNB_CD_CLEANUP_DIR:-}" ] && rm -rf "$_CNB_CD_CLEANUP_DIR"
  }
  trap cleanup EXIT

  write_secret_files "$secret_dir"
  export GH_TOKEN="${GITHUB_READ_PAT:-${GITHUB_SYNC_PAT:-}}"
  export FIRMWARE_CD_SUMMARY_FILE="$work_dir/acceptance-summary.md"

  echo "Enrolling ephemeral CNB CD runner into Wuhan Headscale Tailnet..."
  RUNNER_TEMP="$work_dir" \
  CI_DEBUG_ENV_FILE="$ts_env_file" \
  CI_TSCALE_HOSTNAME_PREFIX="${CI_TSCALE_HOSTNAME_PREFIX:-cnb-cd}" \
  GITHUB_RUN_ID="${CNB_BUILD_NUMBER:-${CNB_PIPELINE_ID:-local}}" \
  GITHUB_RUN_ATTEMPT="1" \
    bash "$SCRIPT_DIR/setup_ci_tailscale.sh"

  if [ -f "$ts_env_file" ]; then
    # shellcheck source=/dev/null
    . "$ts_env_file"
    export CI_TSCALE_PID="${CI_TSCALE_PID:-}"
  fi

  echo "=== Phase 1: Read-only Tailnet preflight (target=$target) ==="
  bash "$FLEET_SCRIPT" preflight \
    --inventory "$INVENTORY" \
    --target "$target" \
    --ssh-config "$secret_dir/ssh_config"

  if [ "$mode" = preflight ]; then
    if [ -n "${CS07_BUILD_RUN_ID:-}" ] || [ -n "${MESH_BUILD_RUN_ID:-}" ] || [ -n "${CPE5G_BUILD_RUN_ID:-}" ]; then
      echo "=== Phase 2: Optional artifact fetch/decrypt/verify (read-only) ==="
      [ -n "$GH_TOKEN" ] || die "GITHUB_READ_PAT is required when build Run IDs are supplied to preflight"
      need_build_run_ids "$target"
      bash "$FLEET_SCRIPT" fetch-verify \
        --inventory "$INVENTORY" \
        --target "$target" \
        --run-id auto \
        --output "$artifacts_dir"
    fi
    echo "CNB preflight completed cleanly (no device mutation performed)."
    return 0
  fi

  echo "=== Phase 2: Download, decrypt, and verify encrypted firmware artifacts ==="
  bash "$FLEET_SCRIPT" fetch-verify \
    --inventory "$INVENTORY" \
    --target "$target" \
    --run-id auto \
    --output "$artifacts_dir"

  echo "=== Phase 3: Guarded serial sysupgrade -b/-f rollout (target=$target) ==="
  bash "$FLEET_SCRIPT" upgrade \
    --inventory "$INVENTORY" \
    --target "$target" \
    --images-dir "$artifacts_dir" \
    --ssh-config "$secret_dir/ssh_config"

  if [ -s "$FIRMWARE_CD_SUMMARY_FILE" ]; then
    echo "=== Post-boot Acceptance Summary ==="
    cat "$FIRMWARE_CD_SUMMARY_FILE"
  fi
  if [ "${CD_ALERT_ON_SUCCESS:-false}" = "true" ]; then
    send_cd_alert ok \
      "OpenWrt CD succeeded (deploy: $target)" \
      "mode=deploy target=${target} sn=${_CNB_CD_ALERT_SN} status=ok"
  fi
  echo "CNB guarded serial deploy completed cleanly."
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main "$@"
fi
