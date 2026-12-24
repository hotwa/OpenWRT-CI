#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORKFLOW="$ROOT_DIR/.github/workflows/WRT-CORE.yml"
PATCHER="$ROOT_DIR/Scripts/patch_nikki_startup_and_nft.py"
HOTPLUG="$ROOT_DIR/files/etc/hotplug.d/iface/98-nikki-controller-lan"
OFFICE_SEED="$ROOT_DIR/Scripts/office-re-cs-02/98-office-eo-dns"

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

# 1. Basic executable bits & shell syntax checks
[ -x "$HOTPLUG" ] || fail "98-nikki-controller-lan must be executable"
[ -x "$OFFICE_SEED" ] || fail "98-office-eo-dns template must be executable"
[ ! -e "$ROOT_DIR/files/etc/uci-defaults/98-office-eo-dns" ] || fail "98-office-eo-dns must NEVER sit in global files/"

sh -n "$HOTPLUG"
sh -n "$OFFICE_SEED"
if command -v busybox >/dev/null 2>&1; then
  busybox sh -n "$HOTPLUG"
  busybox sh -n "$OFFICE_SEED"
fi

# 2. Workflow YAML validity & device isolation gate simulation
python3 - "$ROOT_DIR" <<'PY'
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import yaml

root = Path(sys.argv[1])
wf_text = (root / ".github/workflows/WRT-CORE.yml").read_text()
parsed = yaml.safe_load(wf_text)
assert "jobs" in parsed and "build" in parsed["jobs"]

assert "cs02/office-eo-dns" in wf_text
assert "Scripts/office-re-cs-02/98-office-eo-dns" in wf_text
assert "Scripts/patch_nikki_startup_and_nft.py" in wf_text

gate_snippet = """
set -eu
mkdir -p ./wrt/files/etc/uci-defaults ./wrt/files/etc/hotplug.d/iface
cp -f "$SOURCE_REPO/files/etc/hotplug.d/iface/98-nikki-controller-lan" ./wrt/files/etc/hotplug.d/iface/98-nikki-controller-lan
chmod 0755 ./wrt/files/etc/hotplug.d/iface/98-nikki-controller-lan
if [ "${WRT_FEATURE_OVERLAY:-true}" = "true" ] &&
   [ "${WRT_CONFIG:-}" = "IPQ60XX-RE-CS-02" ] &&
   [ "${WRT_REQUIRED_DEVICE:-}" = "jdcloud_re-cs-02" ] &&
   [ "${WRT_HEADSCALE_HOSTNAME:-}" = "cs02-11" ]; then
  cp -f "$SOURCE_REPO/Scripts/office-re-cs-02/98-office-eo-dns" ./wrt/files/etc/uci-defaults/98-office-eo-dns
  chmod 0755 ./wrt/files/etc/uci-defaults/98-office-eo-dns
else
  rm -f ./wrt/files/etc/uci-defaults/98-office-eo-dns
fi
"""

cases = [
    ("true", "IPQ60XX-RE-CS-02", "jdcloud_re-cs-02", "cs02-11", True),
    ("false", "IPQ60XX-RE-CS-02", "jdcloud_re-cs-02", "cs02-11", False),
    ("true", "IPQ60XX-RE-CS-02", "jdcloud_re-cs-02", "home-cs02", False),
    ("true", "IPQ60XX-RE-CS-02", "jdcloud_re-cs-02", "", False),
    ("true", "IPQ60XX-RE-SS-01", "jdcloud_re-ss-01", "ss01-12", False),
    ("true", "IPQ60XX-RE-CS-07-NOWIFI", "jdcloud_re-cs-07", "", False),
    ("true", "IPQ60XX-706-WIFI", "jdcloud_re-ss-01", "cpe-5g-s13", False),
]

for overlay, cfg, dev, host, expect in cases:
    with tempfile.TemporaryDirectory() as td:
        stage = Path(td)
        stale = stage / "wrt/files/etc/uci-defaults/98-office-eo-dns"
        stale.parent.mkdir(parents=True)
        stale.write_text("stale")
        env = dict(
            os.environ,
            SOURCE_REPO=str(root),
            WRT_FEATURE_OVERLAY=overlay,
            WRT_CONFIG=cfg,
            WRT_REQUIRED_DEVICE=dev,
            WRT_HEADSCALE_HOSTNAME=host,
        )
        subprocess.run(["sh", "-c", gate_snippet], cwd=stage, env=env, check=True)
        assert stale.exists() == expect, f"unexpected office seed state for {(overlay, cfg, dev, host)}"
        assert (stage / "wrt/files/etc/hotplug.d/iface/98-nikki-controller-lan").exists()
