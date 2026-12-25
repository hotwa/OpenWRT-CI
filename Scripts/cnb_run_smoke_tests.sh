#!/usr/bin/env bash
# Mirror WRT-CORE.yml's Check Scripts and Repository Smoke Tests inside CNB.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

if command -v dos2unix >/dev/null 2>&1; then
  find ./ -maxdepth 3 -type f -iregex ".*\(txt\|sh\)$" \
    ! -path './.git/*' \
    ! -path './.github/workflows/Agent-Runtime-Bump.yml' \
    -exec dos2unix -q {} \; -exec chmod +x {} \; 2>/dev/null || true
fi

for test_file in ./tests/test_*.sh; do
  echo "==> Running $test_file"
  case "$test_file" in
    ./tests/test_cpe_public_management.sh|./tests/test_cpe_quota_ledger.sh)
      if [ "$(id -u)" -eq 0 ]; then
        bash "$test_file"
      else
        sudo -n env "PATH=$PATH" bash "$test_file"
      fi
      ;;
    *)
      bash "$test_file"
      ;;
  esac
done

python3 -m unittest tests.test_nikki_dns_overlay_patch
python3 -m unittest tests.test_nikki_cron_self_restart_patch
python3 -m unittest tests.test_nikki_router_selector_guard
python3 -m unittest tests.test_nikki_startup_and_nft_patch

echo "CNB repository smoke tests passed"
