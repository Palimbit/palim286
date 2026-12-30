#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (c) 2026 rtzor (Palimbit)
"""Measure clocks per instruction and compare with PRM Appendix B.

For each selectable row of spec/clocks.json the tool builds a program of
COPIES identical instructions followed by HLT, runs it in sim/cpi_tb.sv and
takes the clocks between successive retired_o pulses of the last copies
(steady state, queue already filled). Register forms use CX/CL as the r/m
operand (DX/DL for a shift by CL, CL = 1) and DX/DL as the reg operand;
memory forms use the direct address [0200h] (no index, even address, so no B-6 adders apply).

Verdicts per row (PRM B-6, PDF 214: the counts assume the instruction is
already in the queue and zero wait states):
  pass         measured == table
  fetch-bound  measured > table and the instruction is longer than the
               table count in bytes (the bus delivers one byte per clock)
  slow         measured > table otherwise: needs a recorded deviation
  captures-differ  measured == the count recorded for the row in the
               "captures" list of spec/clocks_review.json
  fast         measured < table otherwise: always a failure
  no-data      not enough retirements

    cpi.py --work DIR --dut FILE... [--select REGEX] [--align 0 1 2 3]
           [--waits 0] [--plusarg stub_period=2]

Writes WORK/cpi-result.json; exits non-zero on any fast or no-data (a slow
row is reported; the reason of each is kept in the phase records).
Rows the tool cannot build are listed with the reason (control transfers,
protected-mode cases, ENTER, BOUND, HLT, LOCK, WAIT, LMSW, real-mode #6).
"""
import argparse
import json
import re
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import iverilog  # noqa: E402

ROOT = iverilog.ROOT
MAGIC = 0x50323836
CODE_SEG = 0x0100           # CS, base 1000h
DATA_ADDR = 0x0200          # [0200h] in DS = 0
COPIES = 12
SHIFT_PAGES = (298, 305)    # "Clocks-N": +1 per bit shifted (N = 1 here)

SKIP_MNEMONIC = {
    'CALL': 'control transfer', 'JMP': 'control transfer', 'RET': 'control transfer',
    'IRET': 'control transfer', 'INT': 'control transfer', 'INTO': 'control transfer',
    'LOOP': 'control transfer', 'LOOPE': 'control transfer', 'LOOPNE': 'control transfer',
    'LOOPNZ': 'control transfer', 'LOOPZ': 'control transfer', 'JCXZ': 'control transfer',
    'BOUND': 'raises #5 with the bench operands', 'ENTER': 'variable count',
    'HLT': 'ends the program', 'LOCK': 'prefix', 'WAIT': 'needs the 80287 BUSY input',
    'LMSW': 'may enter protected mode', 'ARPL': '#6 in real mode', 'LAR': '#6 in real mode',
    'LSL': '#6 in real mode', 'LLDT': '#6 in real mode', 'LTR': '#6 in real mode',
    'SLDT': '#6 in real mode', 'STR': '#6 in real mode', 'VERR': '#6 in real mode',
    'VERW': '#6 in real mode',
}
PROTECTED_CASE = re.compile(r'(?i)gate|task|privilege|protected')


def load_rows(path=None):
    with open(path or ROOT / 'spec' / 'clocks.json', encoding='utf-8') as f:
        return json.load(f)['rows']


def load_captures(path=None):
    """Rows whose count on the captured processor differs from the table."""
    with open(path or ROOT / 'spec' / 'clocks_review.json', encoding='utf-8') as f:
        caps = json.load(f).get('captures', [])
    return {(c['pdf_page'], c['opcode'], c['form']): c for c in caps}


def mnemonic(row):
    return row['instruction'].split()[0]


