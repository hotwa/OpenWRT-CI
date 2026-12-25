#!/usr/bin/env bash
# Idempotent dependency bootstrap for CNB ubuntu:24.04 pipeline containers.
set -euo pipefail

MODE="${1:-}"
install_node24() {
  local node_major=0 node_ver="24.20.0" arch tmp_dir url
  if command -v node >/dev/null 2>&1; then
    node_major="$(node -p 'process.versions.node.split(".")[0]' 2>/dev/null || echo 0)"
  fi
  if [ "$node_major" -ge 22 ]; then
    node --version
    return 0
  fi
  arch="$(uname -m)"
  case "$arch" in
    x86_64) arch=x64 ;;
    aarch64|arm64) arch=arm64 ;;
    *)
      echo "ERROR: unsupported architecture for Node 24: $arch" >&2
      exit 1
      ;;
  esac
  tmp_dir="$(mktemp -d)"
  trap 'rm -rf "$tmp_dir"' RETURN
  for base in "https://npmmirror.com/mirrors/node" "https://nodejs.org/dist"; do
    url="${base}/v${node_ver}/node-v${node_ver}-linux-${arch}.tar.xz"
    if curl -fsSL --retry 2 --connect-timeout 20 --max-time 180 "$url" -o "$tmp_dir/node.tar.xz"; then
      $SUDO tar -xJf "$tmp_dir/node.tar.xz" -C /usr/local --strip-components=1
      node --version
      return 0
    fi
  done
  echo "ERROR: failed to download Node.js v${node_ver} for linux-${arch}" >&2
  exit 1
}

case "$MODE" in
  smoke|sync|cd) ;;
  *)
    echo "Usage: $0 <smoke|sync|cd>" >&2
    exit 2
    ;;
esac

if [ "$(id -u)" -eq 0 ]; then
  SUDO=""
elif command -v sudo >/dev/null 2>&1; then
  SUDO="sudo"
else
  SUDO=""
fi

export DEBIAN_FRONTEND=noninteractive
export TZ="${TZ:-UTC}"
if [ "$(id -u)" -eq 0 ] && [ ! -e /etc/localtime ]; then
  ln -sf /usr/share/zoneinfo/Etc/UTC /etc/localtime 2>/dev/null || true
  printf "%s\n" "Etc/UTC" > /etc/timezone 2>/dev/null || true
fi

APT_UPDATED=0

switch_to_tencent_mirror() {
  local changed=0
  if [ -f /etc/apt/sources.list.d/ubuntu.sources ] && grep -q 'archive\.ubuntu\.com\|security\.ubuntu\.com' /etc/apt/sources.list.d/ubuntu.sources; then
    $SUDO cp -a /etc/apt/sources.list.d/ubuntu.sources /tmp/ubuntu.sources.orig
    $SUDO sed -i 's|http://archive.ubuntu.com/ubuntu|http://mirrors.cloud.tencent.com/ubuntu|g; s|http://security.ubuntu.com/ubuntu|http://mirrors.cloud.tencent.com/ubuntu|g' /etc/apt/sources.list.d/ubuntu.sources
    changed=1
  fi
  if [ -f /etc/apt/sources.list ] && grep -q 'archive\.ubuntu\.com\|security\.ubuntu\.com' /etc/apt/sources.list; then
    $SUDO cp -a /etc/apt/sources.list /tmp/sources.list.orig
    $SUDO sed -i 's|http://archive.ubuntu.com/ubuntu|http://mirrors.cloud.tencent.com/ubuntu|g; s|http://security.ubuntu.com/ubuntu|http://mirrors.cloud.tencent.com/ubuntu|g' /etc/apt/sources.list
    changed=1
  fi
  return $((1 - changed))
}

restore_official_mirror() {
  if [ -f /tmp/ubuntu.sources.orig ]; then
    $SUDO mv /tmp/ubuntu.sources.orig /etc/apt/sources.list.d/ubuntu.sources
  fi
  if [ -f /tmp/sources.list.orig ]; then
    $SUDO mv /tmp/sources.list.orig /etc/apt/sources.list
  fi
}

apt_update_once() {
  if [ "$APT_UPDATED" -eq 1 ]; then
    return 0
  fi
  if switch_to_tencent_mirror; then
    if $SUDO apt-get update -qq; then
      rm -f /tmp/ubuntu.sources.orig /tmp/sources.list.orig 2>/dev/null || true
      APT_UPDATED=1
      return 0
    fi
    echo "WARN: Tencent mirror apt-get update failed; falling back to official Ubuntu mirror" >&2
    restore_official_mirror
  fi
  $SUDO apt-get update -qq
  APT_UPDATED=1
}

