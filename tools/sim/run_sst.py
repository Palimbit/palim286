#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (c) 2026 rtzor (Palimbit)
"""Run the SingleStepTests 80286 bench (sim/sst_tb.sv) on a CPU.

    run_sst.py --captures DIR --work DIR --dut FILE... [--forms 00 F6.1 ...]
               [--count N] [--notrace] [--maxfail N] [--hold SEED [--waits N]]

--captures is the v1_real_mode directory (MOO.gz files, metadata.json); the
revocation list is taken from its parent directory when present. Vectors,
the compiled bench and logs go to --work, which must be outside the
repository. --dut lists the CPU sources; their top module is
pcs286_palim286. For the bench self-check use sim/stub/pcs286_palim286_replay.sv
(must pass) or sim/stub/pcs286_palim286_empty.sv (must fail).

--hold runs the tests with HOLD at random (sim/hold_agent.sv): the final state
and the sequence of data cycles are compared, not the clocks, and the hold
checker must find nothing.

Writes WORK/sst-result.json and exits non-zero if any test fails.
"""
import argparse
import json
import os
import re
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(HERE.parent / 'sst'))
import iverilog  # noqa: E402
import sst_vectors  # noqa: E402

ROOT = iverilog.ROOT


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('--captures', required=True)
    ap.add_argument('--work', required=True)
    ap.add_argument('--dut', nargs='+', required=True)
    ap.add_argument('--forms', nargs='*', help='file stems, e.g. 00 F6.1 (default: all)')
    ap.add_argument('--first', type=int, default=0)
    ap.add_argument('--count', type=int, default=20, help='tests per form (0 = all)')
    ap.add_argument('--notrace', action='store_true')
    ap.add_argument('--maxfail', type=int, default=0)
    ap.add_argument('--hold', type=int, help='seed of random HOLD')
    ap.add_argument('--waits', type=int, default=0, help='random wait states with --hold')
    ap.add_argument('--plusarg', action='append', default=[], help='extra plusarg for vvp')
    ap.add_argument('--compact', type=int, default=0, help='COMPACT_CPU parameter of the processor')
    ap.add_argument('--ce-div', type=int, default=2, help='fabric clocks per processor clock')
    a = ap.parse_args(argv)

    work = Path(a.work).resolve()
    work.mkdir(parents=True, exist_ok=True)
    if ROOT in work.parents or work == ROOT:
        raise SystemExit('--work must be outside the repository')
    cap = Path(a.captures)
    files = sorted(cap.glob('*.MOO.gz')) + sorted(cap.glob('*.MOO'))
    if a.forms:
        want = {f.upper() for f in a.forms}
        files = [f for f in files if sst_vectors.form_of(str(f)).upper() in want]
    if not files:
        raise SystemExit('no capture files selected')
    vec = work / 'sst-vectors.hex'
    args = [str(f) for f in files] + ['--output', str(vec), '--index', str(work / 'sst-index.json'),
                                      '--first', str(a.first), '--count', str(a.count)]
    if (cap / 'metadata.json').is_file():
        args += ['--metadata', str(cap / 'metadata.json')]
    if (cap.parent / 'revocation_list.txt').is_file():
        args += ['--revocations', str(cap.parent / 'revocation_list.txt')]
    sst_vectors.main(args)

    plus = ['vectors=' + vec.as_posix()] + a.plusarg
    if a.hold is not None:
        a.notrace = True
        plus += ['seq', 'hold_seed=%d' % a.hold, 'hold_waits=%d' % a.waits]
    if a.notrace:
        plus.append('notrace')
    if a.maxfail:
        plus.append('maxfail=%d' % a.maxfail)
    text = iverilog.compile_and_run([ROOT / 'sim' / 'sst_tb.sv']
                                    + ([ROOT / 'sim' / 'hold_agent.sv'] if a.hold is not None else [])
                                    + [Path(d) for d in a.dut], 'sst_tb', work, plus,
                                    params=['COMPACT_CPU=%d' % a.compact, 'CE_DIV=%d' % a.ce_div],
                                    defines=['HOLD_TEST'] if a.hold is not None else [], log=work / 'sst.log')
    with open(work / 'sst-index.json', encoding='utf-8') as f:
        index = json.load(f)
    results = []
    lines = [l for l in text.splitlines() if l.startswith('TEST ')]
    for entry, line in zip(index, lines):
        entry = dict(entry)
        entry['pass'] = ' PASS ' in line
        entry['line'] = line
        results.append(entry)
    m = re.search(r'SST_SUMMARY tests=(\d+) pass=(\d+) trace_fail=(\d+) state_fail=(\d+) timeouts=(\d+) mode=(\w+)', text)
    if not m:
        raise SystemExit('no summary in bench output; see ' + str(work / 'sst.log'))
    summary = dict(zip(('tests', 'pass', 'trace_fail', 'state_fail', 'timeouts'), map(int, m.groups()[:5])))
    summary['mode'] = m.group(6)
    by_form = {}
    for r in results:
        f = by_form.setdefault(r['form'], {'tests': 0, 'pass': 0})
        f['tests'] += 1
        f['pass'] += r['pass']
    held = True
    if a.hold is not None:
        m = re.search(r'HOLD_SUMMARY fails=(\d+) (.*)', text)
        held = bool(m) and m.group(1) == '0'
        summary['hold'] = m.group(0) if m else 'no summary'
    out = {'summary': summary, 'forms': by_form,
           'failed': [r for r in results if not r['pass']][:200],
           'dut': [Path(d).name for d in a.dut]}
    with open(work / 'sst-result.json', 'w', encoding='utf-8', newline='\n') as f:
        json.dump(out, f, indent=1)
    print(json.dumps(summary))
    return 0 if held and summary['pass'] == summary['tests'] else 1


if __name__ == '__main__':
    sys.exit(main())
