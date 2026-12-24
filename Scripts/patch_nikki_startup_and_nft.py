#!/usr/bin/env python3
"""Patch Nikki init and firewall_include.sh for boot serialization, LAN controller
readiness, protected exact-domain DNS ordering, and atomic/idempotent nft + policy
routing reloads.

Fail closed if upstream Nikki script layout drifts; stay idempotent when re-run.
"""

from pathlib import Path
import sys


INIT_MARKER = "# OpenWRT-CI: serialize concurrent boot/start and wait for local controller IP"
FW_MARKER = "# OpenWRT-CI: serialize and deduplicate fw4 nikki tun rules"

EXTRA_CLEAR_LOGS = "extra_command 'clear_logs' 'Clear logs if size exceeds the limit'"

STARTUP_GUARD_BLOCK = """extra_command 'clear_logs' 'Clear logs if size exceeds the limit'

# OpenWRT-CI: serialize concurrent boot/start and wait for local controller IP
case "${action:-}" in
\tboot|start)
\t\tmkdir -p /var/lock
\t\texec 7>/var/lock/nikki-start.lock || exit 1
\t\tflock -w 100 7 || { logger -t nikki "Timed out waiting for Nikki startup"; exit 1; }
\t\tif [ -f "$STARTED_FLAG_PATH" ] && [ -s "$PID_FILE_PATH" ] &&
\t\t   [ "$(cat "/proc/$(cat "$PID_FILE_PATH" 2>/dev/null)/comm" 2>/dev/null)" = mihomo ]; then
\t\t\texit 0
\t\tfi
\t\t;;
esac

nikki_controller_needs_local_ipv4() {
\tlocal ctrl_addr="$1" ctrl_host
\tcase "$ctrl_addr" in
\t\t''|:*|'['*|0.0.0.0:*|127.*|localhost:*) return 1 ;;
\t\t*.*.*.*:*)
\t\t\tctrl_host="${ctrl_addr%:*}"
\t\t\tcase "$ctrl_host" in
\t\t\t\t*[!0-9.]*|.*|*.|*..* ) return 1 ;;
\t\t\tesac
\t\t\tprintf '%s' "$ctrl_host"
\t\t\treturn 0
\t\t\t;;
\t\t*) return 1 ;;
\tesac
}

nikki_wait_controller_lan() {
\tlocal ctrl_addr="$1" ctrl_host remaining
\tctrl_host="$(nikki_controller_needs_local_ipv4 "$ctrl_addr")" || {
\t\trm -f "$TEMP_DIR/controller-lan-pending" 2>/dev/null || true
\t\treturn 0
\t}
\tremaining="${NIKKI_CONTROLLER_WAIT_SECONDS:-45}"
\twhile ! ip -4 -o addr show 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | grep -Fxq "$ctrl_host"; do
\t\tif [ "$remaining" -le 0 ]; then
\t\t\tlogger -t nikki "LAN controller address $ctrl_host not ready after ${NIKKI_CONTROLLER_WAIT_SECONDS:-45}s; continuing proxy startup"
\t\t\treturn 1
\t\tfi
\t\tsleep 1
\t\tremaining=$((remaining - 1))
\tdone
\trm -f "$TEMP_DIR/controller-lan-pending" 2>/dev/null || true
\treturn 0
}"""

CHECK_PROFILE_OLD = """\t# check profile
\tif [ "$core_only" = 0 ] && [ "$proxy_enabled" = 1 ]; then"""

