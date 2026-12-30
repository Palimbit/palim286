# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (c) 2026 rtzor (Palimbit)
"""Directed processor extension (80287) scenarios (sim/npx_tb.sv).

Each scenario runs a short program, in real mode or after the protected
mode prologue of tools/sim/pm_bench.py (same memory map, GDT and handlers),
with the 80287 port model of sim/npx287_model.sv on 00F8h-00FFh. It checks
registers, memory, the words the model received, the model's protocol
checks and, on the bus trace, every data channel transfer: PEACK# on its
first bus operation only, one memory word (two byte cycles at an odd
address) and one 00FAh word with the same data, no other cycle in
between, LOCK on every cycle of the transfer but the last. Expected values
come from the Intel documents cited with each scenario, never from a run.

    python3 tools/sim/npx_bench.py --work WORK --dut rtl/*.sv [--only NAME] [--trace]
    python3 tools/sim/npx_bench.py --work WORK --dut rtl/*.sv --back-to-back

--back-to-back runs a store followed by another memory ESC without WAIT, for
every operand type, distance, wait state and end of BUSY (see pairs()).
"""
import argparse
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import iverilog  # noqa: E402
import pm_bench as pb  # noqa: E402

ROOT = iverilog.ROOT
CODE, STK, SP0, ENTRY = pb.CODE, pb.STK, pb.SP0, pb.ENTRY
DS_R = 0x20000                     # DS = 2000h in real mode
HLT = b'\xF4'


def mov(reg, v):
    return bytes([0xB8 + reg, v & 0xFF, v >> 8])


AX, CX, DX, BX, SP, BP, SI, DI = range(8)


def m16(op, modrm_reg, off):
    """op [disp16]: ModRM mod 00, r/m 110."""
    return bytes([op, 0x06 | (modrm_reg << 3), off & 0xFF, off >> 8])


FLD64 = lambda off: m16(0xDD, 0, off)       # noqa: E731  FLD qword
FSTP64 = lambda off: m16(0xDD, 3, off)      # noqa: E731  FSTP qword
FSTP80 = lambda off: m16(0xDB, 7, off)      # noqa: E731  FSTP tbyte
FNSTCW = lambda off: m16(0xD9, 7, off)      # noqa: E731
FLDCW = lambda off: m16(0xD9, 5, off)       # noqa: E731
FNSTSWM = lambda off: m16(0xDD, 7, off)     # noqa: E731
FSQRT, FADD1, FADD2 = b'\xD9\xFA', b'\xD8\xC1', b'\xD8\xC2'
FNINIT, FNCLEX, FNSTSW_AX, WAIT = b'\xDB\xE3', b'\xDB\xE2', b'\xDF\xE0', b'\x9B'


def ivt(v, off):
    """real mode vector v -> 1000h:off (the prologue's IDT base 20200h)"""
    return {pb.IDT + 4 * v: [off & 0xFF, off >> 8, 0x00, 0x10]}


def code_at(v, bs):
    return {CODE + pb.handler(v): list(bs)}


def hnd(v):
    """MOV BX, 0B00h + v; HLT"""
    return [0xBB, v, 0x0B, 0xF4]


class Case:
    def __init__(self, name, cite, body, expect, mem=None, idt=None, regs=None, pe=False, plus=(),
                 rx=None, tx=None, checks=(), flags=0x0002):
        self.name, self.cite, self.body, self.expect = name, cite, body, expect
        self.mem, self.idt, self.regs, self.pe = dict(mem or {}), idt, regs or {}, pe
        self.flags, self.dump = flags, []
        self.plus = list(plus)
        self.rx, self.tx, self.checks = rx, tx, checks


def words(bs):
    return [bs[i] | bs[i + 1] << 8 for i in range(0, len(bs), 2)]


def le(ws):
    out = []
    for w in ws:
        out += [w & 0xFF, w >> 8]
    return out


def md(*ds):
    out = {}
    for d in ds:
        out.update(d)
    return out


def rframe(ip):
    """real mode interrupt frame: IP, CS 1000h, below SP0"""
    return {STK + SP0 - 6: ip, STK + SP0 - 4: 0x1000}