PY
echo "PASS: workflow YAML and strict office RE-CS-02 (cs02-11) staging isolation"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# 3. Test 98-office-eo-dns UCI seeding idempotency, user customization preservation, and Makers domain exclusion
mkdir -p "$TMP/uci-root/etc/config" "$TMP/mockbin"
cat > "$TMP/uci-root/etc/config/nikki" <<'UCIEOF'
config mixin 'mixin'
	option dns_nameserver_policy '0'

config nameserver_policy 'pi_service_dns'
	option enabled '1'
	option matcher '+.pi.jmsu.top'
	list nameserver 'udp://100.64.0.6:53#tailscale0'
UCIEOF

cat > "$TMP/mockbin/uci" <<'PY'
#!/usr/bin/env python3
import os
from pathlib import Path
import re
import sys

args = sys.argv[1:]
while args and args[0] == "-q":
    args = args[1:]
if not args:
    raise SystemExit(0)

cmd = args[0]
cfg_path = Path(os.environ["UCI_MOCK_FILE"])

def load_state(p: Path):
    state = {}
    order = []
    cur_sec = None
    if p.exists():
        for raw in p.read_text().splitlines():
            line = raw.strip()
            m = re.match(r"^config\s+(\S+)\s+'([^']+)'$", line)
            if m:
                cur_sec = m.group(2)
                state[cur_sec] = {"__type__": m.group(1), "opts": {}, "lists": {}}
                order.append(cur_sec)
            elif cur_sec:
                mo = re.match(r"^option\s+(\S+)\s+'([^']*)'$", line)
                ml = re.match(r"^list\s+(\S+)\s+'([^']*)'$", line)
                if mo:
                    state[cur_sec]["opts"][mo.group(1)] = mo.group(2)
                elif ml:
                    state[cur_sec]["lists"].setdefault(ml.group(1), []).append(ml.group(2))
    return state, order

def save_state(p: Path, state, order):
    out = []
    for sec in order:
        info = state[sec]
        out.append(f"config {info['__type__']} '{sec}'")
        for k, v in info["opts"].items():
            out.append(f"\toption {k} '{v}'")
        for k, vals in info["lists"].items():
            for v in vals:
                out.append(f"\tlist {k} '{v}'")
        out.append("")
    p.write_text("\n".join(out))

state, order = load_state(cfg_path)

if cmd == "show":
    for sec in order:
        info = state[sec]
        print(f"nikki.{sec}={info['__type__']}")
        for k, v in info["opts"].items():
            print(f"nikki.{sec}.{k}='{v}'")
        for k, vals in info["lists"].items():
            for v in vals:
                print(f"nikki.{sec}.{k}='{v}'")
    raise SystemExit(0)
elif cmd == "get":
    parts = args[1].split(".")
    if len(parts) == 2 and parts[1] in state:
        print(state[parts[1]]["__type__"])
        raise SystemExit(0)
    if len(parts) == 3 and parts[1] in state:
        sec, opt = parts[1], parts[2]
        if opt in state[sec]["opts"]:
            print(state[sec]["opts"][opt])
            raise SystemExit(0)
        if opt in state[sec]["lists"]:
            print(" ".join(state[sec]["lists"][opt]))
            raise SystemExit(0)
    raise SystemExit(1)
elif cmd == "set":
    lhs, rhs = args[1].split("=", 1)
    rhs = rhs.strip("'\"")
    parts = lhs.split(".")
    if len(parts) == 2:
        sec = parts[1]
        if sec not in state:
            state[sec] = {"__type__": rhs, "opts": {}, "lists": {}}
            order.append(sec)
        else:
            state[sec]["__type__"] = rhs
    elif len(parts) == 3:
        state[parts[1]]["opts"][parts[2]] = rhs
    save_state(cfg_path, state, order)
    raise SystemExit(0)
