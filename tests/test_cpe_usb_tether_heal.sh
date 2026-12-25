#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

python3 -m py_compile "$ROOT_DIR/Scripts/cpe5g-ipv6/usb-adb-shell.py"

python3 - "$ROOT_DIR" <<'PYTEST'
import importlib.util
import pathlib
import struct
import sys
import tempfile

root = pathlib.Path(sys.argv[1])
spec = importlib.util.spec_from_file_location("usb_adb_shell", root / "Scripts/cpe5g-ipv6/usb-adb-shell.py")
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

pkt = mod.make_adb_packet(b"CNXN", 0x01000000, 4096, b"host::\0")
assert len(pkt) == 24 + 7
cmd, a0, a1, dlen, csum, magic = struct.unpack("<6I", pkt[:24])
assert cmd == struct.unpack("<I", b"CNXN")[0]
assert a0 == 0x01000000 and a1 == 4096 and dlen == 7
assert csum == sum(b"host::\0")
assert magic == (cmd ^ 0xFFFFFFFF)

with tempfile.TemporaryDirectory() as tmp:
    p = pathlib.Path(tmp)
    dev = p / "1-1"
    ifc = dev / "1-1:1.6"
    ep_out = ifc / "ep_06"
    ep_in = ifc / "ep_87"
    ep_out.mkdir(parents=True)
    ep_in.mkdir(parents=True)
    (dev / "idVendor").write_text("1782\n")
    (dev / "busnum").write_text("1\n")
    (dev / "devnum").write_text("23\n")
    (ifc / "bInterfaceClass").write_text("ff\n")
    (ifc / "bInterfaceSubClass").write_text("42\n")
    (ifc / "bInterfaceProtocol").write_text("01\n")
    (ifc / "bInterfaceNumber").write_text("06\n")
    (ep_out / "type").write_text("Bulk\n")
    (ep_out / "bEndpointAddress").write_text("06\n")
    (ep_in / "type").write_text("Bulk\n")
    (ep_in / "bEndpointAddress").write_text("87\n")

    found = mod.find_usb_adb_device(str(p), vendor="1782")
    assert found == {
        "busnum": 1,
        "devnum": 23,
        "devpath": "/dev/bus/usb/001/023",
        "iface_num": 6,
        "ep_in": 0x87,
        "ep_out": 0x06,
    }, found

    (ifc / "driver").symlink_to("/sys/bus/usb/drivers/dummy")
    assert mod.find_usb_adb_device(str(p), vendor="1782") is None
PYTEST

node --test "$ROOT_DIR/tests/test_cpe_usb_tether_heal.mjs"
echo "PASS: test_cpe_usb_tether_heal.sh"