CHECK_PROFILE_NEW = """\t# Keep protected exact EdgeOne hostnames ahead of wildcard subscription suffixes
\t# without altering the relative order of any remaining DNS policies.
\tif [ "$core_only" = 0 ] && [ "$proxy_enabled" = 1 ] &&
\t   yq -M -e '.dns.nameserver-policy | tag == "!!map"' "$RUN_PROFILE_PATH" > /dev/null 2>&1; then
\t\tyq -M -i '.dns.nameserver-policy |= (to_entries | sort_by((.key == "obsidian.lucky.jmsu.top" or .key == "gitea.jmsu.top" or .key == "multica.lucky.jmsu.top" or .key == "hindsight.lucky.jmsu.top" or .key == "hindsight-ui.lucky.jmsu.top" or .key == "gitea.lucky.jmsu.top" or .key == "openlist.lucky.jmsu.top" or .key == "opencode.lucky.jmsu.top" or .key == "pdf2zh.lucky.jmsu.top" or .key == "8bdebian.lucky.jmsu.top" or .key == "vm101.lucky.jmsu.top") | not) | sort_by(.key != "obsidian.lucky.jmsu.top") | from_entries)' "$RUN_PROFILE_PATH" || {
\t\t\tlog "Profile" "Exact DNS priority ordering failed."
\t\t\treturn 1
\t\t}
\tfi
\t# check profile
\tif [ "$core_only" = 0 ] && [ "$proxy_enabled" = 1 ]; then"""

START_CORE_OLD = """\t# start core
\tlog "Core" "Start."
\tprocd_open_instance nikki"""

START_CORE_NEW = """\t# Wait for local LAN controller IPv4 (if configured) before launching core.
\tlocal ctrl_addr
\tctrl_addr="$(yq -r '.external-controller // ""' "$RUN_PROFILE_PATH" 2>/dev/null || true)"
\tif ! nikki_wait_controller_lan "$ctrl_addr"; then
\t\tprintf '%s\\n' "$ctrl_addr" > "$TEMP_DIR/controller-lan-pending"
\tfi
\t# start core
\tlog "Core" "Start."
\tprocd_open_instance nikki"""

ROUTING_HIJACK_OLD = """\t\t# ip route and rule
\t\tif [ "$tproxy_enable" = 1 ]; then
\t\t\tif [ "$ipv4_proxy" = 1 ]; then
\t\t\t\tip -4 route add local default dev lo table "$tproxy_route_table"
\t\t\t\tip -4 rule add pref "$tproxy_rule_pref" fwmark "$tproxy_fw_mark/$tproxy_fw_mask" table "$tproxy_route_table"
\t\t\tfi
\t\t\tif [ "$ipv6_proxy" = 1 ]; then
\t\t\t\tip -6 route add local default dev lo table "$tproxy_route_table"
\t\t\t\tip -6 rule add pref "$tproxy_rule_pref" fwmark "$tproxy_fw_mark/$tproxy_fw_mask" table "$tproxy_route_table"
\t\t\tfi
\t\tfi
\t\tif [ "$tun_enable" = 1 ]; then
\t\t\tif [ "$ipv4_proxy" = 1 ]; then
\t\t\t\tip -4 route add unicast default dev "$tun_device" table "$tun_route_table"
\t\t\t\tip -4 rule add pref "$tun_rule_pref" fwmark "$tun_fw_mark/$tun_fw_mask" table "$tun_route_table"
\t\t\tfi
\t\t\tif [ "$ipv6_proxy" = 1 ]; then
\t\t\t\tip -6 route add unicast default dev "$tun_device" table "$tun_route_table"
\t\t\t\tip -6 rule add pref "$tun_rule_pref" fwmark "$tun_fw_mark/$tun_fw_mask" table "$tun_route_table"
\t\t\tfi
\t\t\t$FIREWALL_INCLUDE_SH
\t\tfi
\t\tif [ "$dns_mode" = "fake-ip" ] && [ -n "$fake_ip6_range" ]; then
\t\t\tip link add "$dummy_device" type dummy
\t\t\tip link set dev "$dummy_device" up
\t\t\tip -6 route add "$fake_ip6_range" dev "$dummy_device"
\t\tfi
\t\t# hijack
\t\tutpl -S "$HIJACK_UT" | nft -f -
\t\t# check hijack
\t\tif nft list tables | grep -q nikki; then
\t\t\tlog "Proxy" "Hijack successful."
\t\telse
\t\t\tlog "Proxy" "Hijack failed."
\t\t\tlog "App" "Exit."
\t\tfi"""