elif cmd == "add_list":
    lhs, rhs = args[1].split("=", 1)
    rhs = rhs.strip("'\"")
    _, sec, opt = lhs.split(".")
    state[sec]["lists"].setdefault(opt, []).append(rhs)
    save_state(cfg_path, state, order)
    raise SystemExit(0)
elif cmd == "commit":
    raise SystemExit(0)
raise SystemExit(1)
PY
chmod +x "$TMP/mockbin/uci"

sed "s|/etc/config/nikki|$TMP/uci-root/etc/config/nikki|g" "$OFFICE_SEED" > "$TMP/run-office-seed.sh"
chmod +x "$TMP/run-office-seed.sh"

PATH="$TMP/mockbin:$PATH" UCI_MOCK_FILE="$TMP/uci-root/etc/config/nikki" sh "$TMP/run-office-seed.sh"

for domain in \
  obsidian.lucky.jmsu.top \
  gitea.jmsu.top \
  multica.lucky.jmsu.top \
  hindsight.lucky.jmsu.top \
  hindsight-ui.lucky.jmsu.top \
  gitea.lucky.jmsu.top \
  openlist.lucky.jmsu.top \
  opencode.lucky.jmsu.top \
  pdf2zh.lucky.jmsu.top \
  8bdebian.lucky.jmsu.top \
  vm101.lucky.jmsu.top; do
  grep -Fq "option matcher '$domain'" "$TMP/uci-root/etc/config/nikki" || fail "missing seeded EO domain $domain"
done
! grep -Fq "sub.lucky.jmsu.top" "$TMP/uci-root/etc/config/nikki" || fail "sub.lucky.jmsu.top must not be seeded"
! grep -Fq "sub-esa.lucky.jmsu.top" "$TMP/uci-root/etc/config/nikki" || fail "sub-esa.lucky.jmsu.top must not be seeded"
grep -Fq "list nameserver 'https://223.5.5.5/dns-query#ecs=202.103.24.0/24&ecs-override=true'" "$TMP/uci-root/etc/config/nikki" || fail "EO seed must use UCI list nameserver"
grep -Fq "option dns_nameserver_policy '1'" "$TMP/uci-root/etc/config/nikki" || fail "EO seed must enable dns_nameserver_policy on fresh flash"

sed -i "s|ecs=202.103.24.0/24|ecs=1.2.3.0/24|" "$TMP/uci-root/etc/config/nikki"
BEFORE_RESEED="$(cat "$TMP/uci-root/etc/config/nikki")"
PATH="$TMP/mockbin:$PATH" UCI_MOCK_FILE="$TMP/uci-root/etc/config/nikki" sh "$TMP/run-office-seed.sh"
[ "$BEFORE_RESEED" = "$(cat "$TMP/uci-root/etc/config/nikki")" ] || fail "98-office-eo-dns overwrote existing user customization"
echo "PASS: 98-office-eo-dns fresh-flash seeding, idempotency, user customization preservation, and Makers exclusion"

# 4. Real yq DNS priority ordering verification
if command -v yq >/dev/null 2>&1; then
  cat > "$TMP/office-merged.yaml" <<'YAMLEOF'