def pmhnd(v):
    return {v: pb.gate(pb.handler(v), 0x08, 0x86)}


def cases():
    c = []
    data = [0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88]
    tx4 = [0xA000, 0xA001, 0xA002, 0xA003]
    P = ['npx']

    # ---------------------------------------------------------- absent
    c.append(Case('absent', 'DS 3-64: BUSY and ERROR pulled up; PEREQ never active',
                  FLD64(0x0400) + FNSTSW_AX + WAIT + mov(BX, 1) + HLT,
                  {'BX': 1, 'AX': 0xFFFF}, rx=[], plus=[]))
    # ---------------------------------------------------------- transfers
    c.append(Case('fld_m64', 'HWR 6-4..6-6; DS 3-93: memory read, then I/O write to 00FAh, per word',
                  FLD64(0x0400) + WAIT + mov(BX, 1) + HLT, {'BX': 1},
                  mem={DS_R + 0x400: data}, rx=words(data), plus=P))
    c.append(Case('fld_m64_odd', 'HWR 3-26, 6-5: an odd word is two byte cycles, three per transfer',
                  FLD64(0x0431) + WAIT + mov(BX, 1) + HLT, {'BX': 1},
                  mem={DS_R + 0x431: data}, rx=words(data), plus=P))
    c.append(Case('fstp_m80', 'HWR 6-4..6-6: I/O read of 00FAh, then memory write, per word',
                  FSTP80(0x0410) + WAIT + mov(BX, 1) + HLT,
                  {'BX': 1, 'mem16': {DS_R + 0x410 + 2 * i: 0xA000 + i for i in range(5)}},
                  tx=[0xA000 + i for i in range(5)], plus=P))
    c.append(Case('fstp_m64_odd', 'HWR 3-26, 6-5: odd store, three bus cycles per word',
                  FSTP64(0x0421) + WAIT + mov(BX, 1) + HLT,
                  {'BX': 1, 'mem16': {DS_R + 0x421 + 2 * i: 0xA000 + i for i in range(4)}},
                  tx=tx4, plus=P))
    c.append(Case('fstp_halt', 'HWR 3-23: a halted CPU serves PEREQ',
                  FSTP64(0x0460) + HLT,
                  {'mem16': {DS_R + 0x460 + 2 * i: 0xA000 + i for i in range(4)}},
                  tx=tx4, plus=P + ['npx_reqdly=30']))
    c.append(Case('fstp_slow', 'HWR 6-6: requests only while BUSY; WAIT finds the stored value',
                  FSTP64(0x0480) + WAIT + bytes([0xA1, 0x86, 0x04]) + HLT,
                  {'AX': 0xA003}, tx=tx4, plus=P + ['npx_reqdly=40']))
    # ---------------------------------------------------------- BUSY
    c.append(Case('busy_esc', 'HWR 6-2, 6-4: an ESC waits while BUSY is active',
                  FSQRT + FADD1 + mov(BX, 1) + HLT, {'BX': 1},
                  plus=P + ['npx_exec=300'], checks=('cmd_after_busy',)))
    c.append(Case('busy_wait', 'PRM B-113 WAIT; 2-36 FWAIT 3+5n: WAIT ends once BUSY is inactive',
                  mov(AX, 0x5A5A) + FSQRT + WAIT + bytes([0xA3, 0x50, 0x04]) + HLT,
                  {'mem16': {DS_R + 0x450: 0x5A5A}},
                  plus=P + ['npx_exec=300'], checks=('wait_after_busy',)))
    c.append(Case('fninit_busy', 'PRM 9-11: FNINIT does not wait for BUSY',
                  FSQRT + FNINIT + mov(BX, 1) + HLT, {'BX': 1},
                  plus=P + ['npx_exec=600'], checks=('fninit_during_busy',)))
    # ---------------------------------------------------------- ERROR, #16
    c.append(Case('error_esc', 'PRM B-9 #MF, 5-7: ERROR at the next ESC: #16 at the ESC',
                  FADD1 + FADD2 + mov(BX, 1) + HLT,
                  {'BX': 0x0B10, 'mem16': rframe(ENTRY + 2)},
                  mem=md(ivt(16, pb.handler(16)), code_at(16, hnd(16))),
                  plus=P + ['npx_err=1']))
    c.append(Case('error_wait', 'PRM B-113: WAIT with ERROR active: #16 at the WAIT',
                  FADD1 + WAIT + mov(BX, 1) + HLT,
                  {'BX': 0x0B10, 'mem16': rframe(ENTRY + 2)},
                  mem=md(ivt(16, pb.handler(16)), code_at(16, hnd(16))),
                  plus=P + ['npx_err=1']))
    c.append(Case('error_wait_em', 'PRM 287 part 3-4: with EM set WAIT does not test ERROR',
                  FADD1 + mov(AX, 4) + b'\x0F\x01\xF0' + WAIT + mov(BX, 1) + HLT, {'BX': 1},
                  mem=md(ivt(16, pb.handler(16)), code_at(16, hnd(16))),
                  plus=P + ['npx_err=1', 'npx_exec=4']))
    c.append(Case('error_nowait', 'PRM B-9: FNSTSW and FNCLEX do not test ERROR; FNCLEX clears it',
                  FADD1 + FNSTSW_AX + b'\x89\xC3' + FNCLEX + FADD2 + WAIT + mov(CX, 1) + HLT,
                  {'BX': 0x0081, 'CX': 1},
                  mem=md(ivt(16, pb.handler(16)), code_at(16, hnd(16))),
                  plus=P + ['npx_err=1', 'npx_exec=4']))
    # ---------------------------------------------------------- FNSTSW AX, synchronisation
    c.append(Case('fnstsw_ax', 'PRM 2-17, 2-49: FNSTSW AX writes AX before the next instruction',
                  FNSTSW_AX + b'\x89\xC3' + WAIT + FSTSW_AX_W() + HLT, {'BX': 0x3800, 'AX': 0x3800},
                  plus=P + ['npx_status=3800']))
    # PRM 2-49: the 80287 makes its request before the CPU runs the next
    # instruction. The window here: PEREQ active by the fourth processor clock
    # after the last 00FCh write ends (+npx_reqdly=3); later, the MOV reads first.
    for d in (0, 1, 2, 3):
        c.append(Case('sync_fnstcw_%d' % d, 'PRM 2-49: FNSTCW stores before the CPU uses the location',
                      FNSTCW(0x0440) + bytes([0xA1, 0x40, 0x04]) + HLT, {'AX': 0x037F},
                      plus=P + ['npx_reqdly=%d' % d]))
    c.append(Case('sync_fldcw', 'PRM 2-48: the CPU write is done before the 80287 reads',
                  mov(AX, 0x1234) + bytes([0xA3, 0x42, 0x04]) + FLDCW(0x0442) + FNSTCW(0x0444) + WAIT
                  + bytes([0x8B, 0x16, 0x44, 0x04]) + HLT, {'DX': 0x1234}, rx=[0x1234], plus=P))
    # ---------------------------------------------------------- limits, #13, #9
    c.append(Case('first_word_13', 'PRM 5-7, B-9; 287 DS 3-127: the first word past FFFFh is #13',
                  FLD64(0xFFFF) + mov(BX, 1) + HLT, {'BX': 0x0B0D, 'mem16': rframe(ENTRY)},
                  mem=ivt(13, pb.handler(13)), rx=[], plus=P, checks=('no_cmd',)))
    h9 = list(FNINIT) + hnd(9)
    c.append(Case('overrun_9', 'PRM 9-10, 9-11, C-1: a later word past FFFFh is interrupt 9; FNINIT clears it',
                  FLD64(0xFFFA) + b'\x90' * 40 + mov(BX, 1) + HLT, {'BX': 0x0B09},
                  mem=md(ivt(9, pb.handler(9)), code_at(9, h9), {DS_R + 0xFFFA: data[:6]}),
                  rx=words(data[:6]), plus=P, checks=('frame9',)))
    # ---------------------------------------------------------- interrupts during the wait
    hi = [0x89, 0xE5, 0x8B, 0x4E, 0x00, 0xCF]          # MOV BP,SP; MOV CX,[BP]; IRET
    c.append(Case('intr_wait', 'DS 3-64: the wait for BUSY can be interrupted; WAIT runs again',
                  FSQRT + WAIT + mov(BX, 1) + HLT, {'BX': 1, 'CX': ENTRY + 2},
                  mem=md(ivt(0x20, 0x0900), {CODE + 0x0900: hi}),
                  regs={'AX': 0}, flags=0x0202,
                  plus=P + ['npx_exec=400', 'intr_at=120', 'intr_vec=20'], checks=('inta_while_busy',)))
    # ---------------------------------------------------------- protected mode
    pre = mov(AX, 0x10) + b'\x8E\xD8'
    c.append(Case('pm_fld', 'HWR 6-4: the channel uses the segment base of the operand',
                  pre + FLD64(0x0000) + WAIT + mov(BX, 1) + HLT, {'BX': 1},
                  mem={pb.DATA: data}, rx=words(data), pe=True, plus=P))
    c.append(Case('pm_store_ro_13', 'PRM B-9 #MP: a write to a read-only segment is #13',
                  mov(AX, 0x20) + b'\x8E\xD8' + FSTP64(0x0000) + mov(BX, 1) + HLT,
                  pb.fault(13, 0, ENTRY + 5), pe=True, plus=P, checks=('no_cmd',)))
    c.append(Case('pm_load_ro', 'PRM B-9: reading a read-only segment is allowed',
                  mov(AX, 0x20) + b'\x8E\xD8' + FLD64(0x0000) + WAIT + mov(BX, 1) + HLT, {'BX': 1},
                  mem={pb.DATA: data}, rx=words(data), pe=True, plus=P))
    c.append(Case('pm_limit_13', 'PRM B-9 #MP: a first word over the limit is #13',
                  mov(AX, 0x78) + b'\x8E\xD8' + FLD64(0x000F) + mov(BX, 1) + HLT,
                  pb.fault(13, 0, ENTRY + 5), pe=True, plus=P, checks=('no_cmd',)))
    c.append(Case('pm_overrun_9', 'PRM 9-10, B-9 #MP: a later word over the limit is interrupt 9',
                  mov(AX, 0x78) + b'\x8E\xD8' + FLD64(0x000C) + b'\x90' * 6 + mov(BX, 1) + HLT,
                  {'BX': 0x0B09}, idt=pmhnd(9), mem=md(code_at(9, h9), {pb.DATA + 0xC: data[:4]}),
                  rx=words(data[:4]), pe=True, plus=P))
    c.append(Case('pm_expdown_13', 'PRM 7.4.1; B-9: expand-down, a word at the limit is #13',
                  mov(AX, 0x80) + b'\x8E\xD8' + FLD64(0x07FF) + mov(BX, 1) + HLT,
                  pb.fault(13, 0, ENTRY + 5), pe=True, plus=P, checks=('no_cmd',)))
    c.append(Case('pm_expdown_ok', 'PRM 7.4.1: expand-down, words above the limit',
                  mov(AX, 0x80) + b'\x8E\xD8' + FLD64(0x0800) + WAIT + mov(BX, 1) + HLT, {'BX': 1},
                  mem={pb.STK + 0x800: data}, rx=words(data), pe=True, plus=P))
    c.append(Case('pm_error_16', 'PRM B-9 #MF: #16 through its gate, no error code',
                  FADD1 + FADD2 + mov(BX, 1) + HLT,
                  {'BX': 0x0B10, 'SP': SP0 - 6, 'mem16': {STK + SP0 - 6: ENTRY + 2, STK + SP0 - 4: 0x1000}},
                  idt=pmhnd(16), mem=code_at(16, hnd(16)), pe=True, plus=P + ['npx_err=1']))
    return c


