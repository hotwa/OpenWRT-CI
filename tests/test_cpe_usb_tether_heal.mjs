import {test} from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {
 createUsbTetherHealer,
 hasUsbAdbInterface,
 healCommand
} from '../Scripts/cpe5g-ipv6/usb-tether-heal.mjs';

test('healCommand never issues AT, CFUN, or quota-reset mutations', () => {
 assert.ok(healCommand.includes('connmand'));
 assert.ok(healCommand.includes('connmanctl tether gadget on'));
 assert.ok(healCommand.includes('CPE6_USB_HEAL_OK'));
 assert.doesNotMatch(healCommand, /\b(AT\+|CFUN|sqlite3|vnstat|6677\.db|ledger\.json)\b/i);
});

test('healthy 5G interface and reachable TCP 5555 never trigger USB ADB', async () => {
 let heals = 0, nudges = 0;
 const healer = createUsbTetherHealer({
  probeTcp: async () => true,
  read5gUp: async () => true,
  checkUsbAdb: () => true,
  runUsbHeal: async () => { heals++; return 'CPE6_USB_HEAL_OK'; },
  nudgeDhcp: async () => { nudges++; }
 });
 const r = await healer.check();
 assert.deepEqual(r, {action: 'healthy', healed: false});
 assert.equal(heals, 0);
 assert.equal(nudges, 0);
});

test('two consecutive TCP 5555 failures trigger out-of-band USB ADB heal and respect cooldown', async () => {
 let clock = 1000, heals = 0, nudges = 0, tcpOk = false, up5g = false;
 const healer = createUsbTetherHealer({
  failureThreshold: 2,
  cooldownMs: 120000,
  now: () => clock,
  probeTcp: async () => tcpOk,
  read5gUp: async () => up5g,
  checkUsbAdb: () => true,
  runUsbHeal: async () => { heals++; return 'CPE6_USB_HEAL_OK\n'; },
  nudgeDhcp: async () => { nudges++; }
 });

 assert.deepEqual(await healer.check(), {action: 'confirming-modem-down', healed: false});
 assert.equal(heals, 0);

 clock += 30000;
 assert.deepEqual(await healer.check(), {action: 'healed-usb-tether', healed: true});
 assert.equal(heals, 1);
 assert.equal(nudges, 1);

 // Immediate subsequent failure inside cooldown window must not hammer USB ADB.
 clock += 30000;
 assert.deepEqual(await healer.check(), {action: 'confirming-modem-down', healed: false});
 clock += 30000;
 assert.deepEqual(await healer.check(), {action: 'cooldown', healed: false});
 assert.equal(heals, 1);

 // Once online, counters reset cleanly.
 tcpOk = true;
 up5g = true;
 clock += 30000;
 assert.deepEqual(await healer.check(), {action: 'healthy', healed: false});
});

test('reachable TCP 5555 with stalled 5G DHCP nudges ifup 5G without USB ADB', async () => {
 let clock = 5000, heals = 0, nudges = 0;
 const healer = createUsbTetherHealer({
  failureThreshold: 2,
  cooldownMs: 60000,
  now: () => clock,
  probeTcp: async () => true,
  read5gUp: async () => false,
  checkUsbAdb: () => true,
  runUsbHeal: async () => { heals++; return 'CPE6_USB_HEAL_OK'; },
  nudgeDhcp: async () => { nudges++; }
 });
 assert.deepEqual(await healer.check(), {action: 'dhcp-pending', healed: false});
 clock += 30000;
 assert.deepEqual(await healer.check(), {action: 'nudged-dhcp', healed: false});
 assert.equal(heals, 0);
 assert.equal(nudges, 1);
});

test('hasUsbAdbInterface detects unbound 1782 ff/42/01 sysfs entry and ignores bound driver', () => {
 const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'cpe-usb-adb-'));
 try {
  const ifDir = path.join(tmp, '1-1', '1-1:1.6');
  fs.mkdirSync(ifDir, {recursive: true});
  fs.writeFileSync(path.join(tmp, '1-1', 'idVendor'), '1782\n');
  fs.writeFileSync(path.join(ifDir, 'bInterfaceClass'), 'ff\n');
  fs.writeFileSync(path.join(ifDir, 'bInterfaceSubClass'), '42\n');
  fs.writeFileSync(path.join(ifDir, 'bInterfaceProtocol'), '01\n');
  assert.equal(hasUsbAdbInterface(tmp, '1782'), true);
  assert.equal(hasUsbAdbInterface(tmp, '1234'), false);
  fs.symlinkSync('/sys/bus/usb/drivers/dummy', path.join(ifDir, 'driver'));
  assert.equal(hasUsbAdbInterface(tmp, '1782'), false);
 } finally {
  fs.rmSync(tmp, {recursive: true, force: true});
 }
});
