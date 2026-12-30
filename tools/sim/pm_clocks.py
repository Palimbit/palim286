# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (c) 2026 rtzor (Palimbit)
"""Protected mode clock counts against PRM Appendix B (sim/pm_tb.sv).

Each program is a pm_bench image: the prologue, a set-up, four NOPs (the
queue fills), the instruction measured, then whatever it transfers to. The
count is the number of processor clocks between the retirement of the
instruction before it and its own, as tools/sim/cpi.py measures real mode
(PRM B-6: the instruction already in the queue, zero wait states).

A control transfer retires before the queue is refilled at its target, so
part of its table count falls in the next instruction. Rows with real=True
run the same transfers in real address mode (the real-mode sequences match
the SST 80286 captures); the difference between their table count and
their measured count is the part after the retirement, and a protected-mode
row that retires the same way (after=ROW) is expected at its table count
less that part. A task switch retires at its jump, as a far JMP does.

    python3 tools/sim/pm_clocks.py --work WORK --dut rtl/*.sv [--only NAME]
"""
import argparse
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import iverilog  # noqa: E402
import pm_bench as pb  # noqa: E402

NOP4 = b'\x90' * 4


def far(op, off, sel):
    return bytes([op, off & 0xFF, off >> 8, sel & 0xFF, sel >> 8])


def push(v):
    return bytes([0x68, v & 0xFF, v >> 8])


MDS = bytes.fromhex('8ED8')
# task A as in pm_bench: DS 10h, SS 28h, TR 60h, CS 08h
TA = pb.mov_ax(0x10) + MDS + pb.mov_ax(0x28) + bytes.fromhex('8ED0') + pb.mov_ax(0x60) + bytes.fromhex('0F00D8')
TA += far(0xEA, pb.ip_of(TA) + 5, 0x08)
# level 3 (pm_bench to3): DS 10h, ES 48h, TR 60h, then RETF to 9Bh with SS A3h
LV0 = pb.mov_ax(0x10) + MDS + pb.mov_ax(0x48) + bytes.fromhex('8EC0') + pb.mov_ax(0x60) + bytes.fromhex('0F00D8')


def to3(frame=b''):
    pre = LV0 + push(0xA3) + push(0x1000) + frame + push(0x9B)
    return pre + push(pb.ip_of(pre) + 4) + b'\xCB'


MEM_PTR = {0x20040: [pb.T1 & 0xFF, pb.T1 >> 8, 0x08, 0x00]}


class Row:
    def __init__(self, name, cite, setup, op, clocks, mem=None, real=False, after=None, idt=None, rm=False):
        # real: a real-mode reference row; rm: a checked row run in real mode
        self.name, self.cite, self.setup, self.op, self.clocks = name, cite, setup, op, clocks
        self.mem, self.real, self.after, self.idt, self.rm = mem or {}, real, after, idt, rm