dns:
  enable: true
  listen: 0.0.0.0:1053
  nameserver-policy:
    "+.hs.jmsu.top": "100.100.100.100"
    "+.ts.net": "100.100.100.100"
    "+.jmsu.top":
      - "https://223.5.5.5/dns-query"
    "geosite:cn":
      - "https://223.5.5.5/dns-query"
    "+.pi.jmsu.top":
      - "udp://100.64.0.6:53#tailscale0"
    "gitea.jmsu.top":
      - "https://223.5.5.5/dns-query#ecs=202.103.24.0/24&ecs-override=true"
    "multica.lucky.jmsu.top":
      - "https://223.5.5.5/dns-query#ecs=202.103.24.0/24&ecs-override=true"
    "hindsight.lucky.jmsu.top":
      - "https://223.5.5.5/dns-query#ecs=202.103.24.0/24&ecs-override=true"
    "hindsight-ui.lucky.jmsu.top":
      - "https://223.5.5.5/dns-query#ecs=202.103.24.0/24&ecs-override=true"
    "gitea.lucky.jmsu.top":
      - "https://223.5.5.5/dns-query#ecs=202.103.24.0/24&ecs-override=true"
    "openlist.lucky.jmsu.top":
      - "https://223.5.5.5/dns-query#ecs=202.103.24.0/24&ecs-override=true"
    "obsidian.lucky.jmsu.top":
      - "https://223.5.5.5/dns-query#ecs=202.103.24.0/24&ecs-override=true"
    "opencode.lucky.jmsu.top":
      - "https://223.5.5.5/dns-query#ecs=202.103.24.0/24&ecs-override=true"
    "pdf2zh.lucky.jmsu.top":
      - "https://223.5.5.5/dns-query#ecs=202.103.24.0/24&ecs-override=true"
    "8bdebian.lucky.jmsu.top":
      - "https://223.5.5.5/dns-query#ecs=202.103.24.0/24&ecs-override=true"
    "vm101.lucky.jmsu.top":
      - "https://223.5.5.5/dns-query#ecs=202.103.24.0/24&ecs-override=true"
rules:
  - DOMAIN,sub.lucky.jmsu.top,DIRECT
  - DOMAIN,sub-esa.lucky.jmsu.top,DIRECT
YAMLEOF

  SORT_EXPR='.dns.nameserver-policy |= (to_entries | sort_by((.key == "obsidian.lucky.jmsu.top" or .key == "gitea.jmsu.top" or .key == "multica.lucky.jmsu.top" or .key == "hindsight.lucky.jmsu.top" or .key == "hindsight-ui.lucky.jmsu.top" or .key == "gitea.lucky.jmsu.top" or .key == "openlist.lucky.jmsu.top" or .key == "opencode.lucky.jmsu.top" or .key == "pdf2zh.lucky.jmsu.top" or .key == "8bdebian.lucky.jmsu.top" or .key == "vm101.lucky.jmsu.top") | not) | sort_by(.key != "obsidian.lucky.jmsu.top") | from_entries)'

  yq -M -i "$SORT_EXPR" "$TMP/office-merged.yaml"

  python3 - "$TMP/office-merged.yaml" <<'PY'
from pathlib import Path
import sys
import yaml

doc = yaml.safe_load(Path(sys.argv[1]).read_text())
keys = list(doc["dns"]["nameserver-policy"].keys())
eo_11 = [
    "obsidian.lucky.jmsu.top",
    "gitea.jmsu.top",
    "multica.lucky.jmsu.top",
    "hindsight.lucky.jmsu.top",
    "hindsight-ui.lucky.jmsu.top",
    "gitea.lucky.jmsu.top",
    "openlist.lucky.jmsu.top",
    "opencode.lucky.jmsu.top",
    "pdf2zh.lucky.jmsu.top",
    "8bdebian.lucky.jmsu.top",
    "vm101.lucky.jmsu.top",
]
assert keys[0] == "obsidian.lucky.jmsu.top", keys
assert keys[:11] == eo_11, f"expected 11 EO keys ahead of wildcards, got {keys[:11]}"
assert keys[11:] == ["+.hs.jmsu.top", "+.ts.net", "+.jmsu.top", "geosite:cn", "+.pi.jmsu.top"], keys[11:]
assert "sub.lucky.jmsu.top" not in keys
assert "sub-esa.lucky.jmsu.top" not in keys
assert doc["rules"] == ["DOMAIN,sub.lucky.jmsu.top,DIRECT", "DOMAIN,sub-esa.lucky.jmsu.top,DIRECT"]

def match_policy(hostname):
    for pattern, ns in doc["dns"]["nameserver-policy"].items():
        if pattern == hostname:
            return pattern, ns
        if pattern.startswith("+.") and (hostname == pattern[2:] or hostname.endswith("." + pattern[2:])):
            return pattern, ns
    return None, None

for d in eo_11:
    pat, ns = match_policy(d)
    assert pat == d and "ecs=202.103.24.0/24" in ns[0], (d, pat, ns)

for makers in ("sub.lucky.jmsu.top", "sub-esa.lucky.jmsu.top"):
    pat, ns = match_policy(makers)
    assert pat == "+.jmsu.top" and "ecs=202.103.24.0/24" not in ns[0], (makers, pat, ns)