ROUTING_HIJACK_NEW = """\t\t# ip route and rule (idempotent across repeated service_started invocations)
\t\tensure_nikki_fwmark_rule() {
\t\t\tlocal family="$1" pref="$2" mark="$3" table_id="$4"
\t\t\twhile ip "$family" rule del pref "$pref" fwmark "$mark" table "$table_id" > /dev/null 2>&1; do :; done
\t\t\tip "$family" rule add pref "$pref" fwmark "$mark" table "$table_id"
\t\t}
\t\tif [ "$tproxy_enable" = 1 ]; then
\t\t\tif [ "$ipv4_proxy" = 1 ]; then
\t\t\t\tip -4 route replace local default dev lo table "$tproxy_route_table"
\t\t\t\tensure_nikki_fwmark_rule -4 "$tproxy_rule_pref" "$tproxy_fw_mark/$tproxy_fw_mask" "$tproxy_route_table"
\t\t\tfi
\t\t\tif [ "$ipv6_proxy" = 1 ]; then
\t\t\t\tip -6 route replace local default dev lo table "$tproxy_route_table"
\t\t\t\tensure_nikki_fwmark_rule -6 "$tproxy_rule_pref" "$tproxy_fw_mark/$tproxy_fw_mask" "$tproxy_route_table"
\t\t\tfi
\t\tfi
\t\tif [ "$tun_enable" = 1 ]; then
\t\t\tif [ "$ipv4_proxy" = 1 ]; then
\t\t\t\tip -4 route replace unicast default dev "$tun_device" table "$tun_route_table"
\t\t\t\tensure_nikki_fwmark_rule -4 "$tun_rule_pref" "$tun_fw_mark/$tun_fw_mask" "$tun_route_table"
\t\t\tfi
\t\t\tif [ "$ipv6_proxy" = 1 ]; then
\t\t\t\tip -6 route replace unicast default dev "$tun_device" table "$tun_route_table"
\t\t\t\tensure_nikki_fwmark_rule -6 "$tun_rule_pref" "$tun_fw_mark/$tun_fw_mask" "$tun_route_table"
\t\t\tfi
\t\t\t$FIREWALL_INCLUDE_SH
\t\tfi
\t\tif [ "$dns_mode" = "fake-ip" ] && [ -n "$fake_ip6_range" ]; then
\t\t\t[ -d "/sys/class/net/$dummy_device" ] || ip link add "$dummy_device" type dummy 2>/dev/null || true
\t\t\tip link set dev "$dummy_device" up
\t\t\tip -6 route replace "$fake_ip6_range" dev "$dummy_device"
\t\tfi
\t\t# Render fully before replacing only Nikki's table in one atomic nft transaction.
\t\tlocal hijack_rules
\t\tif hijack_rules="$(utpl -S "$HIJACK_UT")" &&
\t\t   printf '%s\\n' "$hijack_rules" | grep -q '^table inet nikki {' &&
\t\t   printf 'destroy table inet nikki\\n%s\\n' "$hijack_rules" | nft -f -; then
\t\t\tlog "Proxy" "Hijack successful."
\t\telse
\t\t\tlog "Proxy" "Hijack failed; no new table committed."
\t\t\treturn 1
\t\tfi"""

CLEANUP_RULES_OLD = """\t# delete routing policy
\tip -4 rule del table "$tproxy_route_table" > /dev/null 2>&1
\tip -4 rule del table "$tun_route_table" > /dev/null 2>&1
\tip -6 rule del table "$tproxy_route_table" > /dev/null 2>&1
\tip -6 rule del table "$tun_route_table" > /dev/null 2>&1"""

CLEANUP_RULES_NEW = """\t# delete routing policy (drain any duplicate rule entries)
\twhile ip -4 rule del table "$tproxy_route_table" > /dev/null 2>&1; do :; done
\twhile ip -4 rule del table "$tun_route_table" > /dev/null 2>&1; do :; done
\twhile ip -6 rule del table "$tproxy_route_table" > /dev/null 2>&1; do :; done
\twhile ip -6 rule del table "$tun_route_table" > /dev/null 2>&1; do :; done"""