def rows():
    r = []
    a = r.append
    # real address mode: the method against the counts of the real-mode work
    a(Row('real_jmpf', 'B: JMP cd 11', b'', far(0xEA, pb.T1, 0x1000), 11, real=True))
    a(Row('real_callf', 'B: CALL cd 13', b'', far(0x9A, pb.T1, 0x1000), 13, real=True))
    a(Row('real_retf', 'B: RET far 15', push(0x1000) + push(pb.T1), b'\xCB', 15, real=True))
    a(Row('real_iret', 'B: IRET 17', push(0x0002) + push(0x1000) + push(pb.T1), b'\xCF', 17, real=True))
    a(Row('real_mov_ds', 'B: MOV DS,rw 2', pb.mov_ax(0x2000), MDS, 2, real=True))
    a(Row('real_int', 'B: INT db 23', b'', bytes.fromhex('CD40'), 23, real=True))
    # segment register loads
    a(Row('mov_ds_r', 'B: MOV DS,rw pm=17', pb.mov_ax(0x10), MDS, 17))
    a(Row('mov_ds_m', 'B: MOV DS,mw pm=19', b'', bytes.fromhex('8E1E4000'), 19, mem={0x20040: [0x10, 0]}))
    a(Row('pop_ds', 'B: POP DS pm=20', pb.mov_ax(0x10) + b'\x50', b'\x1F', 20))
    a(Row('lds', 'B: LDS pm=21', b'', bytes.fromhex('C5364000'), 21, mem={0x20040: [0, 0, 0x10, 0]}))
    a(Row('lldt_r', 'B: LLDT ew 17', pb.mov_ax(0x58), bytes.fromhex('0F00D0'), 17))
    a(Row('ltr_r', 'B: LTR ew 17', pb.mov_ax(0x60), bytes.fromhex('0F00D8'), 17))
    a(Row('lar_r', 'B: LAR 14', pb.mov_ax(0x10), bytes.fromhex('0F02D8'), 14))
    a(Row('lsl_r', 'B: LSL 14', pb.mov_ax(0x10), bytes.fromhex('0F03D8'), 14))
    a(Row('verr_r', 'B: VERR 14', pb.mov_ax(0x10), bytes.fromhex('0F00E0'), 14))
    a(Row('verw_r', 'B: VERW 14', pb.mov_ax(0x10), bytes.fromhex('0F00E8'), 14))
    a(Row('lldt_m', 'B: LLDT ew mem=19', b'', bytes.fromhex('0F00164000'), 19, mem={0x20040: [0x58, 0]}))
    a(Row('ltr_m', 'B: LTR ew mem=19', b'', bytes.fromhex('0F001E4000'), 19, mem={0x20040: [0x60, 0]}))
    a(Row('lar_m', 'B: LAR mem=16', b'', bytes.fromhex('0F021E4000'), 16, mem={0x20040: [0x10, 0]}))
    a(Row('verw_m', 'B: VERW mem=16', b'', bytes.fromhex('0F002E4000'), 16, mem={0x20040: [0x10, 0]}))
    a(Row('arpl_r', 'B: ARPL ew,rw 10', pb.mov_ax(0x10), bytes.fromhex('63C8'), 10))
    # far transfers at the same level
    a(Row('jmpf', 'B: JMP cd pm=23', b'', far(0xEA, pb.T1, 0x08), 23, after='real_jmpf'))
    a(Row('jmpfm', 'B: JMP ed pm=26', b'', bytes.fromhex('FF2E4000'), 26, mem=MEM_PTR, after='real_jmpf'))
    a(Row('callf', 'B: CALL cd pm=26', b'', far(0x9A, pb.T1, 0x08), 26, after='real_callf'))
    a(Row('callfm', 'B: CALL ed pm=29', b'', bytes.fromhex('FF1E4000'), 29, mem=MEM_PTR, after='real_callf'))
    a(Row('retf', 'B: RET far pm=25', push(0x08) + push(pb.T1), b'\xCB', 25, after='real_retf'))
    a(Row('iret', 'B: IRET pm=31', push(0x0002) + push(0x08) + push(pb.T1), b'\xCF', 31, after='real_iret'))
    a(Row('int', 'B: INT db 40, same privilege', b'', bytes.fromhex('CD40'), 40, after='real_int'))
    a(Row('jmp_gate', 'B: JMP cd 38, call gate', b'', far(0xEA, 0, 0x70), 38, after='real_jmpf'))
    a(Row('call_gate', 'B: CALL cd 41, call gate same privilege', b'', far(0x9A, 0, 0x70), 41, after='real_callf'))
    a(Row('jmpfm_gate', 'B: JMP ed 41, call gate', b'', bytes.fromhex('FF2E4000'), 41,
          mem={0x20040: [0, 0, 0x70, 0]}, after='real_jmpf'))
    a(Row('callfm_gate', 'B: CALL ed 44, call gate same privilege', b'', bytes.fromhex('FF1E4000'), 44,
          mem={0x20040: [0, 0, 0x70, 0]}, after='real_callf'))
    # privilege changes (from level 3)
    a(Row('call_gate_in2', 'B: CALL cd 86+4X, X = 2', to3() + push(0x1111) + push(0x2222),
          far(0x9A, 0, 0xAB), 94, after='real_callf'))
    a(Row('call_gate_in0', 'B: CALL cd 82, no parameters', to3(), far(0x9A, 0, 0xAB), 82,
          mem={pb.GDT + 0xA8 + 4: [0]}, after='real_callf'))
    a(Row('int_in', 'B: INT db 78, more privilege', to3(), bytes.fromhex('CD46'), 78, after='real_int'))
    a(Row('retf_out', 'B: RET 55, lesser privilege', LV0 + push(0xA3) + push(0x1000) + push(0x9B) + push(pb.T1),
          b'\xCB', 55, after='real_retf'))
    a(Row('iret_out', 'B: IRET 55, lesser privilege',
          LV0 + push(0xA3) + push(0x1000) + push(0x0002) + push(0x9B) + push(pb.T1), b'\xCF', 55, after='real_iret'))
    # task switches
    a(Row('jmp_tss', 'B: JMP cd 175, via TSS', TA, far(0xEA, 0, 0xB8), 175, after='real_jmpf'))
    a(Row('jmp_task_gate', 'B: JMP cd 180, task gate', TA, far(0xEA, 0, 0xC0), 180, after='real_jmpf'))
    a(Row('call_tss', 'B: CALL cd 177, via TSS', TA, far(0x9A, 0, 0xB8), 177, after='real_jmpf'))
    a(Row('call_task_gate', 'B: CALL cd 182, task gate', TA, far(0x9A, 0, 0xC0), 182, after='real_jmpf'))
    a(Row('jmpfm_tss', 'B: JMP ed 178, via TSS', TA, bytes.fromhex('FF2E4000'), 178,
          mem={0x30040: [0, 0, 0xB8, 0]}, after='real_jmpf'))
    a(Row('callfm_task_gate', 'B: CALL ed 185, task gate', TA, bytes.fromhex('FF1E4000'), 185,
          mem={0x30040: [0, 0, 0xC0, 0]}, after='real_jmpf'))
    a(Row('int_task_gate', 'B: INT db 167, via task gate', TA, bytes.fromhex('CD47'), 167, after='real_jmpf'))
    # IRET with NT = 1 (POPF sets NT; the back link names the busy TSS 68h
    # loaded as task B's image)
    a(Row('iret_task', 'B: IRET 169, different task', TA + push(0x4002) + b'\x9D', b'\xCF', 169,
          mem={pb.TSS: [0xB8, 0], pb.GDT + 0xB8 + 5: [0x83]}, after='real_jmpf'))
    # LOADALL (spec/loadall.md, LA p.2: 195 clocks); it retires at its jump,
    # as a far JMP does. The image goes on at the HLT after it.
    ip = pb.ENTRY + len(NOP4) + len(pb.LOADALL)
    caches = {'CS': (pb.CODE, 0xFFFF, 0x9B), 'SS': (pb.STK, 0xFFFF, 0x93), 'DS': (0x20000, 0xFFFF, 0x93)}
    a(Row('loadall_real', 'LA p.2: LOADALL 195, real mode', b'', pb.LOADALL, 195, rm=True, after='real_jmpf',
          mem={0x800: pb.la_image(0xFFF0, ip, (0, 0x1000, 0x4000, 0x2000), caches)}))
    a(Row('loadall_pm', 'LA p.2: LOADALL 195, protected mode', b'', pb.LOADALL, 195, after='real_jmpf',
          mem={0x800: pb.la_image(0xFFF1, ip, (0, 0x1000, 0x4000, 0x2000), caches)}))
    return r