def FSTSW_AX_W():
    """FSTSW AX = WAIT, FNSTSW AX"""
    return WAIT + FNSTSW_AX


# ------------------------------------------------------------------ trace checks
def parse(out):
    st = {'MEM': {}, 'BUS': [], 'NPX': [], 'INTA': [], 'ERR': []}
    for line in out.splitlines():
        t = line.split()
        if not t:
            continue
        if t[0] == 'BUS':
            st['BUS'].append(dict(ce=int(t[1]), kind=int(t[2]), addr=int(t[3], 16), be=int(t[4]),
                                  data=int(t[5], 16), peack=int(t[6]), lock=int(t[7])))
        elif t[0] == 'NPX':
            st['NPX'].append(t[1:])
        elif t[0] == 'NPX_ERR':
            st['ERR'].append(' '.join(t[1:]))
        elif t[0] == 'NPXST':
            st['NPXST'] = t[1:]
        elif t[0] == 'INTA':
            st['INTA'].append(int(t[1]))
        elif t[0] == 'END':
            st['END'] = t[1]
        elif t[0] == 'REGS':
            v = int(t[1], 16)
            for i, n in enumerate(pb.REGN):
                st[n] = (v >> (16 * i)) & 0xFFFF
        elif t[0] == 'SEGS':
            v = int(t[1], 16)
            for i, n in enumerate(pb.SEGN):
                st[n] = (v >> (16 * i)) & 0xFFFF
        elif t[0] == 'IP':
            st['IP'] = int(t[1], 16)
            st['FLAGS'] = int(t[3], 16)
            st['PE'] = int(t[5])
        elif t[0] == 'MEM':
            st['MEM'][int(t[1], 16)] = int(t[2], 16)
    return st


