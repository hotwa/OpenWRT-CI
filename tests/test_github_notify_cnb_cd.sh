#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT_DIR/Scripts/github_notify_cnb_cd.sh"

[ -x "$SCRIPT" ] || { echo "notify script is missing or not executable" >&2; exit 1; }

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

FAKE_BIN="$WORK_DIR/bin"
mkdir -p "$FAKE_BIN"
CALL_LOG="$WORK_DIR/curl-calls.log"
PAYLOAD_FILE="$WORK_DIR/curl-payload.json"
HEADERS_FILE="$WORK_DIR/curl-headers.log"

cat > "$FAKE_BIN/curl" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
: "${MOCK_CALL_LOG:?}"
: "${MOCK_PAYLOAD_FILE:?}"
: "${MOCK_HEADERS_FILE:?}"
printf 'called\n' >> "$MOCK_CALL_LOG"
: > "$MOCK_HEADERS_FILE"
: > "$MOCK_PAYLOAD_FILE"
method=""
url=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    -X)
      method="$2"
      shift 2
      ;;
    -H)
      printf '%s\n' "$2" >> "$MOCK_HEADERS_FILE"
      shift 2
      ;;
    -d|--data)
      printf '%s' "$2" > "$MOCK_PAYLOAD_FILE"
      shift 2
      ;;
    -*)
      shift
      ;;
    *)
      url="$1"
      shift
      ;;
  esac
done
printf 'METHOD=%s\nURL=%s\n' "$method" "$url" > "$MOCK_CALL_LOG.last"
printf '{"sn":"cnb-test-123","buildLogUrl":"https://cnb.cool/b2233/openwrt-ci/-/build/logs/cnb-test-123"}\n'
MOCK
chmod +x "$FAKE_BIN/curl"

reset_mock() {
  rm -f "$CALL_LOG" "$CALL_LOG.last" "$PAYLOAD_FILE" "$HEADERS_FILE"
}

run_notify() {
  PATH="$FAKE_BIN:$PATH" \
  MOCK_CALL_LOG="$CALL_LOG" \
  MOCK_PAYLOAD_FILE="$PAYLOAD_FILE" \
  MOCK_HEADERS_FILE="$HEADERS_FILE" \
  bash "$SCRIPT"
}

SECRET_TOKEN="cnb-secret-sentinel-should-never-print"

# 1. Missing token exits 0 with notice and does not call curl.
reset_mock
out="$(CNB_API_TOKEN="" BUILD_FAMILY="cs07" BUILD_RUN_ID="12345" run_notify 2>&1)"
grep -Fq '::notice::CNB_API_TOKEN is not configured; skipping automatic CNB CD trigger.' <<<"$out" || {
  echo "missing expected notice when CNB_API_TOKEN is empty: $out" >&2
  exit 1
}
[ ! -e "$CALL_LOG" ] || { echo "curl must not be called when CNB_API_TOKEN is empty" >&2; exit 1; }

assert_no_token_leak() {
  local text="$1"
  local label="$2"
  if grep -Fq "$SECRET_TOKEN" <<<"$text"; then
    echo "CNB_API_TOKEN leaked in output for case: $label" >&2
    exit 1
  fi
}

assert_request() {
  local expected_event="$1"
  local expected_target="$2"
  local expected_run_var="$3"
  local expected_run_id="$4"
  local expected_confirm="$5"
  local label="$6"

  [ -f "$CALL_LOG" ] || { echo "curl was not called for case: $label" >&2; exit 1; }
  grep -Fxq 'METHOD=POST' "$CALL_LOG.last" || { echo "expected POST for $label" >&2; exit 1; }
  grep -Fxq 'URL=https://api.cnb.cool/b2233/openwrt-ci/-/build/start' "$CALL_LOG.last" || {
    echo "unexpected URL for $label: $(cat "$CALL_LOG.last")" >&2
    exit 1
  }
  grep -Fxq "Authorization: Bearer ${SECRET_TOKEN}" "$HEADERS_FILE" || {
    echo "missing Authorization header for $label" >&2
    exit 1
  }
  grep -Fxq 'Accept: application/vnd.cnb.api+json' "$HEADERS_FILE" || {
    echo "missing Accept header for $label" >&2
    exit 1
  }
  grep -Fxq 'Content-Type: application/json' "$HEADERS_FILE" || {
    echo "missing Content-Type header for $label" >&2
    exit 1
  }

  jq -e \
    --arg event "$expected_event" \
    --arg target "$expected_target" \
    --arg run_var "$expected_run_var" \
    --arg run_id "$expected_run_id" \
    --arg confirm "$expected_confirm" '
      .branch == "main"
      and .event == $event
      and (.title | type == "string" and length > 0)
      and .env.TARGET == $target
      and .env[$run_var] == $run_id
      and (if $confirm == "" then (.env | has("CONFIRM_FLASH") | not) else .env.CONFIRM_FLASH == $confirm end)
    ' "$PAYLOAD_FILE" >/dev/null || {
      echo "unexpected JSON payload for $label: $(cat "$PAYLOAD_FILE")" >&2
      exit 1
    }
}

