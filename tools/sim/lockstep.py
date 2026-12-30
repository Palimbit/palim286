# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (c) 2026 rtzor (Palimbit)
"""Build a CPU that runs two versions of the RTL side by side.

Writes to --out a copy of the reference RTL (--ref-rtl, e.g. from "git
archive COMMIT rtl") and of the RTL under test (--rtl) with their modules
renamed, and a module pcs286_palim286 that drives both with the same inputs.
On every fabric clock out of reset it compares every output that both
versions have; a difference prints LOCKSTEP_DIFF, once per output, and stops
the simulation with an error, so the bench that uses it fails. The outputs
of the module are those of the RTL under test. Every bench runs on it
unchanged: --dut OUT/*.sv. The ports only one version has are listed on
stdout.

    python3 tools/sim/lockstep.py --ref-rtl REF/rtl --rtl rtl --out OUT
"""
import argparse
import re
import sys
from pathlib import Path

UNITS = ['palim286_pkg', 'palim286_drom', 'palim286_srom', 'palim286_bus', 'palim286_decode', 'palim286_exec',
         'pcs286_palim286']
TOP = UNITS[-1]


def ports(text):
    """{name: (direction, range)} of the top module"""
    head = text[text.index('module ' + TOP):]
    head = head[head.index(') (') + 3:]
    head = re.sub(r'//[^\n]*', '', head[:head.index(');')])
    out, d, r = {}, None, ''
    for item in re.split(r',(?![^\[]*\])', head):
        m = re.match(r'\s*(?:(input|output)\s+(?:wire|logic)\s*(\[[^\]]*\])?\s*)?(\w+)\s*$', item)
        if not m:
            raise SystemExit('port not understood: ' + item)
        if m.group(1):
            d, r = m.group(1), m.group(2) or ''
        out[m.group(3)] = (d, r)
    return out


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument('--ref-rtl', required=True)
    ap.add_argument('--rtl', required=True)
    ap.add_argument('--out', required=True)
    a = ap.parse_args()
    out = Path(a.out)
    out.mkdir(parents=True, exist_ok=True)
    pp = []
    for pre, src in (('ref_', a.ref_rtl), ('new_', a.rtl)):
        for u in UNITS:
            t = (Path(src) / (u + '.sv')).read_text(encoding='utf-8')
            if u == TOP:
                pp.append(ports(t))
            t = re.sub(r'\b(palim286_\w+|%s)\b(?!\.)' % TOP, pre + r'\1', t)
            t = re.sub(r'"(palim286_\w+\.(?:svh|mif))"', lambda m: '"' + pre + m.group(1) + '"', t)
            (out / (pre + u + '.sv')).write_text(t, encoding='utf-8', newline='\n')
        for f in list(Path(src).glob('*.svh')) + list(Path(src).glob('*.mif')):
            (out / (pre + f.name)).write_bytes(f.read_bytes())
    ref, new = pp
    for n in sorted(set(ref) ^ set(new)):
        print('only in %s: %s %s' % ('the reference' if n in ref else 'the RTL under test', (ref.get(n) or new[n])[0], n))
    same = [n for n, (d, _) in new.items() if d == 'output' and n in ref]
    o = ['`default_nettype none', '`timescale 1ns/1ps', 'module %s #(' % TOP,
         '  parameter int COMPACT_CPU = 0, CE_RATIO = 4', ') (']
    o.append(',\n'.join('  %s %s %s %s' % (d, 'wire' if d == 'input' else 'logic', r, n)
                        for n, (d, r) in new.items()) + '\n);')
    for n in same:
        o.append('  logic %s r_%s;' % (new[n][1], n))
    for pre, p, inst in (('ref_', ref, 'u_ref'), ('new_', new, 'u_new')):
        o.append('  %s%s #(.COMPACT_CPU(COMPACT_CPU), .CE_RATIO(CE_RATIO)) %s (' % (pre, TOP, inst))
        o.append(',\n'.join('    .%s(%s)' % (n, ('r_' + n if d == 'output' and n in same else n) if inst == 'u_ref'
                                             else n) for n, (d, _) in p.items() if n in new) + '\n  );')
    o.append('  longint compared = 0;\n  always @(negedge clk_i) if (reset_n_i) begin\n    bit diff;\n'
             '    diff = 1\'b0;\n    compared++;')
    for n in same:
        o.append('    if (%s !== r_%s) begin diff = 1\'b1; $display("LOCKSTEP_DIFF %%0t %s %%h reference %%h", '
                 '$time, %s, r_%s); end' % (n, n, n, n, n))
    o.append('    if (diff) $fatal(1, "lockstep");\n  end')
    o.append('  final $display("LOCKSTEP clocks compared %%0d outputs %d", compared);' % len(same))
    o.append('endmodule\n`default_nettype wire\n')
    (out / (TOP + '.sv')).write_text('\n'.join(o), encoding='utf-8', newline='\n')
    print('%d outputs compared: %s' % (len(same), ' '.join(same)))
    return 0


if __name__ == '__main__':
    sys.exit(main())
