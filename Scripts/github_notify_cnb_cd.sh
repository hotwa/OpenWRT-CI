#!/usr/bin/env bash
set -euo pipefail

die() {
  echo "::error::$*" >&2
  exit 1
}

resolve_cnb_trigger() {
  local family="$1"
  local policy="$2"

  case "$policy" in
    preflight|canary|all) ;;
    *) die "Unsupported CNB_AUTO_CD_POLICY: ${policy} (expected: canary, all, or preflight)" ;;
  esac

  case "$family" in
    cs07)
      TARGET="cs07-10"
      RUN_ID_VAR="CS07_BUILD_RUN_ID"
      ;;
    mesh)
      TARGET="ss01-12,cs02-11"
      RUN_ID_VAR="MESH_BUILD_RUN_ID"
      ;;
    mesh_ss01)
      TARGET="ss01-12"
      RUN_ID_VAR="MESH_BUILD_RUN_ID"
      ;;
    mesh_cs02)
      TARGET="cs02-11"
      RUN_ID_VAR="MESH_BUILD_RUN_ID"
      ;;
    cpe5g)
      TARGET="cpe-5g-s13"
      RUN_ID_VAR="CPE5G_BUILD_RUN_ID"
      ;;
    *)
      die "Unsupported BUILD_FAMILY: ${family} (expected: cs07, mesh, mesh_ss01, mesh_cs02, or cpe5g)"
      ;;
  esac

  EVENT="api_trigger_cd_preflight"
  CONFIRM_FLASH=""
  case "$policy" in
    preflight)
      EVENT="api_trigger_cd_preflight"
      ;;
    canary)
      if [ "$family" = "cs07" ]; then
        EVENT="api_trigger_cd_deploy"
        CONFIRM_FLASH="FLASH-APPROVED"
      fi
      ;;
    all)
      EVENT="api_trigger_cd_deploy"
      CONFIRM_FLASH="FLASH-APPROVED"
      ;;
  esac
}

build_payload() {
  local event="$1"
  local title="$2"
  local target="$3"
  local run_id_var="$4"
  local run_id="$5"
  local confirm_flash="$6"

  if [ -n "$confirm_flash" ]; then
    jq -n \
      --arg branch "main" \
      --arg event "$event" \
      --arg title "$title" \
      --arg target "$target" \
      --arg run_id_var "$run_id_var" \
      --arg run_id "$run_id" \
      --arg confirm_flash "$confirm_flash" \
      '{
        branch: $branch,
        event: $event,
        title: $title,
        env: ({TARGET: $target, CONFIRM_FLASH: $confirm_flash} + {($run_id_var): $run_id})
      }'
  else
    jq -n \
      --arg branch "main" \
      --arg event "$event" \
      --arg title "$title" \
      --arg target "$target" \
      --arg run_id_var "$run_id_var" \
      --arg run_id "$run_id" \
      '{
        branch: $branch,
        event: $event,
        title: $title,
        env: ({TARGET: $target} + {($run_id_var): $run_id})
      }'
  fi
}

main() {
  local token="${CNB_API_TOKEN:-}"
  if [ -z "$token" ]; then
    echo "::notice::CNB_API_TOKEN is not configured; skipping automatic CNB CD trigger."
    return 0
  fi

  local repo="${CNB_REPO:-b2233/openwrt-ci}"
  local api_base="${CNB_API_BASE:-https://api.cnb.cool}"
  api_base="${api_base%/}"
  local family="${BUILD_FAMILY:-}"
  local run_id="${BUILD_RUN_ID:-}"
  local head_sha="${BUILD_HEAD_SHA:-}"
  local policy="${CNB_AUTO_CD_POLICY:-canary}"

  [ -n "$repo" ] || die "CNB_REPO must not be empty"
  [ -n "$api_base" ] || die "CNB_API_BASE must not be empty"
  [ -n "$family" ] || die "BUILD_FAMILY is required (cs07, mesh, mesh_ss01, mesh_cs02, or cpe5g)"
  [[ "$run_id" =~ ^[0-9]+$ ]] || die "BUILD_RUN_ID must be numeric (got: ${run_id})"

  resolve_cnb_trigger "$family" "$policy"

  local mode="preflight"
  if [ "$EVENT" = "api_trigger_cd_deploy" ]; then
    mode="deploy"
  fi

  local title="GH ${family} #${run_id} [${mode}]"
  if [ -n "$head_sha" ]; then
    title="GH ${family} #${run_id} (${head_sha:0:8}) [${mode}]"
  fi

  command -v jq >/dev/null 2>&1 || die "jq is required to build the CNB API payload"
  command -v curl >/dev/null 2>&1 || die "curl is required to trigger the CNB API"

  local payload
  payload="$(build_payload "$EVENT" "$title" "$TARGET" "$RUN_ID_VAR" "$run_id" "$CONFIRM_FLASH")" ||
    die "Failed to build CNB API request payload"

  local url="${api_base}/${repo}/-/build/start"
  local response
  response="$(curl -fsSL -X POST "$url" \
    -H "Authorization: Bearer ${token}" \
    -H "Accept: application/vnd.cnb.api+json" \
    -H "Content-Type: application/json" \
    -d "$payload")" ||
    die "Failed to trigger CNB build (family=${family}, policy=${policy}, event=${EVENT}, target=${TARGET}, run_id=${run_id})"

  local sn=""
  local log_url=""
  if [ -n "$response" ]; then
    sn="$(printf '%s' "$response" | jq -r '.sn // empty' 2>/dev/null || true)"
    log_url="$(printf '%s' "$response" | jq -r '.buildLogUrl // empty' 2>/dev/null || true)"
  fi

  echo "Triggered CNB CD: family=${family} policy=${policy} event=${EVENT} target=${TARGET} run_id=${run_id}${sn:+ sn=${sn}}${log_url:+ log=${log_url}}"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main "$@"
fi
