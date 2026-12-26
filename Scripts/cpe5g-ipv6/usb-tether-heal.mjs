// Self-healing supervisor for UDX710 connmand + USB gadget tethering.
// When UDX710 auto-reboots (04:16 daily), S90connman has no inittab respawn;
// if connmand exits or misses gadget tethering setup, usb0 loses 192.168.66.1,
// DHCP and NAT, which also makes TCP ADB 192.168.66.1:5555 unreachable.
// Recover out-of-band over USB ADB (class ff/42/01) without AT/CFUN/quota writes.
import fs from 'node:fs';
import net from 'node:net';
import path from 'node:path';
import {execFile} from 'node:child_process';
import { promisify } from 'node:util';

const execFileAsync = promisify(execFile);

export const usbAdbHelperPath = '/usr/libexec/cpe5g-ipv6/usb-adb-shell.py';

export const healCommand = [
 'mkdir -p /var/run/connman',
 'pidof connmand >/dev/null 2>&1 || /usr/sbin/connmand',
 'sleep 1',
 'connmanctl enable cellular >/dev/null 2>&1 || true',
 'sleep 2',
 'ip link set sipa_eth0 up 2>/dev/null || true',
 'svc=$(connmanctl services 2>/dev/null | awk "/cellular_[0-9]+_context1/{print \\$NF; exit}")',
 'if [ -n "$svc" ] && ! ip -4 route show 2>/dev/null | grep -q "^default "; then ' +
  'connmanctl disconnect "$svc" >/dev/null 2>&1 || true; sleep 2; ' +
  'ip link set sipa_eth0 up 2>/dev/null || true; ' +
  'connmanctl connect "$svc" >/dev/null 2>&1 || true; sleep 3; ' +
  'ip link set sipa_eth0 up 2>/dev/null || true; ' +
  'ip -4 route show 2>/dev/null | grep -q "^default " || ip -4 route replace default dev sipa_eth0 2>/dev/null || true; ' +
 'fi',
 'if ! ip -4 addr show dev usb0 2>/dev/null | grep -q "192\\.168\\.66\\.1/" || ' +
  '! iptables -t nat -S connman-POSTROUTING 2>/dev/null | grep -q MASQUERADE; then ' +
  'connmanctl enable gadget >/dev/null 2>&1 || true; ' +
  'connmanctl tether gadget off >/dev/null 2>&1 || true; sleep 1; ' +
  'connmanctl tether gadget on >/dev/null 2>&1 || true; sleep 2; ' +
 'fi',
 'ip route replace 192.168.13.0/24 via 192.168.66.2 dev usb0 2>/dev/null || true',
 'printf "CPE6_USB_HEAL_OK\\n"'
].join('; ');

export function findPythonBinary(candidates = [
 '/usr/local/bin/python3',
 '/usr/bin/python3'
], uvRoot = '/data/uv/python') {
 for (const bin of candidates) {
  try {
   fs.accessSync(bin, fs.constants.X_OK);
   return bin;
  } catch {}
 }
 try {
  for (const entry of fs.readdirSync(uvRoot).sort().reverse()) {
   const candidate = path.join(uvRoot, entry, 'bin', 'python3');
   try {
    fs.accessSync(candidate, fs.constants.X_OK);
    return candidate;
   } catch {}
  }
 } catch {}
 return null;
}

export function hasUsbAdbInterface(sysfsRoot = '/sys/bus/usb/devices', vendor = '1782') {
 const wanted = String(vendor || '').toLowerCase();
 let entries = [];
 try { entries = fs.readdirSync(sysfsRoot); } catch { return false; }
 for (const name of entries) {
  const devDir = path.join(sysfsRoot, name);
  try {
   const vid = fs.readFileSync(path.join(devDir, 'idVendor'), 'utf8').trim().toLowerCase();
   if (wanted && vid !== wanted) continue;
   for (const sub of fs.readdirSync(devDir)) {
    if (!sub.startsWith(name + ':')) continue;
    const ifDir = path.join(devDir, sub);
    const cls = fs.readFileSync(path.join(ifDir, 'bInterfaceClass'), 'utf8').trim().toLowerCase();
    const sc = fs.readFileSync(path.join(ifDir, 'bInterfaceSubClass'), 'utf8').trim().toLowerCase();
    const pro = fs.readFileSync(path.join(ifDir, 'bInterfaceProtocol'), 'utf8').trim().toLowerCase();
    let bound = false; try { fs.lstatSync(path.join(ifDir, 'driver')); bound = true; } catch {}
    if (cls === 'ff' && sc === '42' && pro === '01' && !bound) {
     return true;
    }
   }
  } catch {}
 }
 return false;
}