def measure(row, vvp, work):
    body = row.setup + NOP4 + row.op + pb.HLT
    c = pb.Case(row.name, row.cite, body, {}, mem=row.mem, idt=row.idt, pe=not (row.real or row.rm))
    st, out = pb.run(c, vvp, work, True)
    ret = [int(l.split()[1]) for l in out.splitlines() if l.startswith('RETIRE ')]
    # retirements: the prologue (5; 7 in real mode, three NOPs for LMSW),
    # the set-up, the NOPs (4), the row
    n = (7 if row.real or row.rm else 5) + count_insns(row.setup) + 4
    if len(ret) <= n:
        return None
    return ret[n] - ret[n - 1]


def count_insns(code):
    # the set-up uses only these forms (length by first byte)
    n, i = 0, 0
    while i < len(code):
        b = code[i]
        if b == 0x0F:
            ln = 3
        elif b in (0xB8, 0x68):
            ln = 3
        elif b in (0xEA, 0x9A):
            ln = 5
        elif b in (0x8E,):
            ln = 2
        elif b in (0x50, 0x9D, 0xCB, 0xCF, 0x90):
            ln = 1
        else:
            raise SystemExit('set-up byte %02X not known' % b)
        i += ln
        n += 1
    return n


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument('--work', required=True)
    ap.add_argument('--dut', nargs='+', required=True)
    ap.add_argument('--only', nargs='*')
    ap.add_argument('--compact', type=int, default=0, help='COMPACT_CPU parameter of the processor')
    ap.add_argument('--ce-div', type=int, default=2, help='fabric clocks per processor clock')
    a = ap.parse_args()
    work = Path(a.work)
    work.mkdir(parents=True, exist_ok=True)
    srcs = [pb.ROOT / 'sim' / 'pm_tb.sv'] + [Path(d) for d in a.dut]
    vvp = work / 'pm_tb.vvp'
    cmd = [iverilog._tool('iverilog'), '-g2012', '-s', 'pm_tb', '-o', str(vvp),
           '-Ppm_tb.COMPACT_CPU=%d' % a.compact, '-Ppm_tb.CE_DIV=%d' % a.ce_div]
    cmd += ['-I' + d for d in dict.fromkeys(str(Path(s).parent) for s in srcs)] + [str(s) for s in srcs]
    r = subprocess.run(cmd, capture_output=True, text=True, env=iverilog.ENV)
    if r.returncode != 0:
        raise SystemExit('iverilog failed:\n' + r.stdout + r.stderr)
    bad = 0
    al = rows()
    rs = [x for x in al if not a.only or x.name in a.only]
    need = {x.after for x in rs if x.after}
    adj = {}
    for x in [y for y in al if y.real and (y in rs or y.name in need)]:
        m = measure(x, vvp, work)
        adj[x.name] = None if m is None else x.clocks - m
        if x not in rs:
            rs.insert(0, x)
    for x in rs:
        m = measure(x, vvp, work)
        part = adj.get(x.after, 0) if x.after else 0
        want = None if part is None else x.clocks - (0 if x.real else part)
        v = 'no-data' if m is None or want is None else 'pass' if x.real or m == want else 'fast' if m < want else 'slow'
        bad += v != 'pass'
        print('%-16s %4s %4s  %-7s (%s%s)' % (x.name, '?' if m is None else m, '?' if want is None else want, v,
                                          x.cite, ', %d after the retirement' % part if x.after else ''))
    print('%d of %d rows at the table count' % (len(rs) - bad, len(rs)))
    return 1 if bad else 0


if __name__ == '__main__':
    sys.exit(main())