def chan_check(bus, memw=0, iow=0):
    """Every data channel transfer (HWR 3-25, 3-26, 6-5, 6-6, Table 3-5; DS 3-106 note 1)."""
    errs = []
    i = 0
    n = 0
    while i < len(bus):
        b = bus[i]
        if not b['peack']:
            i += 1
            continue
        n += 1
        if b['kind'] == 3 and b['addr'] == 0xFA:            # store: 00FAh read, memory write
            nxt = bus[i + 1] if i + 1 < len(bus) else None
            if nxt is None or nxt['kind'] != 2:
                errs.append('store transfer at %d: no memory write next' % b['ce'])
                i += 1
                continue
            a = nxt['addr']
            seq = bus[i:i + (3 if a & 1 else 2)]
            if a & 1:
                if len(seq) < 3 or seq[2]['kind'] != 2 or seq[2]['addr'] != a + 1:
                    errs.append('store transfer at %d: split write not back to back' % b['ce'])
                    i += 1
                    continue
                got = (seq[1]['data'] >> 8 & 0xFF) | (seq[2]['data'] & 0xFF) << 8
                if seq[1]['be'] != 2 or seq[2]['be'] != 1:
                    errs.append('store transfer at %d: byte enables' % b['ce'])
            else:
                got = seq[1]['data'] if seq[1]['be'] == 3 else None
            if got != b['data']:
                errs.append('store transfer at %d: memory got %s, 00FAh gave %04X' % (b['ce'], got, b['data']))
        elif b['kind'] == 1:                                 # load: memory read, 00FAh write
            a = b['addr']
            seq = bus[i:i + (3 if a & 1 else 2)]
            if a & 1:
                if len(seq) < 3 or seq[1]['kind'] != 1 or seq[1]['addr'] != a + 1:
                    errs.append('load transfer at %d: split read not back to back' % b['ce'])
                    i += 1
                    continue
                val = (b['data'] >> 8 & 0xFF) | (seq[1]['data'] & 0xFF) << 8
            else:
                val = b['data']
            last = seq[-1]
            if len(seq) < 2 or last['kind'] != 4 or last['addr'] != 0xFA or last['data'] != val:
                errs.append('load transfer at %d: no 00FAh write of %04X next' % (b['ce'], val))
        else:
            errs.append('PEACK on a cycle that cannot start a transfer at %d' % b['ce'])
            i += 1
            continue
        if any(s['peack'] for s in seq[1:]):
            errs.append('PEACK past the first operation at %d' % b['ce'])
        if [s['lock'] for s in seq] != [1] * (len(seq) - 1) + [0]:
            errs.append('LOCK %s at %d' % ([s['lock'] for s in seq], b['ce']))
        if any(seq[k + 1]['ce'] - seq[k]['ce'] != 2 + (iow if seq[k + 1]['kind'] in (3, 4) else memw)
               for k in range(len(seq) - 1)):
            errs.append('transfer at %d not back to back' % b['ce'])
        i += len(seq)
    return errs, n


