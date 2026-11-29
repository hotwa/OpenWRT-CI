#!/usr/bin/env bash
cd /mnt/c/Users/pylyz/AppData/Local/Temp/owrt-main || exit 1
for t in "$@"; do
  echo "--- $t"
  bash "$t" >/tmp/x.out 2>&1
  echo "rc=$?"
  tail -8 /tmp/x.out
done