PY

  cat > "$TMP/non-office.yaml" <<'YAMLEOF'
dns:
  nameserver-policy:
    "+.hs.jmsu.top": "100.100.100.100"
    "+.jmsu.top":
      - "https://223.5.5.5/dns-query"
    "geosite:cn":
      - "https://223.5.5.5/dns-query"
    "+.pi.jmsu.top":
      - "udp://100.64.0.6:53#tailscale0"
YAMLEOF
  BEFORE_KEYS="$(yq -r '.dns.nameserver-policy | keys | .[]' "$TMP/non-office.yaml")"
  yq -M -i "$SORT_EXPR" "$TMP/non-office.yaml"
  AFTER_KEYS="$(yq -r '.dns.nameserver-policy | keys | .[]' "$TMP/non-office.yaml")"
  [ "$BEFORE_KEYS" = "$AFTER_KEYS" ] || fail "non-office DNS policy order was altered"
  echo "PASS: real yq 11-domain DNS priority sort, Makers wildcard preservation, and non-office identity"
fi

# 5. Controller LAN wait, timeout pending marker, and 98-nikki-controller-lan one-shot HUP recovery
mkdir -p "$TMP/lan-sim/bin" "$TMP/lan-sim/run"
cat > "$TMP/lan-sim/bin/ip" <<'SH'
#!/bin/sh
[ -f "$MOCK_IP_READY_FILE" ] && cat "$MOCK_IP_READY_FILE"
exit 0
SH
cat > "$TMP/lan-sim/bin/logger" <<'SH'
#!/bin/sh
printf '%s\n' "$*" >> "$MOCK_LOGGER_FILE"
SH
chmod +x "$TMP/lan-sim/bin/ip" "$TMP/lan-sim/bin/logger"

python3 - "$PATCHER" "$TMP/lan-sim/funcs.sh" <<'PY'
import importlib.util
from pathlib import Path
import sys