def npx_events(st, kind):
    return [e for e in st['NPX'] if e[0] == kind]


AFTER_BUSY = [14]                   # clocks from BUSY# inactive to the next command


def extra_check(name, st, case):
    errs = []
    bus = st['BUS']
    if name == 'cmd_after_busy':
        offs = [int(e[1]) for e in npx_events(st, 'BUSYOFF')]
        cmds = [int(e[1]) for e in npx_events(st, 'CMD')]
        if len(cmds) < 2 or not offs or cmds[1] < offs[0]:
            errs.append('second command before BUSY went inactive')
        elif cmds[1] - offs[0] > AFTER_BUSY[0]:
            errs.append('second command %d clocks after BUSY went inactive' % (cmds[1] - offs[0]))
    elif name == 'wait_after_busy':
        offs = [int(e[1]) for e in npx_events(st, 'BUSYOFF')]
        w = [b['ce'] for b in bus if b['kind'] == 2 and b['addr'] == DS_R + 0x450]
        if not offs or not w or w[0] < offs[0]:
            errs.append('write after WAIT before BUSY went inactive')
    elif name == 'fninit_during_busy':
        offs = [int(e[1]) for e in npx_events(st, 'BUSYOFF')]
        cmds = [e for e in npx_events(st, 'CMD') if e[2:] == ['db', 'e3']]
        if not cmds or (offs and int(cmds[0][1]) > offs[0]):
            errs.append('FNINIT waited for BUSY')
    elif name == 'no_cmd':
        if npx_events(st, 'CMD'):
            errs.append('a command was sent')
    elif name == 'frame9':
        ip = st['MEM'].get(STK + SP0 - 6, 0) | st['MEM'].get(STK + SP0 - 5, 0) << 8
        if not ENTRY + 4 <= ip <= ENTRY + 44:
            errs.append('interrupt 9 frame IP %04X not after the ESC' % ip)
    elif name == 'inta_while_busy':
        offs = [int(e[1]) for e in npx_events(st, 'BUSYOFF')]
        if not st['INTA'] or not offs or st['INTA'][0] > offs[0]:
            errs.append('no acknowledge during the wait')
    return errs


