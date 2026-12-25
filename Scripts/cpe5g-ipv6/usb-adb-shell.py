#!/usr/bin/env python3
"""Out-of-band USB ADB shell transport for attached Unisoc UDX710 (ff/42/01).

Used ONLY by CPE-5G recovery when the modem's internal connmand/gadget
tethering drops usb0 (192.168.66.1), making TCP ADB 192.168.66.1:5555
unreachable. Never provisions ADB keys (AUTH fails closed) and always releases
the USB interface and flock on exit.
"""
import argparse
import ctypes
import fcntl
import glob
import os
import struct
import sys

USBDEVFS_BULK = 0xC0185502
USBDEVFS_CLAIMINTERFACE = 0x8004550F
USBDEVFS_RELEASEINTERFACE = 0x80045510
MAX_CMD_BYTES = 8192
MAX_OUTPUT_BYTES = 262144


def code_u32(tag: bytes) -> int:
    return struct.unpack("<I", tag)[0]


def make_adb_packet(tag: bytes, arg0: int, arg1: int, payload: bytes = b"") -> bytes:
    if len(tag) != 4 or len(payload) > MAX_OUTPUT_BYTES:
        raise ValueError("Invalid ADB frame")
    cmd = code_u32(tag)
    csum = sum(payload) & 0xFFFFFFFF
    magic = cmd ^ 0xFFFFFFFF
    return struct.pack("<6I", cmd, arg0, arg1, len(payload), csum, magic) + payload


def find_usb_adb_device(sysfs_root: str = "/sys/bus/usb/devices", vendor: str = "1782"):
    want_vendor = vendor.lower()
    for devdir in sorted(glob.glob(os.path.join(sysfs_root, "*"))):
        vfile = os.path.join(devdir, "idVendor")
        bfile = os.path.join(devdir, "busnum")
        dfile = os.path.join(devdir, "devnum")
        if not (os.path.isfile(vfile) and os.path.isfile(bfile) and os.path.isfile(dfile)):
            continue
        try:
            vid = open(vfile, encoding="utf-8").read().strip().lower()
            if want_vendor and vid != want_vendor:
                continue
            busnum = int(open(bfile, encoding="utf-8").read().strip())
            devnum = int(open(dfile, encoding="utf-8").read().strip())
        except OSError:
            continue
        devname = os.path.basename(devdir)
        for ifdir in sorted(glob.glob(os.path.join(devdir, f"{devname}:*"))):
            try:
                cls = open(os.path.join(ifdir, "bInterfaceClass"), encoding="utf-8").read().strip().lower()
                sub = open(os.path.join(ifdir, "bInterfaceSubClass"), encoding="utf-8").read().strip().lower()
                pro = open(os.path.join(ifdir, "bInterfaceProtocol"), encoding="utf-8").read().strip().lower()
            except OSError:
                continue
            if (cls, sub, pro) != ("ff", "42", "01"):
                continue
            # Refuse to detach any kernel driver; ADB ff/42/01 must be unbound.
            if os.path.lexists(os.path.join(ifdir, "driver")):
                continue
            try:
                iface_num = int(open(os.path.join(ifdir, "bInterfaceNumber"), encoding="utf-8").read().strip(), 16)
            except (OSError, ValueError):
                continue
            ep_in = None
            ep_out = None
            for epdir in sorted(glob.glob(os.path.join(ifdir, "ep_*"))):
                try:
                    eptype = open(os.path.join(epdir, "type"), encoding="utf-8").read().strip().lower()
                    addr = int(open(os.path.join(epdir, "bEndpointAddress"), encoding="utf-8").read().strip(), 16)
                except (OSError, ValueError):
                    continue
                if eptype != "bulk":
                    continue
                if addr & 0x80:
                    ep_in = addr
                else:
                    ep_out = addr
            if ep_in is not None and ep_out is not None:
                return {
                    "busnum": busnum,
                    "devnum": devnum,
                    "devpath": f"/dev/bus/usb/{busnum:03d}/{devnum:03d}",
                    "iface_num": iface_num,
                    "ep_in": ep_in,
                    "ep_out": ep_out,
                }
    return None


