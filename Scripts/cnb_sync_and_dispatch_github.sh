#!/usr/bin/env bash
# Fast-forward clean CNB main commits to public GitHub hotwa/OpenWRT-CI and
# selectively dispatch heavy firmware build workflows only for affected targets.
# Security invariants:
#   - Never print GITHUB_SYNC_PAT or embed tokens in remote URLs or logs.
#   - Refuse push if unencrypted secrets or forbidden config patterns appear.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

GITHUB_REPO="${GITHUB_REPO:-hotwa/OpenWRT-CI}"
GITHUB_REMOTE_URL="https://github.com/${GITHUB_REPO}.git"
BASE_REF="${CNB_BEFORE_SHA:-}"
HEAD_REF="${CNB_COMMIT:-HEAD}"
FORCE_DISPATCH="${FORCE_FIRMWARE_BUILD_DISPATCH:-false}"

scan_repo_safety() {
  local hits
  # Block any tracked CNB keystore / private credential files from reaching public GitHub.
  if git ls-files | grep -E '(^|/)(openwrt-ci-secrets|\.env(\..+)?|id_ed25519|.*_ed25519|.*\.agekey)$' >/dev/null; then
    echo "ERROR: cnb-sync: tracked private credential file detected; aborting public GitHub sync" >&2
    exit 1
  fi

  local hs_prefix="hskey-auth-"
  local age_prefix="AGE-SECRET-KEY-"
  local pat_prefix="ghp_"
  local fpat_prefix="github_pat_"
  hits="$(git grep -n -E "(${hs_prefix}[A-Za-z0-9_-]{16,}|${age_prefix}1[A-Z0-9]{20,}|${pat_prefix}[A-Za-z0-9]{20,}|${fpat_prefix}[A-Za-z0-9_]{20,})" -- ':!tests/' || true)"
  if [ -n "$hits" ]; then
    echo "ERROR: cnb-sync: potential secret literal detected (line content suppressed)" >&2
    printf '%s\n' "$hits" | cut -d: -f1,2 >&2
    exit 1
  fi
}