def build(row, mem):
    """Instruction bytes and expected clocks, or (None, reason)."""
    m = mnemonic(row)
    if row.get('status') != 'checked':
        return None, 'row not checked against the page image'
    if m.startswith('J') or m in SKIP_MNEMONIC:
        return None, SKIP_MNEMONIC.get(m, 'control transfer')
    if m.startswith('REP'):
        return None, 'repeated string: count depends on CX'
    if PROTECTED_CASE.search(row.get('case', '')):
        return None, 'protected-mode case'
    c = row['clocks']
    key = 'mem' if mem else 'base'
    ops = row['instruction'].split()[1] if ' ' in row['instruction'] else ''
    tokens = row['opcode'].split()
    has_modrm = any(t.startswith('/') for t in tokens)
    memory_only = bool(re.search(r'\b(m|mb|mw|md|ed|xb|xw)\b', ops.replace(',', ' ')))
    if mem and (not has_modrm or 'mem' not in c):
        return None, 'no memory form'
    if not mem and has_modrm and memory_only and 'mem' not in c:
        mem = True          # LEA, LDS, LES, LGDT...: the only form is memory
    count = c.get(key) or c.get('base')
    if count is None or not re.fullmatch(r'\d+', count.split('(')[0]):
        return None, 'count is not a plain number: %r' % count
    expected = int(count.split('(')[0])
    if row['pdf_page'] in SHIFT_PAGES:
        expected += 1
    out = []
    for t in tokens:
        if re.fullmatch(r'[0-9A-F]{2}', t):
            out.append(int(t, 16))
        elif re.fullmatch(r'[0-9A-F]{2}\+r[bw]', t):
            out.append(int(t[:2], 16) + 1)          # CX / CL
        elif t.startswith('/'):
            reg = 2 if t == '/r' else int(t[1])
            if mem:
                out += [0x06 | reg << 3, DATA_ADDR & 0xFF, DATA_ADDR >> 8]
            else:
                # r/m = CX / CL; a shift by CL takes DX / DL so that the
                # count stays 1
                out.append(0xC0 | reg << 3 | (2 if tokens[0] in ('D2', 'D3') else 1))
        elif t == 'db':
            out.append(0x01)
        elif t == 'dw':
            out += [DATA_ADDR & 0xFF, DATA_ADDR >> 8]   # also a valid even address (A0-A3)
        else:
            return None, 'operand %s not supported' % t
    return (bytes(out), expected, mem), None