def run(case, vvp, work, trace, extra=()):
    img = work / ('%s.hex' % case.name)
    pb.image(case, img)
    regs = dict({n: 0 for n in pb.REGN}, SP=SP0)
    regs.update(case.regs)
    lo = 0x20000
    plus = ['+image=' + img.as_posix(),
            '+regs=' + ','.join('%x' % regs[n] for n in pb.REGN),
            '+segs=0,1000,4000,2000', '+ip=0', '+flags=%x' % case.flags,
            '+dump=%x' % lo, '+dumpn=%d' % (0x50000 - lo), '+timeout=6000']
    plus += ['+' + p for p in case.plus]
    plus += ['+' + p for p in extra]
    if trace:
        plus.append('+trace')
    r = subprocess.run([iverilog._tool('vvp'), '-n', str(vvp)] + plus,
                       capture_output=True, text=True, env=iverilog.ENV)
    return parse(r.stdout), r.stdout


def check(case, st):
    errs = pb.check(case, st)
    errs += ['model: ' + e for e in st['ERR']]
    plus = dict(p.split('=') for p in case.plus if '=' in p)
    ce, n = chan_check(st['BUS'], int(plus.get('memw', 0)), int(plus.get('iow', 0)))
    errs += ce
    rx = [int(e[2], 16) for e in npx_events(st, 'RX')]
    tx = [int(e[2], 16) for e in npx_events(st, 'TX')]
    if case.rx is not None and rx != case.rx:
        errs.append('received %s expected %s' % (['%04X' % x for x in rx], ['%04X' % x for x in case.rx]))
    if case.tx is not None and tx != case.tx:
        errs.append('sent %s expected %s' % (['%04X' % x for x in tx], ['%04X' % x for x in case.tx]))
    if n != len(rx) + len(tx):
        errs.append('%d transfers on the bus, %d words at the model' % (n, len(rx) + len(tx)))
    if 'npx' in case.plus and st.get('NPXST', [''] * 4)[1] != '0':
        errs.append('BUSY still active at the end')
    for x in case.checks:
        errs += extra_check(x, st, case)
    return errs