export function defaultProbeTcp(host = '192.168.66.1', port = 5555, timeoutMs = 2000, signal) {
 return new Promise(resolve => {
  if (signal?.aborted) { resolve(false); return; }
  const sock = new net.Socket();
  let settled = false;
  const finish = ok => {
   if (settled) return;
   settled = true;
   signal?.removeEventListener('abort', onAbort);
   sock.destroy();
   resolve(ok);
  };
  const onAbort = () => finish(false);
  signal?.addEventListener('abort', onAbort, {once: true});
  sock.setTimeout(timeoutMs, () => finish(false));
  sock.once('connect', () => finish(true));
  sock.once('error', () => finish(false));
  try { sock.connect({host, port}); } catch { finish(false); }
 });
}

async function defaultRead5gUp({signal} = {}) {
 try {
  const {stdout} = await execFileAsync('ubus', ['call', 'network.interface.5G', 'status'], {
   encoding: 'utf8',
   timeout: 3000,
   signal
  });
  const st = JSON.parse(stdout);
  return st?.up === true && Array.isArray(st['ipv4-address']) && st['ipv4-address'].length > 0;
 } catch {
  return false;
 }
}

async function defaultRunUsbHeal({signal, helperPath = usbAdbHelperPath, vendor = '1782'} = {}) {
 const py = findPythonBinary();
 if (!py) throw Error('Python 3 runtime unavailable for USB ADB recovery');
 const {stdout} = await execFileAsync(py, [helperPath, '--vendor', vendor, '--timeout-ms', '15000', healCommand], {
  encoding: 'utf8',
  timeout: 35000,
  signal
 });
 return stdout;
}

async function defaultNudgeDhcp({signal} = {}) {
 await execFileAsync('/sbin/ifup', ['5G'], {encoding: 'utf8', timeout: 5000, signal});
}

export function createUsbTetherHealer({
 host = '192.168.66.1',
 port = 5555,
 failureThreshold = 2,
 cooldownMs = 120000,
 now = () => Date.now(),
 probeTcp = defaultProbeTcp,
 read5gUp = defaultRead5gUp,
 checkUsbAdb = () => hasUsbAdbInterface(),
 runUsbHeal = defaultRunUsbHeal,
 nudgeDhcp = defaultNudgeDhcp
} = {}) {
 if (!Number.isInteger(failureThreshold) || failureThreshold < 1) throw Error('Invalid failureThreshold');
 if (!Number.isInteger(cooldownMs) || cooldownMs < 0) throw Error('Invalid cooldownMs');
 let tcpFailures = 0;
 let dhcpFailures = 0;
 let lastActionAt = -Infinity;

 return {
  async check({signal} = {}) {
   const [up5g, tcpOk] = await Promise.all([
    read5gUp({signal}),
    probeTcp(host, port, 2000, signal)
   ]);
   if (signal?.aborted) return {action: 'aborted', healed: false};

   if (tcpOk && up5g) {
    tcpFailures = 0;
    dhcpFailures = 0;
    return {action: 'healthy', healed: false};
   }

   const ts = now();
   if (tcpOk && !up5g) {
    tcpFailures = 0;
    dhcpFailures += 1;
    if (dhcpFailures < failureThreshold || ts - lastActionAt < cooldownMs) {
     return {action: 'dhcp-pending', healed: false};
    }
    lastActionAt = ts;
    dhcpFailures = 0;
    await nudgeDhcp({signal});
    return {action: 'nudged-dhcp', healed: false};
   }

   dhcpFailures = 0;
   tcpFailures += 1;
   if (tcpFailures < failureThreshold) {
    return {action: 'confirming-modem-down', healed: false};
   }
   if (ts - lastActionAt < cooldownMs) {
    return {action: 'cooldown', healed: false};
   }
   if (!checkUsbAdb()) {
    return {action: 'no-usb-adb-device', healed: false};
   }

   const out = await runUsbHeal({signal});
   if (!String(out || '').includes('CPE6_USB_HEAL_OK')) {
    throw Error('USB ADB tethering recovery did not confirm completion');
   }
   lastActionAt = now();
   tcpFailures = 0;
   try { await nudgeDhcp({signal}); } catch {}
   return {action: 'healed-usb-tether', healed: true};
  }
 };
}