def record(index, program, ip):
    regs = {'ax': 0, 'bx': 0, 'cx': 1, 'dx': 0, 'cs': CODE_SEG, 'ss': 0, 'ds': 0, 'es': 0,
            'sp': 0x8000, 'bp': 0, 'si': 0x0400, 'di': 0x0600, 'ip': ip, 'flags': 0x0002}
    order = ('ax', 'bx', 'cx', 'dx', 'cs', 'ss', 'ds', 'es', 'sp', 'bp', 'si', 'di', 'ip', 'flags')
    ram = [(DATA_ADDR, 0x01), (DATA_ADDR + 1, 0x00)]
    base = CODE_SEG * 16 + ip
    ram += [(base + i, b) for i, b in enumerate(program)]
    words = [MAGIC, index, len(ram), 0, 0, 0, 0xFFFF, 0xFFFFFFFF, 0, 0]
    words += [regs[n] for n in order] + [0] * 14
    words += [(a & 0xFFFFFF) << 8 | v for a, v in ram]
    return words


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('--work', required=True)
    ap.add_argument('--dut', nargs='+', required=True)
    ap.add_argument('--select', help='regex on "opcode | instruction"')
    ap.add_argument('--align', type=int, nargs='+', default=[0])
    ap.add_argument('--waits', type=int, default=0)
    ap.add_argument('--plusarg', action='append', default=[])
    ap.add_argument('--compact', type=int, default=0, help='COMPACT_CPU parameter of the processor')
    ap.add_argument('--ce-div', type=int, default=2, help='fabric clocks per processor clock')
    ap.add_argument('--clocks', help='clock table (default spec/clocks.json)')
    ap.add_argument('--list', action='store_true', help='only list buildable and skipped rows')
    a = ap.parse_args(argv)
    work = Path(a.work).resolve()
    if ROOT in work.parents or work == ROOT:
        raise SystemExit('--work must be outside the repository')
    work.mkdir(parents=True, exist_ok=True)

    cases, skipped = [], []
    caps = load_captures()
    for i, row in enumerate(load_rows(a.clocks)):
        label = '%s | %s' % (row['opcode'], row['instruction'])
        if a.select and not re.search(a.select, label):
            continue
        for mem in (False, True):
            built, why = build(row, mem)
            if built is None:
                if not mem:
                    skipped.append({'row': i, 'label': label, 'reason': why})
                continue
            program, expected, is_mem = built
            if mem and not is_mem:
                continue
            cases.append({'row': i, 'label': label, 'form': 'mem' if is_mem else 'reg',
                          'bytes': program.hex(), 'expected': expected,
                          'cite': 'PRM %s (PDF %d)' % (row['printed_page'], row['pdf_page'])})
            cap = caps.get((row['pdf_page'], row['opcode'], cases[-1]['form']))
            if cap:
                cases[-1]['captured'] = cap['measured']
            if is_mem:
                break
    if a.list:
        print(json.dumps({'cases': cases, 'skipped': skipped}, indent=1))
        return 0

    runs = []
    for c in cases:
        for al in a.align:
            runs.append((c, al))
    vec = work / 'cpi-vectors.hex'
    with open(vec, 'w', newline='\n') as f:
        f.write('%08X\n' % len(runs))
        for n, (c, al) in enumerate(runs):
            prog = bytes.fromhex(c['bytes']) * COPIES + b'\xF4' + b'\x90' * 8
            for w in record(n, prog, al):
                f.write('%08X\n' % w)
        f.write('FFFFFFFF\n')
    plus = ['vectors=' + vec.as_posix(), 'waits=%d' % a.waits] + a.plusarg
    text = iverilog.compile_and_run([ROOT / 'sim' / 'cpi_tb.sv'] + [Path(d) for d in a.dut],
                                    'cpi_tb', work, plus, log=work / 'cpi.log',
                                    params=['COMPACT_CPU=%d' % a.compact, 'CE_DIV=%d' % a.ce_div])
    retire = {}
    cur = None
    for line in text.splitlines():
        if line.startswith('PROGRAM '):
            cur = int(line.split()[1])
            retire[cur] = []
        elif line.startswith('RETIRE ') and cur is not None:
            retire[cur].append(int(line.split()[1]))
    results = []
    bad = 0
    for n, (c, al) in enumerate(runs):
        t = retire.get(n, [])
        gaps = [b - x for x, b in zip(t, t[1:])][-(COPIES // 2):]
        r = dict(c, align=al, waits=a.waits, gaps=gaps)
        if len(gaps) < 3:
            r['verdict'] = 'no-data'
        else:
            meas = max(set(gaps), key=gaps.count)
            r['measured'] = meas
            length = len(bytes.fromhex(c['bytes']))
            if meas == c['expected']:
                r['verdict'] = 'pass'
            elif meas == c.get('captured'):
                r['verdict'] = 'captures-differ'
            elif meas < c['expected']:
                r['verdict'] = 'fast'
            elif length > c['expected']:
                r['verdict'] = 'fetch-bound'
            else:
                r['verdict'] = 'slow'
        bad += r['verdict'] in ('fast', 'no-data')
        results.append(r)
    summary = {}
    for r in results:
        summary[r['verdict']] = summary.get(r['verdict'], 0) + 1
    with open(work / 'cpi-result.json', 'w', encoding='utf-8', newline='\n') as f:
        json.dump({'summary': summary, 'waits': a.waits, 'results': results, 'skipped': skipped}, f, indent=1)
    print(json.dumps({'cases': len(results), 'skipped_rows': len(skipped), **summary}))
    return 1 if bad else 0


if __name__ == '__main__':
    sys.exit(main())
