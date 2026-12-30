# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (c) 2026 rtzor (Palimbit)
"""Checks that every register of the palim286 processor updates only on
cpu_ce: each always_ff block of the unit files is "if (rst) ... else if (ce)"
(a part marked "fabric clock (SHARE)" belongs to COMPACT_CPU = 2 alone, whose
paths rtl/palim286.sdc lists; it is reported, and what precedes it is checked),
each microcode ROM reads only on cpu_ce ("if (ce) q <= rom[a_n]": an M9K
read port, whose address register has no synchronous reset), and the top level has only the retired counter (on cpu_ce_i), the
interrupt acknowledge sequencer (on cpu_ce_i) and the cpu_ce_i spacing check. Exit code 0 when the check passes."""
import re
import sys
from pathlib import Path

RTL = Path(__file__).resolve().parents[2] / 'rtl'
UNITS = ['palim286_bus.sv', 'palim286_decode.sv', 'palim286_exec.sv']
ROMS = ['palim286_drom.sv']


def blocks(text):
    for m in re.finditer(r'always_ff @\(posedge \w+\) begin\n', text):
        depth, i = 1, m.end()
        for t in re.finditer(r'\bbegin\b|\bend\b', text[i:]):
            depth += 1 if t.group(0) == 'begin' else -1
            if depth == 0:
                yield text[i:i + t.start()]
                break


def main():
    fail = 0
    for name in UNITS:
        text = (RTL / name).read_text(encoding='utf-8')
        for n, b in enumerate(blocks(text)):
            b, share = re.subn(r'// fabric clock \(SHARE\).*', '', b, flags=re.S)
            if share and not b.strip():
                print(f'{name} block {n}: fabric clock, COMPACT_CPU = 2 only')
                continue
            body = re.sub(r'//[^\n]*', '', b).strip()
            # "if (rst) ... else if (ce)"; the reset may include a flush
            # taken on cpu_ce. The first branch after the reset at the start
            # of a line must be the cpu_ce one.
            m = re.match(r'if \(rst( \|\| \(ce && \w+\))?\)', body)
            e = re.search(r'\n\s*(end )?else\b[^\n]*', body)
            ok = bool(m) and bool(e) and re.match(r'\s*(end )?else if \(ce\)', e.group(0)) is not None
            print(f'{name} block {n}: {"ce" if ok else "NOT GATED"}{", then a COMPACT_CPU = 2 part on the fabric clock" if share else ""}')
            fail |= not ok
    for name in ROMS:
        text = (RTL / name).read_text(encoding='utf-8')
        # the second ROM is that of COMPACT_CPU = 2, on the fabric clock
        bs = [re.sub(r'//[^\n]*', '', b).strip() for b in blocks(text) if '// fabric clock (SHARE)' not in b]
        ok = bs == ['if (ce) q <= rom[a_n];']
        print(f'{name}: {"ROM read on ce" if ok else "NOT GATED"}')
        fail |= not ok
    top = (RTL / 'pcs286_palim286.sv').read_text(encoding='utf-8')
    tb = list(blocks(top))
    for b in tb:
        if 'retired_count_o' in b:
            ok = 'cpu_ce_i && retired_o' in b
            print(f'pcs286_palim286 retired counter: {"ce" if ok else "NOT GATED"}')
            fail |= not ok
        elif 'ia_st' in b:
            body = re.sub(r'//[^\n]*', '', b).strip()
            e = re.search(r'\n\s*end else\b[^\n]*', body)
            ok = body.startswith('if (rst || test_load_i)') and e is not None \
                and e.group(0).strip() == 'end else if (cpu_ce_i) begin'
            print(f'pcs286_palim286 interrupt acknowledge: {"ce" if ok else "NOT GATED"}')
            fail |= not ok
        elif 'ce_gap' in b:
            print('pcs286_palim286 cpu_ce_i spacing check: fabric clock (single-cycle)')
        else:
            print('pcs286_palim286: unexpected register block')
            fail = 1
    print('RESULT:', 'FAIL' if fail else 'PASS')
    return 1 if fail else 0


if __name__ == '__main__':
    sys.exit(main())