ensure_container_tzdata() {
  # Some container hosts bind-mount /etc/localtime read-only or busy, which
  # makes tzdata.postinst fail on `mv /etc/localtime.dpkg-new /etc/localtime`.
  if dpkg -s tzdata >/dev/null 2>&1 && ! dpkg -s tzdata 2>/dev/null | grep -q 'half-configured\|unpacked'; then
    return 0
  fi
  if awk '$2 == "/etc/localtime" { found=1 } END { exit !found }' /proc/mounts; then
    apt_update_once
    $SUDO env DEBIAN_FRONTEND=noninteractive TZ=UTC apt-get install -y -qq --no-install-recommends tzdata >/dev/null 2>&1 || true
    if [ -f /var/lib/dpkg/info/tzdata.postinst ]; then
      printf '#!/bin/sh\nrm -f /etc/localtime.dpkg-new 2>/dev/null || true\nexit 0\n' | $SUDO tee /var/lib/dpkg/info/tzdata.postinst >/dev/null
      $SUDO chmod 0755 /var/lib/dpkg/info/tzdata.postinst
      $SUDO dpkg --configure tzdata
    fi
  fi
}

install_apt_packages() {
  local -a pkgs=("$@") missing=() pkg
  for pkg in "${pkgs[@]}"; do
    if ! dpkg -s "$pkg" >/dev/null 2>&1; then
      missing+=("$pkg")
    fi
  done
  if [ "${#missing[@]}" -eq 0 ]; then
    return 0
  fi
  apt_update_once
  ensure_container_tzdata
  $SUDO env DEBIAN_FRONTEND=noninteractive TZ=UTC apt-get install -y -qq --no-install-recommends "${missing[@]}"
}

install_gh_cli() {
  if command -v gh >/dev/null 2>&1; then
    gh --version | head -n 1
    return 0
  fi
  apt_update_once
  if $SUDO apt-get install -y -qq --no-install-recommends gh >/dev/null 2>&1 && command -v gh >/dev/null 2>&1; then
    gh --version | head -n 1
    return 0
  fi
  local arch gh_ver tmp_dir url
  arch="$(uname -m)"
  case "$arch" in
    x86_64) arch=amd64 ;;
    aarch64|arm64) arch=arm64 ;;
    *)
      echo "ERROR: unsupported architecture for gh CLI: $arch" >&2
      exit 1
      ;;
  esac
  gh_ver="${GH_CLI_VERSION:-2.65.0}"
  tmp_dir="$(mktemp -d)"
  trap 'rm -rf "$tmp_dir"' RETURN
  url="https://github.com/cli/cli/releases/download/v${gh_ver}/gh_${gh_ver}_linux_${arch}.tar.gz"
  curl -fsSL --retry 3 --connect-timeout 20 --max-time 180 "$url" -o "$tmp_dir/gh.tar.gz"
  tar -xzf "$tmp_dir/gh.tar.gz" -C "$tmp_dir"
  $SUDO install -m 0755 "$tmp_dir/gh_${gh_ver}_linux_${arch}/bin/gh" /usr/local/bin/gh
  gh --version | head -n 1
}

install_yq_v4() {
  if command -v yq >/dev/null 2>&1 && yq --version 2>/dev/null | grep -Eq 'version v4\.'; then
    yq --version | head -n 1
    return 0
  fi
  local arch yq_ver tmp_dir url
  arch="$(uname -m)"
  case "$arch" in
    x86_64) arch=amd64 ;;
    aarch64|arm64) arch=arm64 ;;
    *)
      echo "ERROR: unsupported architecture for yq v4: $arch" >&2
      exit 1
      ;;
  esac
  yq_ver="${YQ_VERSION:-4.44.3}"
  tmp_dir="$(mktemp -d)"
  trap 'rm -rf "$tmp_dir"' RETURN
  url="https://github.com/mikefarah/yq/releases/download/v${yq_ver}/yq_linux_${arch}"
  curl -fsSL --retry 3 --connect-timeout 20 --max-time 180 "$url" -o "$tmp_dir/yq"
  $SUDO install -m 0755 "$tmp_dir/yq" /usr/local/bin/yq
  yq --version | head -n 1
}

case "$MODE" in
  smoke)
    install_apt_packages \
      bash binutils bzip2 ca-certificates coreutils curl diffutils dos2unix file \
      findutils gawk gcc git gzip iproute2 jq libc6-dev nodejs openssh-client openssl patch \
      procps python3 python3-yaml rsync shellcheck tar unzip util-linux wget \
      xxd xz-utils zip zstd
    install_node24
    install_yq_v4
    ;;
  sync)
    install_apt_packages ca-certificates coreutils curl gawk git jq tar
    install_gh_cli
    ;;
  cd)
    cd_missing=0
    for cmd in curl jq aria2c unzip rsync ssh nc tailscale tailscaled iptables; do
      if ! command -v "$cmd" >/dev/null 2>&1; then
        cd_missing=1
        break
      fi
    done
    if [ "$cd_missing" -eq 0 ]; then
      echo "CD dependencies already pre-installed (fast path)."
    else
      install_apt_packages \
        aria2 bash ca-certificates coreutils curl gawk git gzip iproute2 jq \
        netcat-openbsd openssh-client python3 rsync tar unzip
    fi
    install_gh_cli
    ;;
esac

echo "CNB environment prepared: mode=$MODE"
