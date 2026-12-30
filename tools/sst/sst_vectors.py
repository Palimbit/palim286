#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (c) 2026 rtzor (Palimbit)
"""Turn SingleStepTests 80286 MOO captures into vector files for sim/sst_tb.sv.

The vector file is a ``$readmemh`` image of 32-bit words, written outside
the repository (captures and vectors are never committed):

    word 0          number of tests N
    N records:
      0  magic 0x50323836 ('P286')
      1  test index in its MOO file
      2  number of initial RAM entries (I)
      3  number of final RAM entries (F)
      4  number of cycles (C)
      5  mask of final registers present (bit order of REG16)
      6  mask of defined flags (metadata "flags-mask")
      7  exception number, or 0xFFFFFFFF
      8  address of the flags word pushed by the exception
      9  first 24 bits of the SHA-1 test hash (for the log)
      10..23  initial registers, REG16 order
      24..37  final registers, REG16 order (0 when absent)
      I words: address << 8 | byte
      F words: address << 8 | byte
      C x 3 words: address; data; pins | t << 4 | status << 8 | mem << 12 | io << 16
    word 0xFFFFFFFF  end marker

Revoked tests (revocation_list.txt) are left out and counted.
"""
import argparse
import json
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import moo  # noqa: E402

MAGIC = 0x50323836


def form_of(path):
    base = os.path.basename(path)
    for suffix in ('.gz', '.MOO', '.moo'):
        if base.endswith(suffix):
            base = base[:-len(suffix)]
    return base


def record(t, fmask):
    init = t['initial']['regs']
    fin = t['final']['regs']
    present = 0
    for bit, name in enumerate(moo.REG16):
        if name in fin:
            present |= 1 << bit
    exc = t['exception']
    words = [MAGIC, t['index'], len(t['initial']['ram']), len(t['final']['ram']),
             len(t['cycles']), present, fmask,
             exc['number'] if exc else 0xFFFFFFFF,
             exc['flag_address'] if exc else 0,
             int(t['hash'][:6], 16) if t['hash'] else 0]
    words += [init[n] for n in moo.REG16]
    words += [fin.get(n, 0) for n in moo.REG16]
    words += [(a & 0xFFFFFF) << 8 | v for a, v in t['initial']['ram']]
    words += [(a & 0xFFFFFF) << 8 | v for a, v in t['final']['ram']]
    for c in t['cycles']:
        d = moo.decode_cycle(c)
        pins = c[0] & 0xF
        tstate = c[8] & 0x3
        words += [d['addr'] & 0xFFFFFF, d['data'],
                  pins | tstate << 4 | (d['status'] & 0xF) << 8 | (d['mem'] & 7) << 12 | (d['io'] & 7) << 16]
    return words


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('moo', nargs='+', help='MOO or MOO.gz files')
    ap.add_argument('--metadata', help='metadata.json of the test set (flag masks)')
    ap.add_argument('--revocations', help='revocation_list.txt')
    ap.add_argument('--first', type=int, default=0, help='first test of each file')
    ap.add_argument('--count', type=int, default=0, help='tests per file (0 = all)')
    ap.add_argument('--output', required=True, help='vector file (.hex)')
    ap.add_argument('--index', help='JSON list of the tests written, for the log')
    a = ap.parse_args(argv)
    meta = {}
    if a.metadata:
        with open(a.metadata, encoding='utf-8') as f:
            meta = json.load(f)
    revoked = moo.load_revocations(a.revocations) if a.revocations else set()
    out = []
    index = []
    skipped = 0
    for path in a.moo:
        m = moo.MooFile(path)
        form = form_of(path)
        fmask = moo.flags_mask(meta, form)
        last = len(m) if a.count == 0 else min(len(m), a.first + a.count)
        for i in range(a.first, last):
            t = m.test(i)
            if t['hash'] in revoked:
                skipped += 1
                continue
            out.append(record(t, fmask))
            index.append({'form': form, 'index': t['index'], 'name': t['name'], 'hash': t['hash']})
    with open(a.output, 'w', newline='\n') as f:
        f.write('%08X\n' % len(out))
        for words in out:
            for w in words:
                f.write('%08X\n' % (w & 0xFFFFFFFF))
        f.write('FFFFFFFF\n')
    if a.index:
        with open(a.index, 'w', encoding='utf-8', newline='\n') as f:
            json.dump(index, f, indent=0)
    print('%d tests written, %d revoked skipped, %d words'
          % (len(out), skipped, 2 + sum(len(w) for w in out)))
    return 0


if __name__ == '__main__':
    sys.exit(main())
