import {test} from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {applyCarrierGuard, QuotaLedger} from '../Scripts/cpe5g-ipv6/quota-ledger.mjs';
import {publicQuota} from '../Scripts/cpe5g-ipv6/public-access.mjs';

const boot = '11111111-1111-1111-1111-111111111111';
const mounts = () => '/dev/mmcblk0p27 /data ext4 rw,noatime 0 0\n';

function tmpdir(t) {
  const d = fs.mkdtempSync(path.join(os.tmpdir(), 'cpe-cguard-'));
  fs.chmodSync(d, 0o700);
  t.after(() => fs.rmSync(d, {recursive: true, force: true}));
  return d;
}

function writeGuard(file, obj, mode = 0o600) {
  fs.writeFileSync(file, JSON.stringify(obj) + '\n', {mode});
  fs.chmodSync(file, mode);
}

test('missing, expired, corrupted, disabled, or unsafe carrier-guard falls back to local 40 GiB cap', t => {
  const d = tmpdir(t);
  const gf = path.join(d, 'carrier-guard.json');
  const now = 1800000000;
  const base = {enabled: true, limit: '42949672960', used: '5000000000', blocked: false};

  // missing
  assert.deepEqual(applyCarrierGuard(base, {file: gf, now}), base);
  // expired
  writeGuard(gf, {version: 1, enabled: true, dynamic_limit: '100', updated: now - 10000, expires_at: now - 1, carrier_blocked: true});
  assert.deepEqual(applyCarrierGuard(base, {file: gf, now}), base);
  // disabled
  writeGuard(gf, {version: 1, enabled: false, dynamic_limit: '100', updated: now - 10, expires_at: now + 3600, carrier_blocked: true});
  assert.deepEqual(applyCarrierGuard(base, {file: gf, now}), base);
  // unsafe mode (0644)
  writeGuard(gf, {version: 1, enabled: true, dynamic_limit: '100', updated: now - 10, expires_at: now + 3600, carrier_blocked: true}, 0o644);
  assert.deepEqual(applyCarrierGuard(base, {file: gf, now}), base);
  // corrupted JSON
  fs.writeFileSync(gf, '{bad', {mode: 0o600});
  assert.deepEqual(applyCarrierGuard(base, {file: gf, now}), base);
});

test('fresh carrier-guard tightens effective limit and blocks burst download before overage', t => {
  const d = tmpdir(t);
  const gf = path.join(d, 'carrier-guard.json');
  const now = 1800000000;
  writeGuard(gf, {
    version: 1, enabled: true, source: 'china-telecom-10001-sms',
    remaining_gb: 21.35, buffer_gb: 2.0, carrier_blocked: false,
    dynamic_limit: '25000000000', updated: now - 60, expires_at: now + 3600,
  });

  const ok = applyCarrierGuard({enabled: true, limit: '42949672960', used: '5000000000', blocked: false}, {file: gf, now});
  assert.equal(ok.limit, '25000000000');
  assert.equal(ok.local_limit, '42949672960');
  assert.equal(ok.blocked, false);
  assert.equal(publicQuota(ok), true);

  // Burst download pushes local usage to dynamic_limit -> immediately blocked!
  const burst = applyCarrierGuard({enabled: true, limit: '42949672960', used: '25000000000', blocked: false}, {file: gf, now});
  assert.equal(burst.blocked, true);
  assert.equal(publicQuota(burst), false);
});

test('carrier_blocked=true cuts off usb0 even when local usage is small, and unblocks after new-month SMS', t => {
  const d = tmpdir(t);
  const qdir = path.join(d, 'quota');
  fs.mkdirSync(qdir, {mode: 0o700});
  const gf = path.join(qdir, 'carrier-guard.json');
  const now = 1800000000;
  const ledger = new QuotaLedger({directory: qdir, mounts, now: () => now});

  // Other shared phone consumed pool down to <= 2.0G
  writeGuard(gf, {
    version: 1, enabled: true, source: 'china-telecom-10001-sms',
    remaining_gb: 1.5, buffer_gb: 2.0, carrier_blocked: true,
    dynamic_limit: '100', updated: now - 30, expires_at: now + 3600,
  });
  const blocked = ledger.account({enabled: true, limit: '42949672960', used: '0'}, {boot, rx: '1000', tx: '2000'});
  assert.equal(blocked.used, '3000');
  assert.equal(blocked.limit, '100');
  assert.equal(blocked.blocked, true);
  assert.equal(publicQuota(blocked), false);

  // New month 10001 SMS confirms healthy pool -> auto-unblocks seamlessly
  writeGuard(gf, {
    version: 1, enabled: true, source: 'china-telecom-10001-sms',
    remaining_gb: 62.9, buffer_gb: 2.0, carrier_blocked: false,
    dynamic_limit: '65000000000', updated: now, expires_at: now + 3600,
  });
  const resumed = ledger.account({enabled: true, limit: '42949672960', used: '0'}, {boot, rx: '1000', tx: '2000'});
  assert.equal(resumed.limit, '42949672960');
  assert.equal(resumed.blocked, false);
  assert.equal(publicQuota(resumed), true);
});