FW_OLD = """\t\tnft insert rule inet fw4 input iifname "$tun_device" counter accept comment "nikki"
\t\tnft insert rule inet fw4 forward oifname "$tun_device" counter accept comment "nikki"
\t\tnft insert rule inet fw4 forward iifname "$tun_device" counter accept comment "nikki\""""

FW_NEW = """\t\t# OpenWRT-CI: serialize and deduplicate fw4 nikki tun rules
\t\tmkdir -p /var/lock
\t\texec 8>/var/lock/nikki-fw4-include.lock || exit 1
\t\tflock -w 10 8 || exit 1
\t\tensure_tun_accept() {
\t\t\tlocal chain="$1" direction="$2" rules
\t\t\trules="$(nft -s list chain inet fw4 "$chain")" || return 1
\t\t\tprintf '%s\\n' "$rules" | sed 's/^[[:space:]]*//' |
\t\t\t\tgrep -Fxq "$direction \\"$tun_device\\" counter accept comment \\"nikki\\"" && return 0
\t\t\tnft insert rule inet fw4 "$chain" "$direction" "$tun_device" counter accept comment "nikki"
\t\t}
\t\tensure_tun_accept input iifname || exit 1
\t\tensure_tun_accept forward oifname || exit 1
\t\tensure_tun_accept forward iifname || exit 1"""


def patch_init(path: Path) -> None:
    original = path.read_text()
    if INIT_MARKER in original:
        for snippet in (
            STARTUP_GUARD_BLOCK,
            CHECK_PROFILE_NEW,
            START_CORE_NEW,
            ROUTING_HIJACK_NEW,
            CLEANUP_RULES_NEW,
        ):
            if snippet not in original:
                raise ValueError("Nikki init partially patched or drifted from expected block")
        return

    replacements = (
        (EXTRA_CLEAR_LOGS, STARTUP_GUARD_BLOCK, "extra_command clear_logs"),
        (CHECK_PROFILE_OLD, CHECK_PROFILE_NEW, "check profile"),
        (START_CORE_OLD, START_CORE_NEW, "start core"),
        (ROUTING_HIJACK_OLD, ROUTING_HIJACK_NEW, "service_started routing/hijack"),
        (CLEANUP_RULES_OLD, CLEANUP_RULES_NEW, "cleanup routing rules"),
    )
    updated = original
    for old, new, label in replacements:
        actual = updated.count(old)
        if actual != 1:
            raise ValueError(f"Nikki init layout changed around {label}: expected 1 occurrence, got {actual}")
        updated = updated.replace(old, new, 1)
    path.write_text(updated)


def patch_firewall_include(path: Path) -> None:
    original = path.read_text()
    if FW_MARKER in original:
        if FW_NEW not in original:
            raise ValueError("Nikki firewall_include.sh partially patched or drifted")
        return

    actual = original.count(FW_OLD)
    if actual != 1:
        raise ValueError(f"Nikki firewall_include.sh layout changed: expected 1 occurrence, got {actual}")
    if 'tun_device=$(yq -M ' not in original:
        raise ValueError("Nikki firewall_include.sh missing expected tun_device lookup")
    path.write_text(original.replace(FW_OLD, FW_NEW, 1))


def patch_all(init_path: Path, fw_include_path: Path) -> None:
    # Validate both files before writing either one so failure is atomic.
    init_orig = init_path.read_text()
    fw_orig = fw_include_path.read_text()
    try:
        patch_init(init_path)
        patch_firewall_include(fw_include_path)
    except Exception:
        init_path.write_text(init_orig)
        fw_include_path.write_text(fw_orig)
        raise


if __name__ == "__main__":
    if len(sys.argv) != 3:
        raise SystemExit("usage: patch_nikki_startup_and_nft.py <nikki.init> <firewall_include.sh>")
    patch_all(Path(sys.argv[1]), Path(sys.argv[2]))