# A store and the memory ESC that follows: opcode and REG of the store, of the
# load, words of the operand.
PAIRS = [('int16', 0xDF, 3, 0xDF, 0, 1), ('int32', 0xDB, 3, 0xDB, 0, 2), ('int64', 0xDF, 7, 0xDF, 5, 4),
         ('real32', 0xD9, 3, 0xD9, 0, 2), ('real64', 0xDD, 3, 0xDD, 0, 4), ('real80', 0xDB, 7, 0xDB, 5, 5),
         ('bcd80', 0xDF, 6, 0xDF, 4, 5), ('cw', 0xD9, 7, 0xD9, 5, 1), ('env', 0xD9, 6, 0xD9, 4, 7),
         ('state', 0xDD, 6, 0xDD, 4, 47)]


def pair_case(p, second_store, plus, name, reps=8, irq=None):
    """reps times: store to S, i NOPs, load from L (or store to L); S and L
    are odd in every other round. The words the 80287 gives and gets, every
    byte of S and L and a byte on each side of them are checked."""
    _, so, sr, lo, lr, n = p
    if n > 7:
        reps = min(reps, 4)
    body, mem, exp, rx, tx = b'', {}, {}, [], []
    at = 0x1000
    val = lambda k: 0x037F if p[0] == 'cw' else 0xA000 + k       # noqa: E731
    expect = {'BX': 1}
    for i in range(reps):
        s = at + (i & 1)
        t = s + 2 * n + 4
        at += 4 * n + 16
        body += m16(so, sr, s) + b'\x90' * i
        tx += [val(k) for k in range(n)]
        for a in range(s - 1, t + 2 * n + 1):
            mem[DS_R + a] = [0x5C]
        for k in range(n):
            exp[s + 2 * k] = val(k)
        exp[s - 1] = 0x5C | (val(0) & 0xFF) << 8
        exp[s + 2 * n - 1] = val(n - 1) >> 8 | 0x5C00
        exp[s + 2 * n] = exp[t - 2] = 0x5C5C
        if second_store:
            body += m16(so, sr, t) + WAIT
            tx += [val(k) for k in range(n)]
            for k in range(n):
                exp[t + 2 * k] = val(k)
        else:
            ws = [0x037F if p[0] == 'cw' else (0x1111 * (i + 1) + k) & 0xFFFF for k in range(n)]
            body += m16(lo, lr, t) + WAIT
            rx += ws
            for k, w in enumerate(ws):
                mem[DS_R + t + 2 * k] = [w & 0xFF]
                mem[DS_R + t + 2 * k + 1] = [w >> 8]
                exp[t + 2 * k] = w
        exp[t + 2 * n - 1] = exp[t + 2 * n - 2] >> 8 | 0x5C00
    expect['mem16'] = {DS_R + a: v for a, v in exp.items()}
    plus = ['npx'] + plus
    flags = 0x0002
    if irq is not None:
        # the handler saves and loads with the 80287 as well
        h = m16(0xDD, 3, 0x0F00) + m16(0xDD, 0, 0x0F20) + WAIT + b'\xCF'
        mem = md(mem, ivt(0x20, 0x0900), {CODE + 0x0900: list(h)}, {DS_R + 0x0F20: [0] * 8})
        plus += ['intr_at=%d' % irq, 'intr_vec=20']
        flags = 0x0202
        rx = tx = None
    return Case(name, 'HWR 6-4: the channel belongs to the ESC that set it up',
                body + mov(BX, 1) + HLT, expect, mem=mem, rx=rx, tx=tx, plus=plus, flags=flags)


