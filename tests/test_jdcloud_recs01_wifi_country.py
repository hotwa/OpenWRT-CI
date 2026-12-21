#!/usr/bin/env python3
"""Execute the RE-SS-01 firstboot country hook against a UCI command fixture."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
HOOK = ROOT / 'files/etc/uci-defaults/99-jdcloud-re-ss-01-wifi-country'

UCI_FIXTURE = '''#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
p = Path(os.environ['UCI_STATE'])
d = json.loads(p.read_text())
log = Path(os.environ['UCI_LOG'])
a = [x for x in sys.argv[1:] if x != '-q']
op = a[0]
if op == 'show':
    if a[1] not in d.get('__configs__', ['wireless']):
        sys.exit(1)
    for k, v in d.items():
        if k.startswith('__'): continue
        if '.' not in k[9:]:
            print(k + '=' + v)
        else:
            print(k + "='" + v + "'")
elif op == 'get':
    if a[1] not in d:
        sys.exit(1)
    print(d[a[1]])
elif op == 'set':
    k, v = a[1].split('=', 1)
    d[k] = v
    p.write_text(json.dumps(d))
    with log.open('a') as f: f.write('set ' + a[1] + '\\n')
elif op == 'commit':
    with log.open('a') as f: f.write('commit ' + a[1] + '\\n')
elif op != 'commit':
    sys.exit(2)
'''

class CountryHookTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.d = Path(self.temp.name)
        self.board = self.d / 'board'
        self.board.write_text('jdcloud,re-ss-01\n')
        self.state = self.d / 'state'
        self.log = self.d / 'log'
        self.bin = self.d / 'bin'
        self.bin.mkdir()
        uci = self.bin / 'uci'
        uci.write_text(UCI_FIXTURE)
        uci.chmod(0o755)
        (self.bin / 'wifi').write_text('#!/bin/sh\nexit 0\n')
        (self.bin / 'wifi').chmod(0o755)
        self.env = {**os.environ,
                    'PATH': str(self.bin) + ':' + os.environ['PATH'],
                    'UCI_STATE': str(self.state),
                    'UCI_LOG': str(self.log),
                    'RECS01_BOARD_FILE': str(self.board)}
    def seed(self, values):
        self.state.write_text(json.dumps(values))
    def run_hook(self):
        return subprocess.run(['sh', str(HOOK)], env=self.env, capture_output=True, text=True)
    def test_aligns_all_radios_and_is_idempotent(self):
        self.seed({
            'wireless.radio0': 'wifi-device',
            'wireless.radio0.country': 'CN',
            'wireless.radio0.channel': '36',
            'wireless.radio1': 'wifi-device',
            'wireless.radio1.channel': '6',
            'wireless.radio2': 'wifi-device',
            'wireless.radio2.country': 'US',
            'wireless.default_radio0': 'wifi-iface',
            'wireless.default_radio0.country': 'CN',
        })
        result = self.run_hook()
        self.assertEqual(result.returncode, 0, result.stderr)
        state = json.loads(self.state.read_text())
        self.assertEqual(state['wireless.radio0.country'], 'US')
        self.assertEqual(state['wireless.radio1.country'], 'US')
        self.assertEqual(state['wireless.radio2.country'], 'US')
        # Only wifi-device sections are touched.
        self.assertEqual(state['wireless.default_radio0.country'], 'CN')
        self.assertEqual(state['wireless.radio0.channel'], '36')
        self.assertEqual(self.log.read_text().splitlines().count('commit wireless'), 1)
        # Second run must not rewrite/commit anything.
        self.log.write_text('')
        result = self.run_hook()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.log.read_text(), '')
    def test_ignores_other_boards_and_retries_without_radios(self):
        self.seed({'wireless.radio0': 'wifi-device', 'wireless.radio0.country': 'CN'})
        self.board.write_text('jdcloud,re-cs-02\n')
        self.assertEqual(self.run_hook().returncode, 0)
        self.assertEqual(json.loads(self.state.read_text())['wireless.radio0.country'], 'CN')
        self.board.write_text('jdcloud,re-ss-01\n')
        self.seed({'wireless.default_radio0': 'wifi-iface'})
        self.assertNotEqual(self.run_hook().returncode, 0)

if __name__ == '__main__':
    unittest.main()