# 2. Default policy (canary): cs07 deploys, mesh & cpe5g preflight.
reset_mock
out="$(CNB_API_TOKEN="$SECRET_TOKEN" BUILD_FAMILY="cs07" BUILD_RUN_ID="1001" BUILD_HEAD_SHA="abcdef1234567890" run_notify 2>&1)"
assert_no_token_leak "$out" "canary-cs07"
assert_request "api_trigger_cd_deploy" "cs07-10" "CS07_BUILD_RUN_ID" "1001" "FLASH-APPROVED" "canary-cs07"

reset_mock
out="$(CNB_API_TOKEN="$SECRET_TOKEN" CNB_AUTO_CD_POLICY="canary" BUILD_FAMILY="mesh" BUILD_RUN_ID="1002" run_notify 2>&1)"
assert_no_token_leak "$out" "canary-mesh"
assert_request "api_trigger_cd_preflight" "ss01-12,cs02-11" "MESH_BUILD_RUN_ID" "1002" "" "canary-mesh"

reset_mock
out="$(CNB_API_TOKEN="$SECRET_TOKEN" CNB_AUTO_CD_POLICY="canary" BUILD_FAMILY="mesh_cs02" BUILD_RUN_ID="1004" run_notify 2>&1)"
assert_no_token_leak "$out" "canary-mesh-cs02"
assert_request "api_trigger_cd_preflight" "cs02-11" "MESH_BUILD_RUN_ID" "1004" "" "canary-mesh-cs02"

reset_mock
out="$(CNB_API_TOKEN="$SECRET_TOKEN" CNB_AUTO_CD_POLICY="canary" BUILD_FAMILY="mesh_ss01" BUILD_RUN_ID="1005" run_notify 2>&1)"
assert_no_token_leak "$out" "canary-mesh-ss01"
assert_request "api_trigger_cd_preflight" "ss01-12" "MESH_BUILD_RUN_ID" "1005" "" "canary-mesh-ss01"

reset_mock
out="$(CNB_API_TOKEN="$SECRET_TOKEN" CNB_AUTO_CD_POLICY="canary" BUILD_FAMILY="cpe5g" BUILD_RUN_ID="1003" run_notify 2>&1)"
assert_no_token_leak "$out" "canary-cpe5g"
assert_request "api_trigger_cd_preflight" "cpe-5g-s13" "CPE5G_BUILD_RUN_ID" "1003" "" "canary-cpe5g"

# 3. Policy all: cs07, mesh, mesh_ss01, mesh_cs02, cpe5g all deploy with CONFIRM_FLASH.
reset_mock
out="$(CNB_API_TOKEN="$SECRET_TOKEN" CNB_AUTO_CD_POLICY="all" BUILD_FAMILY="cs07" BUILD_RUN_ID="2001" run_notify 2>&1)"
assert_no_token_leak "$out" "all-cs07"
assert_request "api_trigger_cd_deploy" "cs07-10" "CS07_BUILD_RUN_ID" "2001" "FLASH-APPROVED" "all-cs07"

reset_mock
out="$(CNB_API_TOKEN="$SECRET_TOKEN" CNB_AUTO_CD_POLICY="all" BUILD_FAMILY="mesh" BUILD_RUN_ID="2002" run_notify 2>&1)"
assert_no_token_leak "$out" "all-mesh"
assert_request "api_trigger_cd_deploy" "ss01-12,cs02-11" "MESH_BUILD_RUN_ID" "2002" "FLASH-APPROVED" "all-mesh"