classify_changed_files() {
  local files="$1"
  DISPATCH_CS07=0
  DISPATCH_SS01=0
  DISPATCH_CS02=0
  DISPATCH_CPE5G=0

  if [ "$FORCE_DISPATCH" = true ]; then
    DISPATCH_CS07=1
    DISPATCH_SS01=1
    DISPATCH_CS02=1
    DISPATCH_CPE5G=1
    return 0
  fi
  if [ "${SKIP_FIRMWARE_BUILD_DISPATCH:-false}" = true ]; then
    return 0
  fi

  local path
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    case "$path" in
      .cnb.yml|.cnb/*|docs/*|README.md|AGENTS.md|.gitignore|.gitattributes)
        continue
        ;;
      Scripts/cnb_*.sh|Scripts/FirmwareFleetDeploy.sh|Scripts/github_notify_cnb_cd.sh|Scripts/fleet_resource_probe.sh|Scripts/probe_re_*.sh|Scripts/fleet_acceptance_check.sh|docker/fleet-cd/*|tests/*|.github/workflows/FIRMWARE-FLEET-CD.yml)
        continue
        ;;
      Scripts/ConfigureCpe*.sh|Scripts/cpe5g*|Scripts/fetch_cpe_api_image.py|Scripts/patch_mwan3_nft_compat.py|Config/IPQ60XX-706-WIFI.txt|.github/workflows/CPE-5G.yml)
        DISPATCH_CPE5G=1
        ;;
      Config/IPQ60XX-RE-CS-07-NOWIFI.txt|.github/workflows/RE-CS-07-BUILD.yml)
        DISPATCH_CS07=1
        ;;
      Config/IPQ60XX-RE-SS-01.txt)
        DISPATCH_SS01=1
        ;;
      Config/IPQ60XX-RE-CS-02.txt|Scripts/office-re-cs-02/*|package/picoclaw/*|package/luci-app-picoclaw/*|package/omp-runtime/*|package/acp-mcpd/*)
        DISPATCH_CS02=1
        ;;
      .github/workflows/RE-Mesh-BUILD.yml)
        DISPATCH_SS01=1
        DISPATCH_CS02=1
        ;;
      Config/GENERAL.txt|Config/*.txt|Scripts/*|files/*|feeds/*|patches/*|package/*|.github/workflows/WRT-CORE.yml)
        DISPATCH_CS07=1
        DISPATCH_SS01=1
        DISPATCH_CS02=1
        ;;
      *)
        ;;
    esac
  done <<<"$files"
}

main() {
  local askpass_file changed_files
  : "${GITHUB_SYNC_PAT:?GITHUB_SYNC_PAT is required from CNB keystore}"
  scan_repo_safety

  askpass_file="$(mktemp)"
  # Expand path now because `local` variables leave scope before EXIT traps fire under `set -u`.
  # shellcheck disable=SC2064
  trap "rm -f '$askpass_file'" EXIT
  chmod 0700 "$askpass_file"
  cat > "$askpass_file" <<'EOF'
#!/bin/sh
case "$1" in
  *Username*|*username*) printf '%s\n' "${GITHUB_SYNC_USER:-x-access-token}" ;;
  *Password*|*password*) printf '%s\n' "$GITHUB_SYNC_PAT" ;;
  *) printf '\n' ;;
esac
EOF

  echo "Syncing clean commit to ${GITHUB_REPO} main (fast-forward only)..."
  GIT_TERMINAL_PROMPT=0 GIT_ASKPASS="$askpass_file" \
    git push "$GITHUB_REMOTE_URL" "${HEAD_REF}:refs/heads/main"

  if [ -n "$BASE_REF" ] && [[ "$BASE_REF" =~ ^[0-9a-f]{40}$ ]] && [ "$BASE_REF" != "0000000000000000000000000000000000000000" ] && git cat-file -e "${BASE_REF}^{commit}" 2>/dev/null; then
    changed_files="$(git diff --name-only "$BASE_REF" "$HEAD_REF")"
  elif git rev-parse --verify "${HEAD_REF}~1" >/dev/null 2>&1; then
    changed_files="$(git diff --name-only "${HEAD_REF}~1" "$HEAD_REF")"
  else
    changed_files=""
  fi

  if git log -1 --pretty=%B "$HEAD_REF" 2>/dev/null | grep -Fq '[skip-fw-build]'; then
    SKIP_FIRMWARE_BUILD_DISPATCH=true
  fi
  classify_changed_files "$changed_files"
  echo "Dispatch plan: cs07=${DISPATCH_CS07} ss01=${DISPATCH_SS01} cs02=${DISPATCH_CS02} cpe5g=${DISPATCH_CPE5G}"

  export GH_TOKEN="$GITHUB_SYNC_PAT"
  if [ "$DISPATCH_CS07" -eq 1 ]; then
    echo "Dispatching RE-CS-07-BUILD.yml..."
    gh workflow run RE-CS-07-BUILD.yml --repo "$GITHUB_REPO" --ref main
  fi
  if [ "$DISPATCH_SS01" -eq 1 ] && [ "$DISPATCH_CS02" -eq 1 ]; then
    echo "Dispatching RE-Mesh-BUILD.yml (BUILD_TARGET=all)..."
    gh workflow run RE-Mesh-BUILD.yml --repo "$GITHUB_REPO" --ref main -f BUILD_TARGET=all
  elif [ "$DISPATCH_SS01" -eq 1 ]; then
    echo "Dispatching RE-Mesh-BUILD.yml (BUILD_TARGET=re-ss-01)..."
    gh workflow run RE-Mesh-BUILD.yml --repo "$GITHUB_REPO" --ref main -f BUILD_TARGET=re-ss-01
  elif [ "$DISPATCH_CS02" -eq 1 ]; then
    echo "Dispatching RE-Mesh-BUILD.yml (BUILD_TARGET=re-cs-02)..."
    gh workflow run RE-Mesh-BUILD.yml --repo "$GITHUB_REPO" --ref main -f BUILD_TARGET=re-cs-02
  fi
  if [ "$DISPATCH_CPE5G" -eq 1 ]; then
    echo "Dispatching CPE-5G.yml..."
    gh workflow run CPE-5G.yml --repo "$GITHUB_REPO" --ref main \
      -f BUILD_BASELINE_A=false -f WAN_PROTOCOL=dhcp -f TEST=false -f DEBUG_SSH=false
  fi
  if [ "$DISPATCH_CS07" -eq 0 ] && [ "$DISPATCH_SS01" -eq 0 ] && [ "$DISPATCH_CS02" -eq 0 ] && [ "$DISPATCH_CPE5G" -eq 0 ]; then
    echo "No firmware build workflow triggered for this commit."
  fi
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main "$@"
fi
