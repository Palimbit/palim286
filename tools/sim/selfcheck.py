#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (c) 2026 rtzor (Palimbit)
"""Check the benches themselves, before any CPU exists.

    selfcheck.py --captures DIR --work DIR

Each check runs a bench on a model whose answer is known and expects that
answer: the replay model must pass; its mutants, the empty model and a
mutated clock table must fail. Also runs the MOO reader unit tests and
reads every local capture file once. Writes WORK/selfcheck.json.
"""
import argparse
import copy
import json
import subprocess
import sys
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(HERE.parent / 'sst'))
import iverilog  # noqa: E402
import moo  # noqa: E402

ROOT = iverilog.ROOT
STUB = ROOT / 'sim' / 'stub'


def run(tool, args):
    r = subprocess.run([sys.executable, '-I', str(HERE / tool)] + args, capture_output=True,
                       text=True, env=iverilog.ENV)
    return r.returncode, (r.stdout + r.stderr).strip().splitlines()[-1:]


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument('--captures', required=True)
    ap.add_argument('--work', required=True)
    a = ap.parse_args(argv)
    work = Path(a.work).resolve()
    work.mkdir(parents=True, exist_ok=True)
    checks = []

    def check(name, ok, detail):
        checks.append({'check': name, 'ok': bool(ok), 'detail': detail})
        print('%-34s %s  %s' % (name, 'ok  ' if ok else 'FAIL', detail))

    suite = unittest.defaultTestLoader.loadTestsFromName('test_moo')
    res = unittest.TextTestRunner(verbosity=0, stream=open(work / 'unittest.log', 'w')).run(suite)
    check('moo reader unit tests', res.wasSuccessful(), '%d tests' % res.testsRun)

    files = sorted(Path(a.captures).glob('*.MOO.gz'))
    total = 0
    errors = []
    for f in files:
        try:
            m = moo.MooFile(str(f))
            for t in m.tests():
                total += 1
                if not t['cycles'] or t['cycles'][-1][7] != 4:
                    errors.append('%s/%d: last row is not HALT' % (f.name, t['index']))
        except moo.MooError as e:
            errors.append(str(e))
    check('read every capture file', not errors and files, '%d files, %d tests, %d errors'
          % (len(files), total, len(errors)))

    sst = ['--captures', a.captures, '--forms', '00', 'F6.1', 'A5', 'CF', 'F7.6', '--count', '3']
    rc, out = run('run_sst.py', sst + ['--work', str(work / 'sst-replay'),
                                       '--dut', str(STUB / 'pcs286_palim286_replay.sv')])
    check('sst: replay model passes', rc == 0, out)
    rc, out = run('run_sst.py', sst + ['--work', str(work / 'sst-mutrow'), '--plusarg', 'mutate_row=2',
                                       '--dut', str(STUB / 'pcs286_palim286_replay.sv')])
    check('sst: address mutant fails', rc != 0, out)
    rc, out = run('run_sst.py', sst + ['--work', str(work / 'sst-mutreg'), '--plusarg', 'mutate_reg',
                                       '--dut', str(STUB / 'pcs286_palim286_replay.sv')])
    check('sst: register mutant fails', rc != 0, out)
    rc, out = run('run_sst.py', ['--captures', a.captures, '--forms', '00', '--count', '1',
                                 '--work', str(work / 'sst-empty'), '--plusarg', 'timeout=300',
                                 '--dut', str(STUB / 'pcs286_palim286_empty.sv')])
    check('sst: empty model fails', rc != 0, out)

    sel = ['--select', '^(98|F8|FC|F5|99) ']
    cpi_stub = ['--dut', str(STUB / 'pcs286_palim286_cpi_stub.sv')]
    rc, out = run('cpi.py', sel + cpi_stub + ['--work', str(work / 'cpi-ok'), '--align', '0', '1', '2', '3',
                                              '--plusarg', 'stub_period=2'])
    check('cpi: table-speed model passes', rc == 0, out)
    rc, out = run('cpi.py', sel + cpi_stub + ['--work', str(work / 'cpi-fast'), '--plusarg', 'stub_period=1'])
    check('cpi: faster model fails', rc != 0, out)
    rc, out = run('cpi.py', sel + cpi_stub + ['--work', str(work / 'cpi-slow'), '--plusarg', 'stub_period=3'])
    check('cpi: slower model fails', rc != 0, out)
    with open(ROOT / 'spec' / 'clocks.json', encoding='utf-8') as f:
        table = json.load(f)
    mutant = copy.deepcopy(table)
    for row in mutant['rows']:
        if row['opcode'] == '98':
            row['clocks']['base'] = '3'
    (work / 'clocks-mutant.json').write_text(json.dumps(mutant), encoding='utf-8')
    rc, out = run('cpi.py', ['--select', '^98 '] + cpi_stub + ['--work', str(work / 'cpi-mutant'),
                                                              '--clocks', str(work / 'clocks-mutant.json'),
                                                              '--plusarg', 'stub_period=2'])
    check('cpi: mutated table row fails', rc != 0, out)
    rc, out = run('cpi.py', ['--select', '^98 ', '--dut', str(STUB / 'pcs286_palim286_empty.sv'),
                             '--work', str(work / 'cpi-empty'), '--plusarg', 'timeout=200'])
    check('cpi: empty model fails', rc != 0, out)

    with open(work / 'selfcheck.json', 'w', encoding='utf-8', newline='\n') as f:
        json.dump(checks, f, indent=1)
    bad = [c for c in checks if not c['ok']]
    print('SELFCHECK %s: %d checks, %d failed' % ('PASS' if not bad else 'FAIL', len(checks), len(bad)))
    return 1 if bad else 0


if __name__ == '__main__':
    sys.exit(main())
