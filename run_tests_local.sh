#!/usr/bin/env bash
set -u
cd "$(dirname "$0")" || exit 1
fail=0
for t in tests/*.sh; do
  out="/tmp/local$(basename "$t").out"
  if ! timeout 120 bash "$t" >"$out" 2>&1; then
    echo "FAIL: $t"
    tail -8 "$out"
    fail=1
  fi
done
echo "suite_exit=$fail"