def acquire_lock(lock_dir: str = "/var/run/cpe5g-usb-adb"):
    os.makedirs(lock_dir, mode=0o700, exist_ok=True)
    st = os.lstat(lock_dir)
    if st.st_uid != os.getuid() or (st.st_mode & 0o077) != 0:
        os.chmod(lock_dir, 0o700)
    lock_path = os.path.join(lock_dir, "usb-adb.lock")
    fd = os.open(lock_path, os.O_RDWR | os.O_CREAT | getattr(os, "O_NOFOLLOW", 0), 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError as exc:
        os.close(fd)
        raise RuntimeError("USB ADB lock busy") from exc
    return fd


def run_usb_adb_shell(command: str, vendor: str = "1782", timeout_ms: int = 12000) -> str:
    if not command or len(command.encode("utf-8")) > MAX_CMD_BYTES:
        raise ValueError("Invalid USB ADB shell command length")
    info = find_usb_adb_device(vendor=vendor)
    if not info:
        raise RuntimeError("USB ADB interface (ff/42/01) not found")

    lock_fd = acquire_lock()
    usb_fd = os.open(info["devpath"], os.O_RDWR)
    claim_arg = bytearray(struct.pack("I", info["iface_num"]))
    claimed = False
    try:
        fcntl.ioctl(usb_fd, USBDEVFS_CLAIMINTERFACE, claim_arg)
        claimed = True

        def bulk_write(ep: int, data: bytes):
            buf = ctypes.create_string_buffer(data, len(data))
            req = bytearray(struct.pack("III4xQ", ep, len(data), timeout_ms, ctypes.addressof(buf)))
            return fcntl.ioctl(usb_fd, USBDEVFS_BULK, req)

        def bulk_read(ep: int, length: int) -> bytes:
            buf = ctypes.create_string_buffer(length)
            req = bytearray(struct.pack("III4xQ", ep, length, timeout_ms, ctypes.addressof(buf)))
            n = fcntl.ioctl(usb_fd, USBDEVFS_BULK, req)
            return buf.raw[:n]

        def send_msg(tag: bytes, a0: int, a1: int, payload: bytes = b""):
            pkt = make_adb_packet(tag, a0, a1, payload)
            bulk_write(info["ep_out"], pkt[:24])
            if payload:
                bulk_write(info["ep_out"], payload)

        def recv_msg():
            raw = bulk_read(info["ep_in"], 24)
            if len(raw) != 24:
                raise RuntimeError(f"Short USB ADB header: {len(raw)}")
            cmd, a0, a1, dlen, csum, magic = struct.unpack("<6I", raw)
            if dlen > MAX_OUTPUT_BYTES or magic != (cmd ^ 0xFFFFFFFF):
                raise RuntimeError("Invalid USB ADB response header")
            chunks = []
            rem = dlen
            while rem > 0:
                part = bulk_read(info["ep_in"], rem)
                if not part:
                    break
                chunks.append(part)
                rem -= len(part)
            body = b"".join(chunks)
            if (sum(body) & 0xFFFFFFFF) != csum:
                raise RuntimeError("USB ADB payload checksum mismatch")
            return struct.pack("<I", cmd), a0, a1, body

        send_msg(b"CNXN", 0x01000000, 4096, b"host::\0")
        while True:
            tag, _, _, _ = recv_msg()
            if tag == b"AUTH":
                raise RuntimeError("USB ADB requires authentication; refusing key provisioning")
            if tag == b"CNXN":
                break

        send_msg(b"OPEN", 1, 0, f"shell:{command}\0".encode("utf-8"))
        out = []
        total = 0
        while True:
            tag, a0, _, body = recv_msg()
            if tag == b"OKAY":
                continue
            if tag == b"WRTE":
                total += len(body)
                if total > MAX_OUTPUT_BYTES:
                    raise RuntimeError("USB ADB output exceeds bound")
                out.append(body)
                send_msg(b"OKAY", 1, a0)
            elif tag == b"CLSE":
                send_msg(b"CLSE", 1, a0)
                break
            else:
                raise RuntimeError(f"Unexpected USB ADB frame: {tag!r}")
        return b"".join(out).decode("utf-8", "replace")
    finally:
        if claimed:
            try:
                fcntl.ioctl(usb_fd, USBDEVFS_RELEASEINTERFACE, claim_arg)
            except OSError:
                pass
        os.close(usb_fd)
        try:
            fcntl.flock(lock_fd, fcntl.LOCK_UN)
        except OSError:
            pass
        os.close(lock_fd)


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description="Out-of-band USB ADB shell helper for CPE-5G")
    parser.add_argument("--vendor", default="1782", help="USB idVendor hex (default: 1782)")
    parser.add_argument("--timeout-ms", type=int, default=12000, help="USB bulk timeout in ms")
    parser.add_argument("--probe-only", action="store_true", help="Exit 0 if USB ADB interface is present")
    parser.add_argument("command", nargs="?", help="Remote shell command to execute")
    args = parser.parse_args(argv)

    if args.probe_only:
        info = find_usb_adb_device(vendor=args.vendor)
        if not info:
            return 1
        print(f"{info['devpath']} iface={info['iface_num']} in=0x{info['ep_in']:02x} out=0x{info['ep_out']:02x}")
        return 0

    if not args.command:
        parser.error("command is required unless --probe-only is set")
    sys.stdout.write(run_usb_adb_shell(args.command, vendor=args.vendor, timeout_ms=args.timeout_ms))
    return 0


if __name__ == "__main__":
    sys.exit(main())