spec = importlib.util.spec_from_file_location("p", sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
block = mod.STARTUP_GUARD_BLOCK.split("esac\n\n", 1)[1]
Path(sys.argv[2]).write_text(block + "\n")
PY

(
  export PATH="$TMP/lan-sim/bin:$PATH"
  export TEMP_DIR="$TMP/lan-sim/run"
  export MOCK_IP_READY_FILE="$TMP/lan-sim/ip-addrs"
  export MOCK_LOGGER_FILE="$TMP/lan-sim/log"
  export NIKKI_CONTROLLER_WAIT_SECONDS=1
  . "$TMP/lan-sim/funcs.sh"
  nikki_wait_controller_lan "0.0.0.0:9090"
  nikki_wait_controller_lan "127.0.0.1:9090"
  nikki_wait_controller_lan "[::]:9090"
  nikki_wait_controller_lan ""
)

if (
  export PATH="$TMP/lan-sim/bin:$PATH"
  export TEMP_DIR="$TMP/lan-sim/run"
  export MOCK_IP_READY_FILE="$TMP/lan-sim/ip-addrs"
  export MOCK_LOGGER_FILE="$TMP/lan-sim/log"
  export NIKKI_CONTROLLER_WAIT_SECONDS=1
  rm -f "$MOCK_IP_READY_FILE"
  . "$TMP/lan-sim/funcs.sh"
  nikki_wait_controller_lan "192.168.11.1:9090"
); then
  fail "nikki_wait_controller_lan should return 1 when LAN IP is absent past timeout"
fi
grep -Fq "LAN controller address 192.168.11.1 not ready after 1s; continuing proxy startup" "$TMP/lan-sim/log" || fail "missing timeout log"

printf '2: br-lan    inet 192.168.11.1/24 brd 192.168.11.255 scope global br-lan\n' > "$TMP/lan-sim/ip-addrs"
printf '192.168.11.1:9090\n' > "$TMP/lan-sim/run/controller-lan-pending"
printf 'external-controller: 192.168.11.1:9090\n' > "$TMP/lan-sim/run/config.yaml"

cp "$(command -v sleep)" "$TMP/lan-sim/bin/mihomo"
"$TMP/lan-sim/bin/mihomo" 30 &
DUMMY_PID=$!
printf '%s\n' "$DUMMY_PID" > "$TMP/lan-sim/run/nikki.pid"

cat > "$TMP/lan-sim/bin/netstat" <<'SH'
#!/bin/sh
printf '%s\n' "${MOCK_NETSTAT_OUT:-Active Internet connections (only servers)}"
SH
cat > "$TMP/lan-sim/bin/yq" <<'SH'
#!/bin/sh
printf '192.168.11.1:9090\n'
SH
chmod +x "$TMP/lan-sim/bin/netstat" "$TMP/lan-sim/bin/yq"

PATH="$TMP/lan-sim/bin:$PATH" \
MOCK_IP_READY_FILE="$TMP/lan-sim/ip-addrs" \
MOCK_LOGGER_FILE="$TMP/lan-sim/log" \
NIKKI_CONTROLLER_PENDING_FILE="$TMP/lan-sim/run/controller-lan-pending" \
NIKKI_RUN_PROFILE_PATH="$TMP/lan-sim/run/config.yaml" \
NIKKI_PID_FILE_PATH="$TMP/lan-sim/run/nikki.pid" \
NIKKI_MIHOMO_BIN="$TMP/lan-sim/bin/mihomo" \
NIKKI_CONTROLLER_REBIND_DELAY=0 \
ACTION=ifup INTERFACE=lan sh "$HOTPLUG"

wait "$DUMMY_PID" 2>/dev/null || true
[ ! -f "$TMP/lan-sim/run/controller-lan-pending" ] || fail "pending file was not consumed by hotplug recovery"
grep -Fq "retrying local controller binding (192.168.11.1:9090)" "$TMP/lan-sim/log" || fail "missing hotplug rebind log"

"$TMP/lan-sim/bin/mihomo" 30 &
DUMMY_PID2=$!
printf '%s\n' "$DUMMY_PID2" > "$TMP/lan-sim/run/nikki.pid"
printf '192.168.11.1:9090\n' > "$TMP/lan-sim/run/controller-lan-pending"
PATH="$TMP/lan-sim/bin:$PATH" \
MOCK_IP_READY_FILE="$TMP/lan-sim/ip-addrs" \
MOCK_LOGGER_FILE="$TMP/lan-sim/log" \
MOCK_NETSTAT_OUT="tcp 0 0 192.168.11.1:9090 0.0.0.0:* LISTEN" \
NIKKI_CONTROLLER_PENDING_FILE="$TMP/lan-sim/run/controller-lan-pending" \
NIKKI_RUN_PROFILE_PATH="$TMP/lan-sim/run/config.yaml" \
NIKKI_PID_FILE_PATH="$TMP/lan-sim/run/nikki.pid" \
NIKKI_MIHOMO_BIN="$TMP/lan-sim/bin/mihomo" \
NIKKI_CONTROLLER_REBIND_DELAY=0 \
ACTION=ifup INTERFACE=lan sh "$HOTPLUG"
sleep 1
kill -0 "$DUMMY_PID2" 2>/dev/null || fail "hotplug sent HUP despite :9090 already listening"
kill "$DUMMY_PID2" 2>/dev/null || true
[ ! -f "$TMP/lan-sim/run/controller-lan-pending" ] || fail "pending file remained when :9090 already listening"
echo "PASS: controller LAN wait, timeout pending marker, and one-shot hotplug HUP recovery"

# 6. Test NFT atomic replacement, failure rollback, and firewall_include.sh fw4 deduplication
mkdir -p "$TMP/nft-sim/bin" "$TMP/nft-sim/state"
printf 'OLD_VALID_TABLE\n' > "$TMP/nft-sim/state/nikki_table"
printf 'OTHER_SERVICE_RULE\n' > "$TMP/nft-sim/state/fw4_input"
: > "$TMP/nft-sim/state/fw4_forward"

cat > "$TMP/nft-sim/bin/nft" <<'SH'
#!/bin/sh
if [ "$1" = "-f" ] && [ "$2" = "-" ]; then
  payload="$(cat)"
  printf '%s\n' "$payload" | grep -Fq "SYNTAX_ERROR" && exit 1
  printf '%s\n' "$payload" > "$NFT_STATE_DIR/nikki_table"
  exit 0
fi
if [ "$1" = "-s" ] && [ "$2" = "list" ] && [ "$3" = "chain" ] && [ "$4" = "inet" ] && [ "$5" = "fw4" ]; then
  cat "$NFT_STATE_DIR/fw4_$6"
  exit 0
fi
if [ "$1" = "insert" ] && [ "$2" = "rule" ] && [ "$3" = "inet" ] && [ "$4" = "fw4" ]; then
  chain="$5"; dir="$6"; dev="$7"
  printf '\t\t%s "%s" counter accept comment "nikki"\n' "$dir" "$dev" >> "$NFT_STATE_DIR/fw4_$chain"
  exit 0
fi
exit 1
SH
chmod +x "$TMP/nft-sim/bin/nft"

cat > "$TMP/nft-sim/bin/utpl" <<'SH'
#!/bin/sh
exit 1
SH
chmod +x "$TMP/nft-sim/bin/utpl"

run_hijack_tx() (
  export PATH="$TMP/nft-sim/bin:$PATH"
  export NFT_STATE_DIR="$TMP/nft-sim/state"
  HIJACK_UT="dummy"
  log() { :; }
  hijack_rules=""
  if hijack_rules="$(utpl -S "$HIJACK_UT")" &&
     printf '%s\n' "$hijack_rules" | grep -q '^table inet nikki {' &&
     printf 'destroy table inet nikki\n%s\n' "$hijack_rules" | nft -f -; then
    return 0
  else
    return 1
  fi
)

if run_hijack_tx; then fail "failed utpl render must return non-zero"; fi
[ "$(cat "$TMP/nft-sim/state/nikki_table")" = "OLD_VALID_TABLE" ] || fail "failed utpl wiped existing nikki table"

cat > "$TMP/nft-sim/bin/utpl" <<'SH'
#!/bin/sh
printf 'table inet nikki {\n  SYNTAX_ERROR\n}\n'
SH
if run_hijack_tx; then fail "failed nft transaction must return non-zero"; fi
[ "$(cat "$TMP/nft-sim/state/nikki_table")" = "OLD_VALID_TABLE" ] || fail "failed nft transaction wiped existing nikki table"

cat > "$TMP/nft-sim/bin/utpl" <<'SH'
#!/bin/sh
printf 'table inet nikki {\n\tchain prerouting { type filter hook prerouting priority mangle; }\n}\n'
SH
run_hijack_tx || fail "valid hijack transaction failed"
grep -Fq "destroy table inet nikki" "$TMP/nft-sim/state/nikki_table" || fail "missing atomic destroy table inet nikki"
grep -Fq "OTHER_SERVICE_RULE" "$TMP/nft-sim/state/fw4_input" || fail "hijack touched unrelated fw4 rules"

run_fw_include_sim() (
  export PATH="$TMP/nft-sim/bin:$PATH"
  export NFT_STATE_DIR="$TMP/nft-sim/state"
  tun_device="nikki"
  ensure_tun_accept() {
    local chain="$1" direction="$2" rules
    rules="$(nft -s list chain inet fw4 "$chain")" || return 1
    printf '%s\n' "$rules" | sed 's/^[[:space:]]*//' |
      grep -Fxq "$direction \"$tun_device\" counter accept comment \"nikki\"" && return 0
    nft insert rule inet fw4 "$chain" "$direction" "$tun_device" counter accept comment "nikki"
  }
  ensure_tun_accept input iifname
  ensure_tun_accept forward oifname
  ensure_tun_accept forward iifname
)
run_fw_include_sim
run_fw_include_sim
run_fw_include_sim

[ "$(grep -c 'comment "nikki"' "$TMP/nft-sim/state/fw4_input")" -eq 1 ] || fail "fw4 input nikki rule duplicated"
[ "$(grep -c 'comment "nikki"' "$TMP/nft-sim/state/fw4_forward")" -eq 2 ] || fail "fw4 forward nikki rules duplicated"
grep -Fq "OTHER_SERVICE_RULE" "$TMP/nft-sim/state/fw4_input" || fail "unrelated fw4 rule removed"
echo "PASS: atomic inet nikki replacement, failed-render rollback, and fw4 TUN rule deduplication"

echo "ALL Nikki office/controller/NFT runtime tests passed"
