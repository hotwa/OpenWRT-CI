#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
POLICY="$ROOT_DIR/docs/agent-runtime-version-policy.md"
RELEASE="$ROOT_DIR/docs/agent-runtime-release.md"
AGENTS="$ROOT_DIR/AGENTS.md"
README="$ROOT_DIR/README.md"
WORKFLOW="$ROOT_DIR/.github/workflows/Agent-Runtime-Bump.yml"

fail() { echo "agent runtime docs policy: $*" >&2; exit 1; }
for path in "$POLICY" "$RELEASE" "$AGENTS" "$README" "$WORKFLOW"; do
  [ -f "$path" ] || fail "missing $path"
done

grep -Fq "workflow_dispatch:" "$WORKFLOW" || fail "workflow lost manual dispatch trigger"
if grep -Eq "cron: ['\"]?0 \* \* \* \*['\"]?" "$WORKFLOW"; then
  fail "workflow is still scheduled hourly; the bump is manual-dispatch only"
fi
for doc in "$POLICY" "$RELEASE" "$AGENTS" "$README"; do
  if grep -Eq "每小时|hourly|0 \* \* \* \*" "$doc"; then
    fail "documentation still advertises the retired hourly schedule: $doc"
  fi
done
for term in 'Pi / CommandCode' '已签名的不可变 generation' 'Node.js' 'CPython 3.13' '固件不预置任何用户' '/data/node'; do
  grep -Fq "$term" "$POLICY" || fail "policy omits $term"
done
for term in 'CommandCode' 'Pi' 'Multica' 'generation'; do
  grep -Eqi "$term" "$RELEASE" "$AGENTS" "$README" || fail "runtime documentation omits $term"
done
for retired in 'OpenCode' 'Hermes' 'build_hermes_core.sh' 'Python 3.12 (`uv`)'; do
  if grep -Fq "$retired" "$POLICY" "$RELEASE" "$AGENTS" "$README"; then
    fail "current policy-facing documentation still advertises $retired"
  fi
done

echo "agent runtime documentation policy tests passed"