reset_mock
out="$(CNB_API_TOKEN="$SECRET_TOKEN" CNB_AUTO_CD_POLICY="all" BUILD_FAMILY="mesh_cs02" BUILD_RUN_ID="2004" run_notify 2>&1)"
assert_no_token_leak "$out" "all-mesh-cs02"
assert_request "api_trigger_cd_deploy" "cs02-11" "MESH_BUILD_RUN_ID" "2004" "FLASH-APPROVED" "all-mesh-cs02"

reset_mock
out="$(CNB_API_TOKEN="$SECRET_TOKEN" CNB_AUTO_CD_POLICY="all" BUILD_FAMILY="mesh_ss01" BUILD_RUN_ID="2005" run_notify 2>&1)"
assert_no_token_leak "$out" "all-mesh-ss01"
assert_request "api_trigger_cd_deploy" "ss01-12" "MESH_BUILD_RUN_ID" "2005" "FLASH-APPROVED" "all-mesh-ss01"

reset_mock
out="$(CNB_API_TOKEN="$SECRET_TOKEN" CNB_AUTO_CD_POLICY="all" BUILD_FAMILY="cpe5g" BUILD_RUN_ID="2003" run_notify 2>&1)"
assert_no_token_leak "$out" "all-cpe5g"
assert_request "api_trigger_cd_deploy" "cpe-5g-s13" "CPE5G_BUILD_RUN_ID" "2003" "FLASH-APPROVED" "all-cpe5g"

# 4. Policy preflight: cs07 preflights without CONFIRM_FLASH.
reset_mock
out="$(CNB_API_TOKEN="$SECRET_TOKEN" CNB_AUTO_CD_POLICY="preflight" BUILD_FAMILY="cs07" BUILD_RUN_ID="3001" run_notify 2>&1)"
assert_no_token_leak "$out" "preflight-cs07"
assert_request "api_trigger_cd_preflight" "cs07-10" "CS07_BUILD_RUN_ID" "3001" "" "preflight-cs07"

# 5. Trailing slash in CNB_API_BASE is normalized; custom CNB_REPO supported.
reset_mock
out="$(CNB_API_TOKEN="$SECRET_TOKEN" CNB_API_BASE="https://api.cnb.cool/" CNB_REPO="org/repo" CNB_AUTO_CD_POLICY="preflight" BUILD_FAMILY="mesh" BUILD_RUN_ID="3002" run_notify 2>&1)"
assert_no_token_leak "$out" "custom-base-repo"
grep -Fxq 'URL=https://api.cnb.cool/org/repo/-/build/start' "$CALL_LOG.last" || {
  echo "expected normalized custom URL: $(cat "$CALL_LOG.last")" >&2
  exit 1
}

# 6. Invalid policy, family, and non-numeric run ID fail cleanly without calling curl.
for case_spec in \
  "invalid-policy|bogus|cs07|4001" \
  "invalid-family|canary|unknown|4002" \
  "non-numeric-run|canary|cs07|12abc" \
  "empty-run|canary|cs07|" \
  "empty-family|canary||4003"; do
  IFS='|' read -r label policy family run_id <<<"$case_spec"
  reset_mock
  if out="$(CNB_API_TOKEN="$SECRET_TOKEN" CNB_AUTO_CD_POLICY="$policy" BUILD_FAMILY="$family" BUILD_RUN_ID="$run_id" run_notify 2>&1)"; then
    echo "expected failure for case: $label" >&2
    exit 1
  fi
  assert_no_token_leak "$out" "$label"
  [ ! -e "$CALL_LOG" ] || { echo "curl must not be called on invalid input: $label" >&2; exit 1; }
done

# 7. Sourcing works cleanly without invoking main.
reset_mock
bash -c 'set -euo pipefail; source "$1"; resolve_cnb_trigger mesh canary; [ "$EVENT" = "api_trigger_cd_preflight" ] && [ "$TARGET" = "ss01-12,cs02-11" ] && [ "$RUN_ID_VAR" = "MESH_BUILD_RUN_ID" ] && [ -z "$CONFIRM_FLASH" ]' _ "$SCRIPT"

echo "github_notify_cnb_cd tests passed"