def pairs(vvp, work, quick=False):
    """Every PAIRS entry, store then load and store then store, 0 to 7 NOPs
    apart, 0 to 3 I/O and 0, 1 and 3 memory wait states, BUSY ending at every
    clock from the Tc of the last 00FAh read to three clocks after it; then an
    interrupt at every second clock of the first two rounds."""
    todo = []
    for p in PAIRS:
        for second in (False, True):
            for iow in range(4):
                for memw in (0, 1, 3):
                    for early in range(1, iow + 5):
                        todo.append((p, second, ['iow=%d' % iow, 'memw=%d' % memw, 'npx_early=%d' % early], None, 8))
    for p in PAIRS[:7]:
        for iow, early in ((0, 1), (1, 2), (3, 2)):
            for at in range(60, 220, 2):         # after the prologue
                todo.append((p, False, ['iow=%d' % iow, 'npx_early=%d' % early], at, 2))
    if quick:
        todo = todo[::11]
    return [pair_case(p, s, plus, 'pair%05d_%s_%s_%s' % (i, p[0], 'ss' if s else 'sl', '_'.join(plus).replace('=', '') +
                      ('' if at is None else '_irq%d' % at)), reps, at) for i, (p, s, plus, at, reps) in enumerate(todo)]


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument('--work', required=True)
    ap.add_argument('--dut', nargs='+', required=True)
    ap.add_argument('--only', nargs='*')
    ap.add_argument('--compact', type=int, default=0, help='COMPACT_CPU parameter of the processor')
    ap.add_argument('--ce-div', type=int, default=2, help='fabric clocks per processor clock')
    ap.add_argument('--trace', action='store_true')
    ap.add_argument('--hold', type=int, nargs='+', help=pb.HOLD_ARG)
    ap.add_argument('--back-to-back', action='store_true', help='the store and load pairs of pairs()')
    ap.add_argument('--quick', action='store_true', help='with --back-to-back: one pair in eleven')
    ap.add_argument('--jobs', type=int, default=1, help='with --back-to-back: simulations at a time')
    ap.add_argument('--plus', nargs='*', default=[], help='extra plusargs for every scenario, without +')
    a = ap.parse_args()
    work = Path(a.work)
    work.mkdir(parents=True, exist_ok=True)
    srcs = [ROOT / 'sim' / 'npx287_model.sv', ROOT / 'sim' / 'npx_tb.sv'] + [Path(d) for d in a.dut]
    vvp = work / 'npx_tb.vvp'
    pb.compile_tb('npx_tb', srcs, vvp, a.hold, a.compact, a.ce_div)
    if a.back_to_back:
        from concurrent.futures import ThreadPoolExecutor
        cs = pairs(vvp, work, a.quick)

        def one(c):
            errs = check(c, run(c, vvp, work, False)[0])
            (work / (c.name + '.hex')).unlink()
            return c.name, errs
        with ThreadPoolExecutor(a.jobs) as ex:
            failed = [r for r in ex.map(one, cs) if r[1]]
        for name, errs in failed[:20]:
            print('%s FAIL: %s' % (name, '; '.join(errs)[:400]))
        kind = lambda n: n.split('_', 1)[1].split('_iow')[0] + ('_irq' if '_irq' in n else '')  # noqa: E731
        lost = {f[0] for f in failed}
        for k in sorted({kind(c.name) for c in cs}):
            names = [c.name for c in cs if kind(c.name) == k]
            print('%-14s %4d of %4d' % (k, sum(n not in lost for n in names), len(names)))
        print('%d of %d store and load pairs runs pass' % (len(cs) - len(failed), len(cs)))
        return 1 if failed else 0
    bad, stats = 0, []
    cs = [c for c in cases() if not a.only or c.name in a.only]
    for c in cs:
        c.plus += a.plus
        if a.hold:
            def go(plus):
                st, out = run(c, vvp, work, a.trace, plus)
                return check(c, st), out
            # interrupt 9 is taken at whatever instruction runs when the
            # channel meets the limit, so its cycles are not compared
            AFTER_BUSY[0] = 60
            errs, stat = pb.hold_runs(c, a.hold, work, go, split=True, compare='overrun_9' not in c.name)
            stats += stat
        else:
            st, out = run(c, vvp, work, a.trace)
            errs = check(c, st)
        print('%-16s %s  (%s)' % (c.name, 'PASS' if not errs else 'FAIL: ' + '; '.join(errs), c.cite))
        if a.trace and not a.hold:
            print('\n'.join(line for line in out.splitlines() if not line.startswith('MEM')))
        bad += bool(errs)
    print('%d of %d scenarios pass' % (len(cs) - bad, len(cs)))
    if a.hold:
        print(pb.hold_total(stats))
    return 1 if bad else 0


if __name__ == '__main__':
    sys.exit(main())
