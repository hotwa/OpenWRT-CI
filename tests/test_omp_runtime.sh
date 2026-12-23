#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PKG="$ROOT_DIR/package/omp-runtime"

grep -qx 'PKG_VERSION:=19.8.6' "$PKG/Makefile"
grep -qx 'PKGARCH:=all' "$PKG/Makefile"
grep -q '+libstdcpp +libgcc +ca-bundle +curl' "$PKG/Makefile"
grep -q "option version 'v19.8.6'" "$PKG/files/etc/config/omp-runtime"
grep -q "option sha256 '5cdf7ada1f740daa840b324d1bc2d4b81719ce5d02df8fbacbd612af64620c25'" "$PKG/files/etc/config/omp-runtime"
grep -q '!cat /data/pi/agent/secrets/magpie-lan-api-key' "$PKG/files/etc/omp/models.yml"
! grep -Eq '^export PI_CODING_AGENT_DIR' "$PKG/files/etc/profile.d/27-omp.sh" "$PKG/files/usr/bin/omp"
grep -qx '/etc/config/omp-runtime' "$PKG/files/lib/upgrade/keep.d/omp-runtime"
grep -qx '/etc/omp/models.yml' "$PKG/files/lib/upgrade/keep.d/omp-runtime"
! grep -q '^/data/' "$PKG/files/lib/upgrade/keep.d/omp-runtime" || fail 'separate eMMC /data/omp must not enter sysupgrade archives'
grep -q -- '-C -' "$PKG/files/usr/sbin/omp-runtime"
grep -q 'reclaiming stale omp-runtime lock' "$PKG/files/usr/sbin/omp-runtime"

for f in \
  "$PKG/files/usr/sbin/omp-runtime" \
  "$PKG/files/usr/bin/omp" \
  "$PKG/files/etc/init.d/omp-runtime" \
  "$PKG/files/etc/profile.d/27-omp.sh"; do
  sh -n "$f"
done

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# 1) Unmounted /data must refuse both manager and wrapper
: > "$TMP/mounts.empty"
if OMP_DATA_ROOT="$TMP/data" OMP_PROC_MOUNTS="$TMP/mounts.empty" OMP_ROOT_HOME="$TMP/root" \
   "$PKG/files/usr/sbin/omp-runtime" prepare >/dev/null 2>&1; then
  echo "FAIL: omp-runtime prepared without mounted /data" >&2
  exit 1
fi
if OMP_DATA_ROOT="$TMP/data" OMP_PROC_MOUNTS="$TMP/mounts.empty" \
   "$PKG/files/usr/bin/omp" --version >/dev/null 2>&1; then
  echo "FAIL: omp wrapper ran without mounted /data" >&2
  exit 1
fi
[ ! -e "$TMP/data/omp" ]
[ ! -e "$TMP/root/.omp" ]

# 2) Hash mismatch must fail closed without activating binary
printf '/dev/mmcblk0p5 %s ext4 rw,relatime 0 0\n' "$TMP/data" > "$TMP/mounts.ok"
printf '#!/bin/sh\necho mock-omp-bin\n' > "$TMP/fake-payload"
GOOD_SHA="$(sha256sum "$TMP/fake-payload" | awk '{print $1}')"
cat <<'MOCK' > "$TMP/mock-curl"
#!/bin/sh
out=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    *) shift ;;
  esac
done
cp "${FAKE_PAYLOAD:?}" "$out"
MOCK
chmod +x "$TMP/mock-curl"
export FAKE_PAYLOAD="$TMP/fake-payload"

if OMP_DATA_ROOT="$TMP/data" OMP_PROC_MOUNTS="$TMP/mounts.ok" OMP_ROOT_HOME="$TMP/root" \
   OMP_SEED_MODELS="$PKG/files/etc/omp/models.yml" OMP_CURL_BIN="$TMP/mock-curl" \
   OMP_LOCK_DIR="$TMP/omp.lock" OMP_VERSION="v19.8.6" \
   OMP_SHA256="0000000000000000000000000000000000000000000000000000000000000000" \
   OMP_DOWNLOAD_URL="https://example.invalid/omp" OMP_ENABLED=1 \
   "$PKG/files/usr/sbin/omp-runtime" install >/dev/null 2>&1; then
  echo "FAIL: omp-runtime accepted mismatched SHA-256" >&2
  exit 1
fi
[ ! -e "$TMP/data/omp/current/omp" ]

mkdir -p "$TMP/omp.lock"
printf "999999\n" > "$TMP/omp.lock/pid"
# 3) Matching SHA-256 installs cleanly, creates /root/.omp symlink, seeds models.yml idempotently
OMP_DATA_ROOT="$TMP/data" OMP_PROC_MOUNTS="$TMP/mounts.ok" OMP_ROOT_HOME="$TMP/root" \
  OMP_SEED_MODELS="$PKG/files/etc/omp/models.yml" OMP_CURL_BIN="$TMP/mock-curl" \
  OMP_LOCK_DIR="$TMP/omp.lock" OMP_VERSION="v19.8.6" OMP_SHA256="$GOOD_SHA" \
  OMP_DOWNLOAD_URL="https://example.invalid/omp" OMP_ENABLED=1 \
  "$PKG/files/usr/sbin/omp-runtime" install
[ -x "$TMP/data/omp/current/omp" ]
[ -L "$TMP/root/.omp" ]
[ "$(readlink "$TMP/root/.omp")" = "$TMP/data/omp" ]
[ "$(stat -c '%a' "$TMP/data/omp/agent/models.yml")" = "600" ]
grep -q '!cat /data/pi/agent/secrets/magpie-lan-api-key' "$TMP/data/omp/agent/models.yml"

# Existing user models.yml must never be overwritten
printf '# user-keep\n' >> "$TMP/data/omp/agent/models.yml"
OMP_DATA_ROOT="$TMP/data" OMP_PROC_MOUNTS="$TMP/mounts.ok" OMP_ROOT_HOME="$TMP/root" \
  OMP_SEED_MODELS="$PKG/files/etc/omp/models.yml" OMP_ENABLED=1 \
  "$PKG/files/usr/sbin/omp-runtime" prepare
grep -q 'user-keep' "$TMP/data/omp/agent/models.yml"

# 4) Wrapper executes installed binary cleanly
out="$(OMP_DATA_ROOT="$TMP/data" OMP_PROC_MOUNTS="$TMP/mounts.ok" \
  OMP_RUNTIME_MGR="$PKG/files/usr/sbin/omp-runtime" \
  "$PKG/files/usr/bin/omp")"
[ "$out" = "mock-omp-bin" ]

grep -Fq 'DATA_RUNTIME_STATE' "$PKG/files/etc/profile.d/27-omp.sh"
! grep -Fq 'DATA_RVICE_STATE' "$PKG/files/etc/profile.d/27-omp.sh"
# 5) --version skips omp-runtime prepare (no write attempt required)
cat > "$TMP/fake-mgr" <<'EOF'
#!/bin/sh
echo "PREPARE_CALLED:$*" >&2
exit 99
EOF
chmod +x "$TMP/fake-mgr"
ver_out="$(OMP_DATA_ROOT="$TMP/data" OMP_PROC_MOUNTS="$TMP/mounts.ok" OMP_RUNTIME_MGR="$TMP/fake-mgr" AGENT_ENV_COMMON="$ROOT_DIR/files/usr/libexec/agent-env-common.sh" "$PKG/files/usr/bin/omp" --version)"
[ "$ver_out" = "mock-omp-bin" ]
echo "PASS: test_omp_runtime.sh"
