from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory
import unittest

from Scripts.patch_nikki_cron_self_restart import patch as patch_cron
from Scripts.patch_nikki_dns_overlay import patch as patch_dns_overlay
from Scripts.patch_nikki_startup_and_nft import patch_all


ROOT = Path(__file__).resolve().parent.parent

SAMPLE_INIT = """#!/bin/sh /etc/rc.common

START=99
STOP=10
USE_PROCD=1

PROG="/usr/bin/mihomo"

. "$IPKG_INSTROOT/etc/nikki/scripts/include.sh"

extra_command 'update_subscription' 'Update subscription by section id'
extra_command 'clear_logs' 'Clear logs if size exceeds the limit'

start_service() {
\tif [ "$overwrite_fake_ip_filter" = 1 ]; then
\t\tyq -M -i 'del(.dns.fake-ip-filter)' "$RUN_PROFILE_PATH"
\tfi
\tif [ "$overwrite_dns_nameserver_policy" = 1 ]; then
\t\tyq -M -i 'del(.dns.nameserver-policy)' "$RUN_PROFILE_PATH"
\tfi
\tyq ea '. as $item ireduce ({}; . * $item )' "$RUN_PROFILE_PATH" -
\tyq ea '. as $item ireduce ({}; . * $item )' "$RUN_PROFILE_PATH" "$MIXIN_FILE_PATH" -
\t# check profile
\tif [ "$core_only" = 0 ] && [ "$proxy_enabled" = 1 ]; then
\t\tlog "Profile" "Checking..."
\tfi
\t# start core
\tlog "Core" "Start."
\tprocd_open_instance nikki
\tprocd_close_instance
\tif [ "$reload_cron" = 1 ]; then
\t\t/etc/init.d/cron restart
\tfi
\ttouch "$STARTED_FLAG_PATH"
}

service_started() {
\tif [ "$core_only" = 0 ]; then
\t\t# ip route and rule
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
\t\tfi
\tfi
}

service_stopped() {
\tcleanup
}

cleanup() {
\t# delete routing policy
\tip -4 rule del table "$tproxy_route_table" > /dev/null 2>&1
\tip -4 rule del table "$tun_route_table" > /dev/null 2>&1
\tip -6 rule del table "$tproxy_route_table" > /dev/null 2>&1
\tip -6 rule del table "$tun_route_table" > /dev/null 2>&1
\tif grep -q "#nikki" "/etc/crontabs/root"; then
\t\tsed -i "/#nikki/d" "/etc/crontabs/root"
\t\t/etc/init.d/cron restart
\tfi
}

update_subscription() {
\tuci_commit "nikki"
}
"""

SAMPLE_FW = """#!/bin/sh

. "$IPKG_INSTROOT/lib/functions.sh"
. "$IPKG_INSTROOT/etc/nikki/scripts/include.sh"

if [ "$enabled" = 1 ] && [ "$core_only" = 0 ] && [ "$proxy_enabled" = 1 ]; then
\tif [ "$tcp_mode" = "tun" ] || [ "$udp_mode" = "tun" ]; then
\t\ttun_device=$(yq -M "(.tun | select(.enable) | .device) // (.listeners[] | select(.name == \\"$tun_listener_name\\" and .type == \\"tun\\") | .device)" "$RUN_PROFILE_PATH")
\t\tnft insert rule inet fw4 input iifname "$tun_device" counter accept comment "nikki"
\t\tnft insert rule inet fw4 forward oifname "$tun_device" counter accept comment "nikki"
\t\tnft insert rule inet fw4 forward iifname "$tun_device" counter accept comment "nikki"
\tfi
fi

exit 0
"""


class NikkiStartupAndNftPatchTest(unittest.TestCase):
    def test_combined_patch_chain_and_idempotency(self):
        with TemporaryDirectory() as td:
            init_file = Path(td) / "nikki.init"
            fw_file = Path(td) / "firewall_include.sh"
            init_file.write_text(SAMPLE_INIT)
            fw_file.write_text(SAMPLE_FW)

            subprocess.run(
                ["sh", str(ROOT / "Scripts/patch_nikki_subscription_status.sh"), str(init_file)],
                check=True,
            )
            patch_dns_overlay(init_file)
            patch_cron(init_file)
            patch_all(init_file, fw_file)

            first_init = init_file.read_text()
            first_fw = fw_file.read_text()

            # Re-applying must be 100% idempotent
            patch_dns_overlay(init_file)
            patch_cron(init_file)
            patch_all(init_file, fw_file)
            self.assertEqual(first_init, init_file.read_text())
            self.assertEqual(first_fw, fw_file.read_text())

            # Syntax check under POSIX sh
            subprocess.run(["sh", "-n", str(init_file)], check=True)
            subprocess.run(["sh", "-n", str(fw_file)], check=True)

            self.assertIn("flock -w 100 7", first_init)
            self.assertIn("nikki_wait_controller_lan", first_init)
            self.assertIn("obsidian.lucky.jmsu.top", first_init)
            self.assertNotIn("sub.lucky.jmsu.top", first_init)
            self.assertNotIn("sub-esa.lucky.jmsu.top", first_init)
            self.assertIn("destroy table inet nikki", first_init)
            self.assertIn("ensure_nikki_fwmark_rule", first_init)
            self.assertNotIn('utpl -S "$HIJACK_UT" | nft -f -', first_init)
            self.assertIn("nft -s list chain inet fw4", first_fw)
            self.assertIn("flock -w 10 8", first_fw)

    def test_fails_closed_atomically_when_init_drifts(self):
        with TemporaryDirectory() as td:
            init_file = Path(td) / "nikki.init"
            fw_file = Path(td) / "firewall_include.sh"
            drifted_init = SAMPLE_INIT.replace('utpl -S "$HIJACK_UT" | nft -f -', "nft -f /etc/nikki/custom.nft")
            init_file.write_text(drifted_init)
            fw_file.write_text(SAMPLE_FW)

            with self.assertRaisesRegex(ValueError, "layout changed"):
                patch_all(init_file, fw_file)

            self.assertEqual(drifted_init, init_file.read_text())
            self.assertEqual(SAMPLE_FW, fw_file.read_text())

    def test_fails_closed_atomically_when_firewall_include_drifts(self):
        with TemporaryDirectory() as td:
            init_file = Path(td) / "nikki.init"
            fw_file = Path(td) / "firewall_include.sh"
            drifted_fw = SAMPLE_FW.replace('comment "nikki"', 'comment "changed"')
            init_file.write_text(SAMPLE_INIT)
            fw_file.write_text(drifted_fw)

            with self.assertRaisesRegex(ValueError, "firewall_include.sh layout changed"):
                patch_all(init_file, fw_file)

            self.assertEqual(SAMPLE_INIT, init_file.read_text())
            self.assertEqual(drifted_fw, fw_file.read_text())


if __name__ == "__main__":
    unittest.main()
