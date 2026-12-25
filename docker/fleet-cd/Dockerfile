FROM ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive
ENV TZ=UTC

ARG TAILSCALE_VERSION=1.94.2
ARG AGE_VERSION=v1.3.2
ARG AGE_RELEASE_SHA256=cbe24006683f8eb669266162894b9a522a1af52f2665fbc63a4bb032ed26ac10

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
      aria2 \
      bash \
      ca-certificates \
      coreutils \
      curl \
      gawk \
      gh \
      git \
      gnupg \
      gzip \
      iproute2 \
      iptables \
      jq \
      netcat-openbsd \
      openssh-client \
      python3 \
      rsync \
      tar \
      unzip \
    && rm -rf /var/lib/apt/lists/*

RUN curl -fsSL --retry 3 --proto '=https' --proto-redir '=https' --tlsv1.2 \
      "https://pkgs.tailscale.com/stable/tailscale_${TAILSCALE_VERSION}_amd64.deb" \
      -o /tmp/tailscale.deb \
    && (dpkg -i /tmp/tailscale.deb || (apt-get update && apt-get install -y --no-install-recommends -f && rm -rf /var/lib/apt/lists/*)) \
    && rm -f /tmp/tailscale.deb

RUN set -eu; \
    curl -fsSL --retry 3 --proto '=https' --proto-redir '=https' --tlsv1.2 \
      --connect-timeout 20 --max-time 240 \
      "https://github.com/FiloSottile/age/releases/download/${AGE_VERSION}/age-${AGE_VERSION}-linux-amd64.tar.gz" \
      -o /tmp/age.tar.gz; \
    echo "${AGE_RELEASE_SHA256}  /tmp/age.tar.gz" | sha256sum -c -; \
    tar -xzf /tmp/age.tar.gz -C /tmp age/age; \
    install -m 0755 /tmp/age/age /usr/local/bin/age; \
    rm -rf /tmp/age /tmp/age.tar.gz

RUN set -eu; \
    for cmd in bash curl jq aria2c unzip rsync ssh nc iptables ip git python3 gpg gawk gh tailscale tailscaled age; do \
      command -v "$cmd" >/dev/null || { echo "ERROR: missing required binary: $cmd" >&2; exit 1; }; \
    done; \
    tailscale version | head -n 1; \
    age --version | grep -qx "${AGE_VERSION}"
