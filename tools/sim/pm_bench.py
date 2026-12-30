# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (c) 2026 rtzor (Palimbit)
"""Directed protected mode scenarios (sim/pm_tb.sv).

Each scenario enters protected mode (LGDT, LIDT, LMSW with PE set, a short
jump), runs a short body and halts, then checks registers, segment
selectors, flags and memory against the rule of the 80286 Programmer's
Reference Manual (210498) it cites. The expected values are written from
the manual, never from a run.

    python3 tools/sim/pm_bench.py --work WORK --dut rtl/*.sv [--only NAME] [--trace]

Memory map of every scenario (linear):
  10000h  code, CS = 1000h in real mode (base 10000h), later selector 08h;
          task code at 10D00h (B), 10D20h (B, ends with IRET), 10D40h (D)
  10800h  handlers: vector v at 10800h + 10h * v: MOV BX, 0B00h + v; HLT
  20000h  LGDT operand (GDT 20100h), 20008h LIDT operand (IDT 20200h),
          LDT 20600h, TSS 20700h (A), 20740h (B), 20780h (C), 207C0h (D)
  30000h  data segment of selector 10h; 40000h stack, SS = 4000h, SP = 1000h
  00800h  LOADALL image; 110000h extended memory (the bench has 2 MB)
"""
import argparse
import re
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import iverilog  # noqa: E402

ROOT = iverilog.ROOT
CODE, GDT, IDT, DATA, STK = 0x10000, 0x20100, 0x20200, 0x30000, 0x40000
SP0 = 0x1000
LDT, TSS = 0x20600, 0x20700
STK3 = 0x48000                      # level 3 stack (selector A3h)
SP_0 = 0x0F00                       # level 0 stack pointer in the TSS (SS0 = 28h)
T1 = 0x0E00                         # far jump target: MOV BX, 0E00h; HLT
CG3 = 0x0A00                        # call gate A8h (DPL 3, two words) to 08h:0A00h
TSSB, TSSC, TSSD = 0x20740, 0x20780, 0x207C0
T2, T3, T4 = 0x0D00, 0x0D20, 0x0D40     # task B code, task B code ending with IRET, task D code
SP_B, SP_D = 0x0E00, 0x0D00


def desc(base, limit, ar):
    """Segment descriptor (PRM figure 6-5 / 7.4): limit, base 23-0, access byte."""
    return [limit & 0xFF, limit >> 8, base & 0xFF, (base >> 8) & 0xFF, (base >> 16) & 0xFF, ar, 0, 0]


def gate(off, sel, ar, wc=0):
    """Gate (PRM 7.5.1, 9.2): offset, selector, word count, access byte."""
    return [off & 0xFF, off >> 8, sel & 0xFF, sel >> 8, wc, ar, 0, 0]


# GDT entries (selector = 8 * index)
GDT_ENTRIES = [
    [0] * 8,                        # 00 null
    desc(CODE, 0xFFFF, 0x9B),       # 08 code, readable, accessed
    desc(DATA, 0xFFFF, 0x92),       # 10 data, writable, not accessed
    desc(DATA, 0xFFFF, 0x12),       # 18 data, not present
    desc(DATA, 0xFFFF, 0x90),       # 20 data, read only
    desc(STK, 0xFFFF, 0x92),        # 28 stack data
    desc(CODE, 0xFFFF, 0x98),       # 30 code, execute only
    desc(DATA, 0xFFFF, 0x92),       # 38 data, DPL 0 (selector 3Bh: RPL 3)
    desc(DATA, 0xFFFF, 0x82),       # 40 system descriptor (LDT)
    desc(DATA + 0x100, 0xFFFF, 0xF2),   # 48 data DPL 3
    desc(CODE, 0xFFFF, 0x9F),       # 50 conforming readable code, DPL 0
    desc(LDT, 0x000F, 0x82),        # 58 LDT, two entries
    desc(TSS, 0x002B, 0x81),        # 60 available TSS
    desc(TSS, 0x002B, 0x83),        # 68 busy TSS
    gate(0x1234, 0x08, 0x84),       # 70 call gate
    desc(DATA, 0x000F, 0x92),       # 78 data, limit 000Fh
    desc(STK, 0x07FF, 0x96),        # 80 data, expand-down, limit 07FFh
    desc(STK, 0x0FFF, 0x92),        # 88 stack, limit 0FFFh
    desc(CODE, 0x0FFF, 0x9B),       # 90 code, limit 0FFFh
    desc(CODE, 0xFFFF, 0xFB),       # 98 code DPL 3 (selector 9Bh)
    desc(STK3, 0xFFFF, 0xF2),       # A0 stack DPL 3 (selector A3h)
    gate(CG3, 0x08, 0xE4, 2),       # A8 call gate DPL 3 to level 0, two words
    desc(CODE, 0xFFFF, 0x1B),       # B0 code, not present
    desc(TSSB, 0x002B, 0x81),       # B8 TSS B, available
    gate(0, 0xBB, 0x85),            # C0 task gate to TSS B (selector RPL ignored)
    desc(TSSC, 0x0029, 0x81),       # C8 TSS C, limit 41: too small
    desc(TSSB, 0x002B, 0x01),       # D0 TSS, not present
    gate(0, 0x0C, 0x85),            # D8 task gate naming an LDT selector
    desc(TSSD, 0x002B, 0x81),       # E0 TSS D, available
    gate(0, 0x68, 0x85),            # E8 task gate to the busy TSS 68h
]
LDT_ENTRIES = [
    desc(DATA, 0xFFFF, 0x92),       # 04 data
    desc(DATA, 0xFFFF, 0x12),       # 0C data, not present
]
GDT_LIMIT = 8 * len(GDT_ENTRIES) - 1
PAST = GDT_LIMIT + 1                # first selector past the GDT limit


def handler(v):
    return 0x0800 + 0x10 * v


def idt_entries(over=None):
    g = {v: gate(handler(v), 0x08, 0x86) for v in (8, 11, 12, 13)}
    g[0x40] = gate(handler(0x40), 0x08, 0x86)       # interrupt gate
    g[0x41] = gate(handler(0x41), 0x08, 0x87)       # trap gate
    g[0x42] = gate(handler(0x42), 0x08, 0x06)       # interrupt gate, not present
    g[0x43] = gate(handler(0x43), 0x08, 0x84)       # call gate type: not for INT
    g[0x44] = gate(handler(0x44), 0x18, 0x86)       # gate to a data segment
    g[0x45] = gate(0x1000, 0x90, 0x86)              # offset past its code limit
    g[0x46] = gate(handler(0x46), 0x08, 0xE6)       # interrupt gate DPL 3 to level 0
    g[10] = gate(handler(10), 0x08, 0x86)
    g[0x47] = gate(0, 0xB8, 0x85)                   # task gate to TSS B
    g.update(over or {})
    return g


IDT_LIMIT = 0x48 * 8 - 1


def tss_image(ip, fl, regs, segs, ldt=0):
    # TSS words 7-21 (PRM figure 8-1): IP, FLAGS, AX-DI, ES, CS, SS, DS, LDT
    ws = [ip, fl] + list(regs) + list(segs) + [ldt]
    out = []
    for w in ws:
        out += [w & 0xFF, w >> 8]
    return out


B_REGS = [0x1111, 0x2222, 0x3333, 0x4444, SP_B, 0x5555, 0x6666, 0x7777]
B_SEGS = [0x0000, 0x0008, 0x0028, 0x0010]   # ES, CS, SS, DS

PROLOGUE = bytes.fromhex(
    '0F011600 00'     # LGDT [0000]   (DS = 2000h)
    '0F011E08 00'     # LIDT [0008]
    'B80100'          # MOV AX, 1
    '0F01F0'          # LMSW AX
    'EB00')           # JMP $+2
ENTRY = len(PROLOGUE)
# the same length without setting PE (LMSW and the jump become NOPs and a jump)
PROLOGUE_REAL = PROLOGUE[:-5] + bytes.fromhex('909090EB00')


def la_cache(base, limit, ar):
    """LOADALL cache entry (LA p.3): base 23-0, access byte, limit."""
    return [base & 0xFF, (base >> 8) & 0xFF, base >> 16, ar, limit & 0xFF, limit >> 8]


LA_REGS = ['DI', 'SI', 'BP', 'SP', 'BX', 'DX', 'CX', 'AX']     # 826h-835h
LA_CACHES = ['ES', 'CS', 'SS', 'DS', 'GDTR', 'LDT', 'IDTR', 'TSS']   # 836h-865h


def la_image(msw, ip, sels, caches, regs=None, flags=0x0002, tr=0, ldt=0):
    """The 102 bytes LOADALL reads at 000800h (LA p.2). sels: ES, CS, SS,
    DS selectors; caches: name -> (base, limit, access byte), the GDTR and
    IDTR by default as the prologue loads them."""
    out = [0] * 0x66

    def w(off, v):
        out[off], out[off + 1] = v & 0xFF, v >> 8
    w(0x06, msw)
    w(0x16, tr)
    w(0x18, flags)
    w(0x1A, ip)
    w(0x1C, ldt)
    for off, s in zip((0x24, 0x22, 0x20, 0x1E), sels):
        w(off, s)
    r = dict({n: 0 for n in LA_REGS}, SP=SP0)
    r.update(regs or {})
    for i, n in enumerate(LA_REGS):
        w(0x26 + 2 * i, r[n])
    cs = {'GDTR': (GDT, GDT_LIMIT, 0), 'IDTR': (IDT, IDT_LIMIT, 0), 'LDT': (0, 0, 0), 'TSS': (0, 0, 0)}
    cs.update(caches)
    for i, n in enumerate(LA_CACHES):
        out[0x36 + 6 * i:0x3C + 6 * i] = la_cache(*cs.get(n, (0, 0, 0)))
    return out


LOADALL = b'\x0F\x05'


def mov_ax(v):
    return bytes([0xB8, v & 0xFF, v >> 8])


HLT = b'\xF4'


class Case:
    def __init__(self, name, cite, body, expect, mem=None, idt=None, regs=None, flags=0x0002,
                 dump=None, pe=True):
        self.pe = pe
        self.name, self.cite, self.body, self.expect = name, cite, body, expect
        self.mem, self.idt, self.regs, self.flags = mem or {}, idt, regs or {}, flags
        self.dump = dump or []


def fault(vec, code, ip_fault, extra=None):
    """Expected state after a fault delivered through the interrupt gate of vec
    (PRM 9.2, 9.3): handler BX, CS 08h, FLAGS, CS, IP and the error code on
    the stack."""
    e = {'BX': 0x0B00 + vec, 'CS': 0x0008, 'SP': SP0 - 8,
         'mem16': {STK + SP0 - 8: code, STK + SP0 - 6: ip_fault, STK + SP0 - 4: 0x1000}}
    e.update(extra or {})
    return e


def ip_of(body_prefix):
    return ENTRY + len(body_prefix)


def cases():
    c = []
    pre = mov_ax(0x10)
    c.append(Case('mov_ds_data', 'PRM 8-73 MOV; 7.4 accessed bit; 7.4.1',
                  pre + b'\x8E\xD8' + b'\xA1\x00\x00' + HLT,
                  {'AX': 0xBEEF, 'DS': 0x0010, 'mem8': {GDT + 0x10 + 5: 0x93}},
                  mem={DATA: [0xEF, 0xBE]}))
    c.append(Case('mov_ds_null', 'PRM 8-73 MOV: a null selector loads DS without a fault',
                  mov_ax(0x0003) + b'\x8E\xD8' + HLT, {'DS': 0x0003, 'BX': 0}))
    for name, sel, sreg, vec, code, cite in [
            ('mov_ds_not_present', 0x18, 0xD8, 11, 0x18, 'PRM 8-73: not present, #NP(selector)'),
            ('mov_ss_read_only', 0x20, 0xD0, 13, 0x20, 'PRM 8-73: SS needs a writable data segment'),
            ('mov_ss_null', 0x00, 0xD0, 13, 0x00, 'PRM 8-73: SS null, #GP(0)'),
            ('mov_ss_not_present', 0x18, 0xD0, 12, 0x18, 'PRM 8-73: SS not present, #SS(selector)'),
            ('mov_ds_exec_only', 0x30, 0xD8, 13, 0x30, 'PRM table 7-2: execute-only code not in DS'),
            ('mov_ds_rpl', 0x3B, 0xD8, 13, 0x38, 'PRM 8-73: RPL must be <= DPL'),
            ('mov_ds_limit', PAST, 0xD8, 13, PAST, 'PRM 8-73: index within the table limit'),
            ('mov_ds_system', 0x40, 0xD8, 13, 0x40, 'PRM 8-73: data or readable code only'),
            ('mov_ds_ldt', 0x0C, 0xD8, 13, 0x0C, 'PRM 8-73: TI = 1 with no LDT loaded'),
            ('mov_ss_rpl', 0x2B, 0xD0, 13, 0x28, 'PRM 8-73: SS RPL must equal CPL')]:
        body = mov_ax(sel) + bytes([0x8E, sreg]) + HLT
        c.append(Case(name, cite, body, fault(vec, code, ip_of(mov_ax(sel)))))
    c.append(Case('mov_ds_conforming', 'PRM 8-73: conforming readable code, no DPL check',
                  mov_ax(0x53) + b'\x8E\xD8' + HLT, {'DS': 0x0053, 'BX': 0}))
    c.append(Case('mov_ds_dpl3', 'PRM 7.4.1: data DPL 3 is accessible at CPL 0',
                  mov_ax(0x48) + b'\x8E\xD8' + b'\xA1\x00\x00' + HLT,
                  {'DS': 0x0048, 'AX': 0x1234}, mem={DATA + 0x100: [0x34, 0x12]}))
    c.append(Case('mov_ss_stack', 'PRM 8-73: SS load; push goes to the new base',
                  mov_ax(0x28) + b'\x8E\xD0' + mov_ax(0x5AA5) + b'\x50' + HLT,
                  {'SS': 0x0028, 'SP': SP0 - 2, 'mem16': {STK + SP0 - 2: 0x5AA5}, 'mem8': {GDT + 0x28 + 5: 0x93}}))
    # POP DS: the selector is popped; a fault leaves SP as it was
    pb = mov_ax(0x18) + b'\x50'
    c.append(Case('pop_ds_not_present', 'PRM 8-73 / POP: #NP(selector), SP unchanged (restartable)',
                  pb + b'\x1F' + HLT,
                  {'BX': 0x0B0B, 'CS': 0x0008, 'SP': SP0 - 10,
                   'mem16': {STK + SP0 - 10: 0x18, STK + SP0 - 8: ip_of(pb), STK + SP0 - 6: 0x1000,
                             STK + SP0 - 2: 0x18}}))
    c.append(Case('pop_ds', 'PRM POP: DS loaded from the stack',
                  mov_ax(0x10) + b'\x50' + b'\x1F' + HLT, {'DS': 0x0010, 'SP': SP0}))
    # LDS SI, [0020h]; LES DI, [0024h]
    c.append(Case('lds', 'PRM LDS: pointer with selector 10h',
                  b'\xC5\x36\x20\x00' + HLT, {'SI': 0x1234, 'DS': 0x0010},
                  mem={0x20020: [0x34, 0x12, 0x10, 0x00]}))
    c.append(Case('les_not_present', 'PRM LES: #NP(selector), DI unchanged',
                  b'\xC4\x3E\x24\x00' + HLT, fault(11, 0x18, ENTRY, {'DI': 0x7777, 'ES': 0}),
                  mem={0x20024: [0x34, 0x12, 0x18, 0x00]}, regs={'DI': 0x7777}))
    # software interrupts through gates
    c.append(Case('int_gate', 'PRM 9.2: interrupt gate, no error code, IF cleared',
                  b'\xFB\xCD\x40' + HLT,
                  {'BX': 0x0B40, 'CS': 0x0008, 'SP': SP0 - 6, 'IF': 0,
                   'mem16': {STK + SP0 - 6: ENTRY + 3, STK + SP0 - 4: 0x1000}}))
    c.append(Case('trap_gate', 'PRM 9.2: trap gate leaves IF',
                  b'\xFB\xCD\x41' + HLT, {'BX': 0x0B41, 'CS': 0x0008, 'SP': SP0 - 6, 'IF': 1}))
    c.append(Case('int_gate_not_present', 'PRM 9.3 / INT: gate not present, #NP(vector*8+2)',
                  b'\xCD\x42' + HLT, fault(11, 0x42 * 8 + 2, ENTRY)))
    c.append(Case('int_gate_type', 'PRM INT: not an interrupt, trap or task gate, #GP(vector*8+2)',
                  b'\xCD\x43' + HLT, fault(13, 0x43 * 8 + 2, ENTRY)))
    c.append(Case('int_gate_target', 'PRM INT: gate selector must be a code segment, #GP(selector)',
                  b'\xCD\x44' + HLT, fault(13, 0x18, ENTRY)))
    c.append(Case('int_idt_limit', 'PRM INT: vector past the IDT limit, #GP(vector*8+2)',
                  b'\xCD\x50' + HLT, fault(13, 0x50 * 8 + 2, ENTRY)))
    # a fault while delivering an exception: double fault
    c.append(Case('double_fault', 'PRM 9.3 interrupt 8: #NP while delivering #GP',
                  mov_ax(0) + b'\x8E\xD0' + HLT, fault(8, 0, ip_of(mov_ax(0))),
                  idt={13: gate(handler(13), 0x08, 0x06)}))
    c.append(Case('shutdown', 'PRM 9.3 interrupt 8: a fault while delivering #8 shuts down',
                  mov_ax(0) + b'\x8E\xD0' + HLT, {'END': 'shutdown'},
                  idt={13: gate(handler(13), 0x08, 0x06), 8: gate(handler(8), 0x08, 0x06)}))
    # LDTR and TR (PRM 8-66 LLDT, 8-72 LTR, SLDT, STR)
    lldt = mov_ax(0x58) + bytes.fromhex('0F00D0')
    mds = bytes.fromhex('8ED8')
    c.append(Case('lldt_ds', 'PRM LLDT, SLDT: DS from the LDT',
                  lldt + mov_ax(0x04) + mds + bytes.fromhex('A10000') + bytes.fromhex('0F00C3') + HLT,
                  {'AX': 0xBEEF, 'DS': 0x0004, 'BX': 0x0058, 'mem8': {LDT + 5: 0x93}},
                  mem={DATA: [0xEF, 0xBE]}))
    c.append(Case('lldt_ldt_limit', 'PRM 8-73: index past the LDT limit, #GP(selector)',
                  lldt + mov_ax(0x14) + mds + HLT, fault(13, 0x14, ip_of(lldt + mov_ax(0x14)))))
    c.append(Case('ldt_not_present', 'PRM 8-73: LDT entry not present, #NP(selector)',
                  lldt + mov_ax(0x0C) + mds + HLT, fault(11, 0x0C, ip_of(lldt + mov_ax(0x0C)))))
    c.append(Case('lldt_not_ldt', 'PRM LLDT: not an LDT descriptor, #GP(selector)',
                  mov_ax(0x10) + bytes.fromhex('0F00D0') + HLT, fault(13, 0x10, ip_of(mov_ax(0x10)))))
    c.append(Case('lldt_ti', 'PRM LLDT: the selector must point into the GDT',
                  mov_ax(0x5C) + bytes.fromhex('0F00D0') + HLT, fault(13, 0x5C, ip_of(mov_ax(0x5C)))))
    nl = lldt + mov_ax(0) + bytes.fromhex('0F00D0') + mov_ax(0x04)
    c.append(Case('lldt_null', 'PRM LLDT: a null selector marks the LDT invalid',
                  nl + mds + HLT, fault(13, 0x04, ip_of(nl))))
    c.append(Case('lldt_mem', 'PRM LLDT, SLDT: memory operands',
                  bytes.fromhex('0F00164000') + bytes.fromhex('0F00064200') + HLT,
                  {'mem16': {0x20042: 0x0058}}, mem={0x20040: [0x58, 0x00]}))
    c.append(Case('ltr', 'PRM LTR, STR: the TSS is marked busy',
                  mov_ax(0x60) + bytes.fromhex('0F00D8') + bytes.fromhex('0F00C9') + HLT,
                  {'CX': 0x0060, 'mem8': {GDT + 0x60 + 5: 0x83}}))
    c.append(Case('ltr_busy', 'PRM LTR: a busy TSS, #GP(selector)',
                  mov_ax(0x68) + bytes.fromhex('0F00D8') + HLT, fault(13, 0x68, ip_of(mov_ax(0x68)))))
    c.append(Case('ltr_null', 'PRM LTR: the null descriptor is not a TSS, #GP(0)',
                  mov_ax(0x00) + bytes.fromhex('0F00D8') + HLT, fault(13, 0x00, ip_of(mov_ax(0x00)))))
    c.append(Case('sldt_real', 'PRM SLDT: interrupt 6 in real address mode',
                  bytes.fromhex('0F00C3') + HLT, {'BX': 0x0B06, 'CS': 0x1000, 'SP': SP0 - 6}, pe=False))
    # LAR, LSL, VERR, VERW (PRM 8-60, 8-70, 8-110, 11.3); ZF set before, BX
    # 5555h: a test that fails leaves BX and clears ZF
    def zt(name, cite, sel, op, zf, bx=0x5555):
        c.append(Case(name, cite, mov_ax(sel) + op + HLT, {'ZF': zf, 'BX': bx},
                      regs={'BX': 0x5555}, flags=0x0042))
    lar, lsl = bytes.fromhex('0F02D8'), bytes.fromhex('0F03D8')       # LAR/LSL BX, AX
    verr, verw = bytes.fromhex('0F00E0'), bytes.fromhex('0F00E8')     # VERR/VERW AX
    zt('lar_data', 'PRM LAR: access byte in the high byte, ZF = 1; no accessed bit', 0x10, lar, 1, 0x9200)
    zt('lar_rpl', 'PRM LAR: DPL < RPL, ZF = 0', 0x3B, lar, 0)
    zt('lar_conforming', 'PRM 11.3: conforming code at any RPL', 0x53, lar, 1, 0x9F00)
    zt('lar_tss', 'PRM 11.3: LAR reads a TSS descriptor', 0x60, lar, 1, 0x8100)
    zt('lar_gate', 'PRM LAR: a call gate descriptor', 0x70, lar, 1, 0x8400)
    zt('lar_limit', 'PRM LAR: index past the table limit, ZF = 0, no fault', PAST, lar, 0)
    zt('lar_null', 'PRM LAR: the null selector names no descriptor', 0x00, lar, 0)
    zt('lsl_data', 'PRM LSL: limit of a data segment', 0x10, lsl, 1, 0xFFFF)
    zt('lsl_ldt', 'PRM 11.3: LSL reads the limit of an LDT', 0x58, lsl, 1, 0x000F)
    zt('lsl_gate', 'PRM 11.3: no limit for a gate, ZF = 0', 0x70, lsl, 0)
    zt('lsl_rpl', 'PRM LSL: DPL < RPL, ZF = 0', 0x3B, lsl, 0)
    zt('verr_code', 'PRM VERR: readable code', 0x08, verr, 1, 0x5555)
    zt('verr_exec_only', 'PRM VERR: execute-only code is not readable', 0x30, verr, 0)
    zt('verr_ldt', 'PRM VERR: a system descriptor is not a segment', 0x58, verr, 0)
    zt('verw_data', 'PRM VERW: writable data', 0x10, verw, 1, 0x5555)
    zt('verw_read_only', 'PRM VERW: read-only data', 0x20, verw, 0)
    zt('verw_code', 'PRM 11.3.1: code is never writable', 0x08, verw, 0)
    zt('verw_rpl', 'PRM VERW: DPL < RPL, ZF = 0', 0x3B, verw, 0)
    c.append(Case('verr_mem', 'PRM VERR: selector in memory',
                  bytes.fromhex('0F00264000') + HLT, {'ZF': 1}, mem={0x20040: [0x10, 0x00]}))
    c.append(Case('lar_mem', 'PRM LAR: selector in memory',
                  bytes.fromhex('0F021E4000') + HLT, {'ZF': 1, 'BX': 0x9B00}, mem={0x20040: [0x08, 0x00]}))
    c.append(Case('lar_real', 'PRM LAR: interrupt 6 in real address mode',
                  lar + HLT, {'BX': 0x0B06, 'CS': 0x1000, 'SP': SP0 - 6}, pe=False))
    # ARPL (PRM 8-21)
    c.append(Case('arpl_raise', 'PRM ARPL: RPL raised to the second operand, ZF = 1',
                  mov_ax(0x10) + bytes.fromhex('63C8') + HLT, {'AX': 0x0013, 'ZF': 1}, regs={'CX': 3}))
    c.append(Case('arpl_keep', 'PRM ARPL: RPL not lower, unchanged, ZF = 0',
                  mov_ax(0x12) + bytes.fromhex('63C8') + HLT, {'AX': 0x0012, 'ZF': 0},
                  regs={'CX': 1}, flags=0x0042))
    c.append(Case('arpl_mem', 'PRM ARPL: memory operand',
                  bytes.fromhex('630E4000') + HLT, {'ZF': 1, 'mem16': {0x20040: 0x0012}},
                  regs={'CX': 2}, mem={0x20040: [0x11, 0x00]}))
    c.append(Case('arpl_real', 'PRM ARPL: interrupt 6 in real address mode',
                  bytes.fromhex('63C8') + HLT, {'BX': 0x0B06, 'CS': 0x1000, 'SP': SP0 - 6}, pe=False))
    # segment limit and type checks (PRM 7.4.1, 7.4.2, 9.6.6, 9.6.7)
    def gp(name, cite, pre, op, vec=13, regs=None, extra=None, mem=None):
        c.append(Case(name, cite, pre + op + HLT, fault(vec, 0, ip_of(pre), extra),
                      regs=regs, mem=mem))
    ds78 = mov_ax(0x78) + mds
    c.append(Case('limit_ok', 'PRM 7.4.1: offsets 0 to the limit',
                  ds78 + bytes.fromhex('A10E00') + HLT, {'AX': 0x2211},
                  mem={DATA + 0x0E: [0x11, 0x22]}))
    gp('limit_word', 'PRM 7.4.1: a word whose second byte is past the limit, #GP(0)',
       ds78, bytes.fromhex('A10F00'))
    gp('limit_ffff', 'PRM 9.6.7: a word at offset FFFFh, #GP(0)',
       b'', bytes.fromhex('A1FFFF'))
    gp('null_ds_use', 'PRM 9.6.7: an access through a null DS, #GP(0)',
       mov_ax(0) + mds, bytes.fromhex('A10000'))
    gp('null_es_use', 'PRM 9.6.7: an access through a null ES, #GP(0)',
       mov_ax(0) + bytes.fromhex('8EC0'), bytes.fromhex('26A10000'))
    gp('write_read_only', 'PRM 9.6.7: a write to read-only data, #GP(0)',
       mov_ax(0x20) + mds, bytes.fromhex('A30000'))
    gp('write_code', 'PRM 7.4.2: code is never writable, #GP(0)',
       b'', bytes.fromhex('2EA30000'))
    gp('rmw_read_only', 'PRM 9.6: ADD to read-only data faults at the write',
       mov_ax(0x20) + mds, bytes.fromhex('010E0000'),
       extra={'mem16': {DATA: 0x0005, STK + SP0 - 8: 0, STK + SP0 - 6: ip_of(mov_ax(0x20) + mds),
                        STK + SP0 - 4: 0x1000}},
       mem={DATA: [0x05, 0x00]})
    gp('stos_limit', 'PRM 7.4.1: STOSW past the ES limit, DI unchanged',
       mov_ax(0x78) + bytes.fromhex('8EC0'), bytes.fromhex('AB'),
       regs={'DI': 0x000F}, extra={'DI': 0x000F})
    ed = mov_ax(0x80) + mds
    c.append(Case('expand_down_ok', 'PRM 11.2.2: expand-down offsets above the limit',
                  ed + bytes.fromhex('A10008') + HLT, {'AX': 0x4433}, mem={STK + 0x800: [0x33, 0x44]}))
    gp('expand_down_low', 'PRM 11.2.2: expand-down offset at the limit, #GP(0)',
       ed, bytes.fromhex('A1FF07'))
    gp('expand_down_ffff', 'PRM 11.2.2: expand-down word at FFFFh, #GP(0)',
       ed, bytes.fromhex('A1FFFF'))
    ss88 = mov_ax(0x88) + bytes.fromhex('8ED0')
    gp('ss_limit_bp', 'PRM 9.6.6: [BP] past the SS limit, #SS(0)',
       ss88, bytes.fromhex('8B4600'), vec=12, regs={'BP': 0x0FFF}, extra={'SS': 0x0088})
    gp('pop_limit', 'PRM 9.6.6: POP past the SS limit, #SS(0), SP unchanged',
       ss88 + bytes.fromhex('5058'), bytes.fromhex('58'), vec=12, extra={'SS': 0x0088})
    c.append(Case('push_limit_shutdown', 'PRM 9.6.2, 9.6.6: PUSH past the SS limit; its #SS cannot push',
                  ss88 + bytes.fromhex('BC0210') + bytes.fromhex('50') + HLT,
                  {'END': 'shutdown', 'SP': 0x1002}))
    c.append(Case('int_frame', 'PRM INT: the 6-byte frame is checked before the first push',
                  mov_ax(0x80) + bytes.fromhex('8ED0') + bytes.fromhex('BC0408') + bytes.fromhex('CD40') + HLT,
                  {'END': 'shutdown', 'SP': 0x0804, 'mem16': {STK + 0x802: 0}}))
    c.append(Case('gate_offset', 'PRM INT: the gate offset past the code limit, #GP(0)',
                  bytes.fromhex('CD45') + HLT, fault(13, 0, ENTRY)))
    # far JMP, CALL, RET, IRET (PRM 8-23 CALL, 8-56 JMP, 8-94 RET, 8-51 IRET)
    def far(op, off, sel):
        return bytes([op, off & 0xFF, off >> 8, sel & 0xFF, sel >> 8])

    def push(v):
        return bytes([0x68, v & 0xFF, v >> 8])
    c.append(Case('jmpf_code', 'PRM JMP: far jump to a code segment, its descriptor in the CS cache',
                  far(0xEA, T1, 0x08) + HLT, {'CS': 0x08, 'BX': T1}))
    c.append(Case('jmpf_conforming', 'PRM JMP: conforming code at DPL <= CPL; RPL of CS = CPL',
                  far(0xEA, T1, 0x53) + HLT, {'CS': 0x50, 'BX': T1}))
    for name, sel, vec, code, cite in [
            ('jmpf_null', 0x00, 13, 0x00, 'PRM JMP: null selector, #GP(0)'),
            ('jmpf_data', 0x10, 13, 0x10, 'PRM JMP: not code or a gate, #GP(selector)'),
            ('jmpf_not_present', 0xB0, 11, 0xB0, 'PRM JMP: code not present, #NP(selector)'),
            ('jmpf_dpl', 0x9B, 13, 0x98, 'PRM JMP: non-conforming DPL must equal CPL'),
            ('jmpf_past', PAST, 13, PAST, 'PRM JMP: index past the table limit')]:
        c.append(Case(name, cite, far(0xEA, T1, sel) + HLT, fault(vec, code, ENTRY)))
    c.append(Case('jmpf_limit', 'PRM JMP: IP past the code limit, #GP(0)',
                  far(0xEA, 0x2000, 0x90) + HLT, fault(13, 0, ENTRY)))
    c.append(Case('jmpf_gate', 'PRM JMP: through a call gate at the same level',
                  far(0xEA, 0, 0x70) + HLT, {'CS': 0x08, 'BX': 0x1234, 'SP': SP0}))
    c.append(Case('callf_code', 'PRM CALL: far call, CS and IP pushed',
                  far(0x9A, T1, 0x08) + HLT,
                  {'CS': 0x08, 'BX': T1, 'SP': SP0 - 4,
                   'mem16': {STK + SP0 - 2: 0x1000, STK + SP0 - 4: ENTRY + 5}}))
    c.append(Case('callf_stack', 'PRM CALL: no room for the return address, #SS(0) before any push',
                  mov_ax(0x80) + bytes.fromhex('8ED0') + bytes.fromhex('BC0208') + far(0x9A, T1, 0x08) + HLT,
                  {'END': 'shutdown', 'SP': 0x0802, 'mem16': {STK + 0x800: 0}}))
    c.append(Case('callfm', 'PRM CALL: far pointer in memory',
                  bytes.fromhex('FF1E4000') + HLT,
                  {'CS': 0x08, 'BX': T1, 'SP': SP0 - 4, 'mem16': {STK + SP0 - 2: 0x1000, STK + SP0 - 4: ENTRY + 4}},
                  mem={0x20040: [T1 & 0xFF, T1 >> 8, 0x08, 0x00]}))
    c.append(Case('jmpfm', 'PRM JMP: far pointer in memory',
                  bytes.fromhex('FF2E4000') + HLT, {'CS': 0x08, 'BX': T1, 'SP': SP0},
                  mem={0x20040: [T1 & 0xFF, T1 >> 8, 0x08, 0x00]}))
    c.append(Case('retf_same', 'PRM RET: far return to the same level',
                  push(0x08) + push(T1) + b'\xCB' + HLT, {'CS': 0x08, 'BX': T1, 'SP': SP0}))
    c.append(Case('retf_not_present', 'PRM RET: return CS not present, #NP(selector), SP unchanged',
                  push(0xB0) + push(T1) + b'\xCB' + HLT,
                  {'BX': 0x0B0B, 'CS': 0x08, 'SP': SP0 - 12,
                   'mem16': {STK + SP0 - 12: 0xB0, STK + SP0 - 10: ip_of(push(0xB0) + push(T1)),
                             STK + SP0 - 8: 0x1000, STK + SP0 - 2: 0xB0}}))
    c.append(Case('iret_same', 'PRM IRET: return to the same level, FLAGS from the stack',
                  push(0x3202) + push(0x08) + push(T1) + b'\xCF' + HLT,
                  {'CS': 0x08, 'BX': T1, 'SP': SP0, 'FLAGS': 0x3202}))
    c.append(Case('popf_nt', 'PRM 10.1: NT and IOPL are written by POPF at CPL 0',
                  push(0x7002) + bytes.fromhex('9D9C59') + HLT, {'CX': 0x7002}))
    # level 3: RET to an outer level from a frame built at level 0, then
    # INT 46h (gate DPL 3) back to level 0 on the stack of the TSS
    lv0 = mov_ax(0x10) + mds + mov_ax(0x48) + bytes.fromhex('8EC0') + mov_ax(0x60) + bytes.fromhex('0F00D8')

    def to3(frame, tail, op=b'\xCB', extra=b''):
        # frame: pushes before CS:IP; tail: code run at level 3
        pre = lv0 + frame + push(0x9B)
        l3 = ip_of(pre) + 3 + len(op) + len(extra)
        return pre + push(l3) + op + extra, l3, tail

    def int46_frame(ip, sp3, fl=0x0002, extra=None):
        e = {'BX': 0x0B46, 'CS': 0x08, 'SS': 0x28, 'SP': SP_0 - 10, 'DS': 0, 'ES': 0x48,
             'mem16': {STK + SP_0 - 10: ip, STK + SP_0 - 8: 0x9B, STK + SP_0 - 6: fl,
                       STK + SP_0 - 4: sp3, STK + SP_0 - 2: 0xA3}}
        e.update(extra or {})
        return e
    body, l3, _ = to3(push(0xA3) + push(0x1000), b'')
    c.append(Case('retf_outer', 'PRM RET: to level 3, SS:SP from the stack, DS nulled; INT to level 0',
                  body + bytes.fromhex('CD46') + HLT, int46_frame(l3 + 2, 0x1000)))
    body, l3, _ = to3(push(0xA3) + push(0x1000) + push(0x5555) + push(0x6666), b'', op=b'\xCA\x04\x00')
    c.append(Case('retf_outer_imm', 'PRM RET n: to level 3, n bytes of parameters released',
                  body + bytes.fromhex('CD46') + HLT, int46_frame(l3 + 2, 0x1000)))
    body, l3, _ = to3(push(0xA3) + push(0x1000) + push(0x0202), b'', op=b'\xCF')
    c.append(Case('iret_outer', 'PRM IRET: to level 3 with IF; the interrupt gate clears it',
                  body + bytes.fromhex('CD46') + HLT, int46_frame(l3 + 2, 0x1000, 0x0202, {'IF': 0})))
    # a call gate to level 0 with two parameters
    body, l3, _ = to3(push(0xA3) + push(0x1000), b'')
    cg = push(0x1111) + push(0x2222) + far(0x9A, 0, 0xAB)
    c.append(Case('callgate_inner', 'PRM CALL: call gate to level 0, stack from the TSS, two words copied',
                  body + cg + HLT,
                  {'BX': CG3, 'CS': 0x08, 'SS': 0x28, 'SP': SP_0 - 12,
                   'mem16': {STK + SP_0 - 2: 0xA3, STK + SP_0 - 4: 0x0FFC, STK + SP_0 - 6: 0x1111,
                             STK + SP_0 - 8: 0x2222, STK + SP_0 - 10: 0x9B, STK + SP_0 - 12: l3 + len(cg)}}))
    c.append(Case('callgate_ts', 'PRM CALL: SS0 in the TSS not writable, #TS(SS selector)',
                  body + cg + HLT,
                  {'END': 'shutdown', 'mem16': {STK3 + 0x0FF4: 0x0020, STK3 + 0x0FF6: l3 + 6,
                                                STK3 + 0x0FF8: 0x9B}},
                  mem={TSS + 4: [0x20, 0x00]}, idt={10: gate(handler(10), 0x50, 0x86)}))
    # faults at level 3 go to level 0 with an error code
    def f3(name, cite, tail, vec, code, at=0, sp3=0x1000):
        # at: offset of the faulting instruction in tail; sp3: SP at the fault
        body, l3, _ = to3(push(0xA3) + push(0x1000), b'')
        c.append(Case(name, cite, body + tail + HLT,
                      {'BX': 0x0B00 + vec, 'CS': 0x08, 'SS': 0x28, 'SP': SP_0 - 12,
                       'mem16': {STK + SP_0 - 12: code, STK + SP_0 - 10: l3 + at, STK + SP_0 - 8: 0x9B,
                                 STK + SP_0 - 4: sp3, STK + SP_0 - 2: 0xA3}}))
    f3('null_ds_level3', 'PRM RET: DS nulled at level 3, its use #GP(0)', bytes.fromhex('A10000'), 13, 0)
    f3('cli_level3', 'PRM 10.1: CLI at CPL > IOPL, #GP(0)', b'\xFA', 13, 0)
    f3('hlt_level3', 'PRM HLT: privileged, #GP(0) at CPL 3', b'\xF4', 13, 0)
    f3('int_dpl_level3', 'PRM INT: gate DPL < CPL, #GP(vector*8+2)', bytes.fromhex('CD40'), 13, 0x40 * 8 + 2)
    f3('retf_inner', 'PRM RET: return RPL < CPL, #GP(selector), SP unchanged',
       push(0x08) + push(T1) + b'\xCB', 13, 0x08, at=6, sp3=0x0FFC)
    f3('jmp_gate_inner', 'PRM JMP: a call gate to a more privileged level, #GP(CS selector)',
       far(0xEA, 0, 0xAB), 13, 0x08)
    f3('loadall_level3', 'LA p.1: LOADALL at CPL > 0, #GP(0)', LOADALL, 13, 0)
    # task switch (PRM 8.3-8.5, tables 8-1, 8-2; SWITCH_TASKS B-12, B-13).
    # Task A: CS 08h, SS 28h, DS 10h, TR 60h. Task B starts at T2 (STR CX;
    # PUSHF; POP DX; SMSW SI; HLT) or T3 (the same, then IRET).
    ta = mov_ax(0x10) + mds + mov_ax(0x28) + bytes.fromhex('8ED0') + mov_ax(0x60) + bytes.fromhex('0F00D8')
    ta += far(0xEA, ip_of(ta) + 5, 0x08)

    def saved(base, ip, fl, regs, segs):
        return {base + 14 + 2 * i: w for i, w in enumerate([ip, fl] + list(regs) + list(segs))}
    a_regs = [0x60, 0, 0, 0, SP0, 0, 0, 0]
    a_segs = [0, 0x08, 0x28, 0x10]

    def in_b(nt, extra=None, sp=SP_B):
        e = {'AX': 0x1111, 'BX': 0x4444, 'CX': 0x00B8, 'DX': 0x0002 | (nt << 14), 'SP': sp,
             'BP': 0x5555, 'SI': 0xFFF9, 'DI': 0x7777, 'CS': 0x08, 'SS': 0x28, 'DS': 0x10, 'ES': 0}
        e.update(extra or {})
        return e
    m = saved(TSS, ip_of(ta) + 5, 0x0002, a_regs, a_segs) | {TSSB: 0}
    c.append(Case('jmp_tss', 'PRM JMP, 8.3: TSS B loaded, old state saved, busy bits, NT cleared, MSW.TS',
                  ta + far(0xEA, 0, 0xB8) + HLT,
                  in_b(0, {'mem16': m, 'mem8': {GDT + 0xB8 + 5: 0x83, GDT + 0x60 + 5: 0x81}})))
    # the RPL of the gate's TSS selector (BBh) is ignored; TR keeps the
    # selector as written (as LTR does)
    c.append(Case('jmp_task_gate', 'PRM 8.5: JMP through a task gate, the same switch',
                  ta + far(0xEA, 0x1234, 0xC0) + HLT,
                  in_b(0, {'CX': 0x00BB, 'mem16': m, 'mem8': {GDT + 0xB8 + 5: 0x83, GDT + 0x60 + 5: 0x81}})))
    # CALL, INT: nested (link, NT); the IRET of task B returns to task A
    t3 = {TSSB + 14: [T3 & 0xFF, T3 >> 8]}
    back = {'AX': 0x60, 'CX': 0, 'DX': 0, 'SP': SP0, 'CS': 0x08, 'SS': 0x28, 'DS': 0x10, 'FLAGS': 0x0002}

    def nested(ret):
        mb = saved(TSSB, T3 + 9, 0x0002, [0x1111, 0x00B8, 0x4002, 0x4444, SP_B, 0x5555, 0xFFF9, 0x7777],
                   B_SEGS)
        mb.update({TSSB: 0x60, TSS + 14: ret})
        return dict(back, **{'mem16': mb, 'mem8': {GDT + 0xB8 + 5: 0x81, GDT + 0x60 + 5: 0x83}})
    c.append(Case('call_tss_iret', 'PRM CALL, IRET, table 8-2: nested task, back link, IRET returns',
                  ta + far(0x9A, 0, 0xB8) + HLT, nested(ip_of(ta) + 5), mem=t3))
    c.append(Case('int_task_gate', 'PRM 9.5: INT through a task gate; IRET returns to task A',
                  ta + bytes.fromhex('CD47') + HLT, nested(ip_of(ta) + 2), mem=t3))
    c.append(Case('exc_task_gate', 'PRM 9.5, INT: #GP through a task gate, error code on the new stack',
                  ta + mov_ax(0x3B) + mds + HLT,
                  in_b(1, {'mem16': saved(TSS, ip_of(ta + mov_ax(0x3B)), 0x0002, [0x3B] + a_regs[1:], a_segs)
                           | {TSSB: 0x60, STK + SP_B - 2: 0x0038}}, sp=SP_B - 2),
                  idt={13: gate(0, 0xB8, 0x85)}))

    def f0(vec, code, ip, cs=0x08):
        return {'BX': 0x0B00 + vec, 'CS': 0x08, 'SP': SP0 - 8,
                'mem16': {STK + SP0 - 8: code, STK + SP0 - 6: ip, STK + SP0 - 4: cs}}
    for name, sel, vec, code, cite in [
            ('jmp_tss_busy', 0x68, 13, 0x68, 'PRM JMP: a busy TSS, #GP(TSS)'),
            ('jmp_tss_rpl', 0xBB, 13, 0xB8, 'PRM JMP: TSS DPL < RPL, #GP(TSS)'),
            ('jmp_tss_not_present', 0xD0, 11, 0xD0, 'PRM JMP: TSS not present, #NP(TSS)'),
            ('task_gate_rpl', 0xC3, 13, 0xC0, 'PRM 8.5: task gate DPL < RPL, #GP(gate)'),
            ('task_gate_ldt', 0xD8, 13, 0x0C, 'PRM JMP: the TSS selector of a gate must be global, #GP(TSS)'),
            ('task_gate_busy', 0xE8, 13, 0x68, 'PRM JMP: task gate to a busy TSS, #GP(TSS)')]:
        c.append(Case(name, cite, ta + far(0xEA, 0, sel) + HLT, f0(vec, code, ip_of(ta))))
    nl = ta[:-11] + far(0xEA, ip_of(ta[:-11]) + 5, 0x08)      # task A without LTR
    c.append(Case('old_tss_limit', 'PRM B-12: the current TSS limit below 41, #TS(new TSS); new TSS busy',
                  nl + far(0xEA, 0, 0xB8) + HLT,
                  dict(f0(10, 0xB8, ip_of(nl)), **{'mem8': {GDT + 0xB8 + 5: 0x83}})))
    ir = ta + push(0x4002) + b'\x9D'
    c.append(Case('iret_nt_not_busy', 'PRM IRET: the back link names an available TSS, #TS(TSS)',
                  ir + b'\xCF' + HLT, f0(10, 0xB8, ip_of(ir)), mem={TSS: [0xB8, 0x00]}))
    c.append(Case('tss_limit_new', 'PRM 8.2.1, B-12: new TSS limit below 43, #TS(TSS) after TR is loaded',
                  ta + far(0xEA, 0, 0xC8) + HLT,
                  dict(f0(10, 0xC8, ip_of(ta) + 5), **{'mem8': {GDT + 0xC8 + 5: 0x83, GDT + 0x60 + 5: 0x81}})))
    # faults of the new task: its CS:IP, on its stack
    def fb(vec, code, ip, cs, fl=0x0002):
        return {'BX': 0x0B00 + vec, 'CS': 0x08, 'SS': 0x28, 'SP': SP_B - 8,
                'mem16': {STK + SP_B - 8: code, STK + SP_B - 6: ip, STK + SP_B - 4: cs, STK + SP_B - 2: fl}}

    def bseg(i, v):
        return {TSSB + 34 + 2 * i: [v & 0xFF, v >> 8]}
    c.append(Case('ts_cs_not_present', 'PRM B-13: CS of the new task not present, #NP(CS) in the new task',
                  ta + far(0xEA, 0, 0xB8) + HLT, fb(11, 0xB0, T2, 0xB0), mem=bseg(1, 0xB0)))
    c.append(Case('ts_ds_system', 'PRM B-13: DS of the new task not data, #TS(DS) in the new task',
                  ta + far(0xEA, 0, 0xB8) + HLT, fb(10, 0x40, T2, 0x08), mem=bseg(3, 0x40)))
    c.append(Case('ts_ip_limit', 'PRM JMP: IP of the new task past its CS limit, #GP(0)',
                  ta + far(0xEA, 0, 0xB8) + HLT, fb(13, 0, 0x2000, 0x90),
                  mem=bseg(1, 0x90) | {TSSB + 14: [0x00, 0x20]}))
    # #TS before SS is valid goes through a task gate to task D (STR CX;
    # POP DX; HLT): the error code on D's stack, B saved at its first IP
    def in_d(code, mb):
        return {'CX': 0xE0, 'DX': code, 'SP': SP_D, 'CS': 0x08,
                'mem16': {TSSD: 0xB8, TSSB + 14: T2} | mb}
    c.append(Case('ts_ss_read_only', 'PRM B-12: SS of the new task not writable, #TS(SS) via a task gate',
                  ta + far(0xEA, 0, 0xB8) + HLT, in_d(0x20, {TSSB + 38: 0x20}),
                  mem=bseg(2, 0x20), idt={10: gate(0, 0xE0, 0x85)}))
    c.append(Case('ts_order_ss_cs', 'PRM B-12, B-13: SS is checked before CS: #TS(SS), not #NP(CS)',
                  ta + far(0xEA, 0, 0xB8) + HLT, in_d(0x20, {TSSB + 38: 0x20, TSSB + 36: 0xB0}),
                  mem=bseg(2, 0x20) | bseg(1, 0xB0), idt={10: gate(0, 0xE0, 0x85)}))
    c.append(Case('ts_ldt_bad', 'PRM B-12: LDT of the new task not an LDT, #TS(LDT) via a task gate',
                  ta + far(0xEA, 0, 0xB8) + HLT, in_d(0x10, {TSSB + 42: 0x10}),
                  mem={TSSB + 42: [0x10, 0x00]}, idt={10: gate(0, 0xE0, 0x85)}))
    c.append(Case('ts_ldt_ds', 'PRM 8.3 step 6-7: the LDT of the new task, then DS from it',
                  ta + far(0xEA, 0, 0xB8) + HLT, in_b(0, {'DS': 0x04, 'mem8': {LDT + 5: 0x93}}),
                  mem=bseg(3, 0x04) | {TSSB + 42: [0x58, 0x00]}))
    # machine status word
    # LOADALL (spec/loadall.md; LA = Intel, Undocumented iAPX 286 Test
    # Instruction). Real mode: ES cache based above 1 MB (the HIMEM use),
    # CS from its cache whatever the selector, a later real-mode load of ES
    # back to selector * 16 (LA p.3), GDTR, MSW and FLAGS from the image
    ip = ip_of(LOADALL)
    img = la_image(0x0004, ip, (0x0000, 0x3333, 0x4000, 0x1000),
                   {'ES': (0x110000, 0xFFFF, 0x93), 'CS': (CODE, 0xFFFF, 0x93), 'SS': (STK, 0xFFFF, 0x93),
                    'DS': (CODE, 0xFFFF, 0x93), 'GDTR': (0x123456, 0x0FED, 0)},
                   regs={'BX': 0x5A5A, 'SP': 0x0F80}, flags=0x70C3)
    hm = bytes.fromhex('26A1000F' '26891E020F' '268B0E020F' '8B16020F' '8CC6' '8EC6' '268B3E000F'
                       '0F0106100F' '0F0126200F' '9C5D')
    c.append(Case('loadall_real_himem', 'LA pp.1-3: real mode, ES cache at 110000h, reload by MOV ES',
                  LOADALL + hm + HLT,
                  {'AX': 0xCAFE, 'BX': 0x5A5A, 'CX': 0x5A5A, 'DX': 0x1234, 'SI': 0, 'DI': 0x7777,
                   'BP': 0x00C3, 'SP': 0x0F80, 'CS': 0x3333, 'SS': 0x4000, 'DS': 0x1000, 'ES': 0,
                   'mem16': {CODE + 0x0F02: 0x1234, STK + 0x0F7E: 0x00C3}},
                  mem={0x800: img, 0x110F00: [0xFE, 0xCA], CODE + 0x0F02: [0x34, 0x12], 0x0F00: [0x77, 0x77]},
                  dump=[(CODE + 0x0F10, [0xED, 0x0F, 0x56, 0x34, 0x12, 0xFF]), (CODE + 0x0F20, [0xF4, 0xFF])],
                  pe=False))
    # a real-mode reload resets the limit to FFFFh (LA p.3): DS loaded with
    # limit 000Fh, reloaded by MOV DS, then read at 0100h in protected mode
    img = la_image(0xFFF0, ip, (0x0000, 0x1000, 0x4000, 0x3000),
                   {'CS': (CODE, 0xFFFF, 0x93), 'SS': (STK, 0xFFFF, 0x93), 'DS': (DATA, 0x000F, 0x93)})
    c.append(Case('loadall_real_reload', 'LA p.3: a real-mode segment load sets limit FFFFh, writable data',
                  LOADALL + bytes.fromhex('8CD8' '8ED8') + mov_ax(1) + bytes.fromhex('0F01F0' 'A10001') + HLT,
                  {'AX': 0x4321, 'BX': 0, 'DS': 0x3000, 'PE': 1},
                  mem={0x800: img, DATA + 0x100: [0x21, 0x43]}, pe=False))
    # real mode into protected mode: PE from the image, CS 08h, the LDT and
    # TR caches (SLDT, STR, a selector in the LDT), IOPL kept, INT via IDTR
    img = la_image(0xFFF1, ip, (0x0048, 0x0008, 0x0028, 0x0010),
                   {'ES': (DATA + 0x100, 0xFFFF, 0xF3), 'CS': (CODE, 0xFFFF, 0x9B), 'SS': (STK, 0xFFFF, 0x93),
                    'DS': (DATA, 0xFFFF, 0x93), 'LDT': (LDT, 0x000F, 0x82), 'TSS': (TSS, 0x002B, 0x83)},
                   flags=0x3002, tr=0x60, ldt=0x58)
    pm = mov_ax(0x04) + bytes.fromhex('8EC0' 'A10000' '0F00C9' '0F00C2' '268B360200' '9C5F')
    c.append(Case('loadall_to_protected', 'LA pp.1-3: MSW.PE set by the image; caches, LDTR, TR, IDTR loaded',
                  LOADALL + pm + bytes.fromhex('CD40') + HLT,
                  {'AX': 0xBEEF, 'CX': 0x60, 'DX': 0x58, 'SI': 0x5678, 'DI': 0x3002, 'BX': 0x0B40,
                   'CS': 0x08, 'ES': 0x04, 'SP': SP0 - 6, 'PE': 1,
                   'mem8': {LDT + 5: 0x93},
                   'mem16': {STK + SP0 - 2: 0x3002, STK + SP0 - 4: 0x08,
                             STK + SP0 - 6: ip + len(pm) + 2}},
                  mem={0x800: img, DATA: [0xEF, 0xBE, 0x78, 0x56]}, pe=False))
    # protected mode: PE cannot be cleared; DS holds a selector whose
    # descriptor is not present, its cache valid: no table access (LA p.3)
    img = la_image(0xFFF0, ip, (0x0000, 0x1000, 0x4000, 0x0018),
                   {'CS': (CODE, 0xFFFF, 0x9B), 'SS': (STK, 0xFFFF, 0x93), 'DS': (DATA, 0xFFFF, 0x93)})
    c.append(Case('loadall_keeps_pe', 'LA p.2: PE stays set; LA p.3: no descriptor table access',
                  LOADALL + bytes.fromhex('0F01E3' 'A10000') + HLT,
                  {'BX': 0xFFF1, 'AX': 0xBEEF, 'DS': 0x18, 'PE': 1},
                  mem={0x800: img, DATA: [0xEF, 0xBE]}))
    # the present bit of a cache is a valid bit: its use is #GP(0) (LA p.3)
    img = la_image(0xFFF1, ip, (0x0000, 0x1000, 0x4000, 0x0010),
                   {'CS': (CODE, 0xFFFF, 0x9B), 'SS': (STK, 0xFFFF, 0x93), 'DS': (DATA, 0xFFFF, 0x13)})
    c.append(Case('loadall_invalid_ds', 'LA p.3: an invalid cache faults on use, #GP(0), not on LOADALL',
                  LOADALL + bytes.fromhex('A10000') + HLT, fault(13, 0, ip), mem={0x800: img}))
    # through SS too the invalid cache is #GP(0), not #SS (LA p.3); #13 goes
    # through a task gate to task B, which gets the error code on its stack
    img = la_image(0xFFF1, ip, (0x0000, 0x1000, 0x4000, 0x0000),
                   {'CS': (CODE, 0xFFFF, 0x9B), 'SS': (STK, 0xFFFF, 0x13), 'TSS': (TSS, 0x002B, 0x83)},
                   tr=0x60)
    c.append(Case('loadall_invalid_ss', 'LA p.3: an invalid SS cache faults on use with #GP(0)',
                  LOADALL + b'P' + HLT,
                  {'CX': 0xB8, 'DX': 0x4002, 'mem16': {TSSB: 0x60, STK + SP_B - 2: 0}},
                  mem={0x800: img}, idt={13: gate(0, 0xB8, 0x85)}))
    # CPL is the DPL of the CS cache (LA p.3): CS 08h (RPL 0) with a DPL 3
    # cache; HLT is then #GP(0), delivered to level 0 on the TSS stack
    img = la_image(0xFFF1, ip, (0x0000, 0x0008, 0x00A3, 0x0000),
                   {'CS': (CODE, 0xFFFF, 0xFB), 'SS': (STK3, 0xFFFF, 0xF3), 'TSS': (TSS, 0x002B, 0x83)},
                   tr=0x60)
    c.append(Case('loadall_cpl_cache', 'LA p.3: the DPL of the CS cache is the CPL',
                  LOADALL + HLT,
                  {'BX': 0x0B0D, 'CS': 0x08, 'SS': 0x28, 'SP': SP_0 - 12,
                   'mem16': {STK + SP_0 - 12: 0, STK + SP_0 - 10: ip, STK + SP_0 - 8: 0x0008,
                             STK + SP_0 - 4: 0x1000, STK + SP_0 - 2: 0xA3}},
                  mem={0x800: img}))
    # real mode has no privilege levels (PRM 3-28): a far jump to CS 0FFFh
    # (selector bits 1-0 = 3) leaves CPL 0, so after LMSW the far jump to the
    # DPL 0 code segment 08h is allowed (PRM 10.4.2 steps 3-4)
    rj = bytes([0xEA]) + (ENTRY + 5 + 0x10).to_bytes(2, 'little') + bytes.fromhex('FF0F')
    c.append(Case('real_cs_rpl3_lmsw', 'PRM 3-28: no protection in real mode; 10.4.2: LMSW, far JMP',
                  rj + mov_ax(1) + b'\x0F\x01\xF0' + b'\xEA' + T1.to_bytes(2, 'little') + b'\x08\x00',
                  {'BX': T1, 'CS': 0x08, 'PE': 1}, pe=False))
    c.append(Case('smsw_lmsw', 'PRM LMSW/SMSW: PE cannot be cleared; bits 15-4 read 1',
                  mov_ax(0) + b'\x0F\x01\xF0' + b'\x0F\x01\xE3' + HLT, {'BX': 0xFFF1, 'PE': 1}))
    c.append(Case('sgdt', 'PRM SGDT: limit, base, high byte FFh',
                  b'\x0F\x01\x06\x30\x00' + HLT, {},
                  dump=[(0x20030, [GDT_LIMIT & 0xFF, GDT_LIMIT >> 8, GDT & 0xFF, (GDT >> 8) & 0xFF,
                                   GDT >> 16, 0xFF])]))
    return c


REGN = ['AX', 'CX', 'DX', 'BX', 'SP', 'BP', 'SI', 'DI']
SEGN = ['ES', 'CS', 'SS', 'DS']


def image(case, path):
    mem = {}

    def put(a, bs):
        for i, b in enumerate(bs):
            mem[a + i] = b
    put(CODE, (PROLOGUE if case.pe else PROLOGUE_REAL) + case.body)
    # real mode vector 6 (the prologue has loaded the IDT register)
    put(IDT + 4 * 6, [handler(6) & 0xFF, handler(6) >> 8, 0x00, 0x10])
    for i, d in enumerate(LDT_ENTRIES):
        put(LDT + 8 * i, d)
    for v in (6, 8, 10, 11, 12, 13, 0x40, 0x41, 0x42, 0x43, 0x44, 0x46):
        put(CODE + handler(v), [0xBB, v, 0x0B, 0xF4])
    for off in (T1, CG3, 0x1234):
        put(CODE + off, [0xBB, off & 0xFF, off >> 8, 0xF4])
    tb = bytes.fromhex('0F00C9' '9C' '5A' '0F01E6')       # STR CX; PUSHF; POP DX; SMSW SI
    put(CODE + T2, tb + HLT)
    put(CODE + T3, tb + b'\xCF' + HLT)
    put(CODE + T4, bytes.fromhex('0F00C9' '5A') + HLT)     # STR CX; POP DX
    put(TSSB + 14, tss_image(T2, 0x4002, B_REGS, B_SEGS))
    put(TSSD + 14, tss_image(T4, 0x0002, [0] * 4 + [SP_D, 0, 0, 0], [0, 0x08, 0x28, 0x10]))
    put(TSS + 2, [SP_0 & 0xFF, SP_0 >> 8, 0x28, 0x00])     # SP0, SS0
    put(0x20000, [GDT_LIMIT & 0xFF, GDT_LIMIT >> 8, GDT & 0xFF, (GDT >> 8) & 0xFF, GDT >> 16, 0])
    put(0x20008, [IDT_LIMIT & 0xFF, IDT_LIMIT >> 8, IDT & 0xFF, (IDT >> 8) & 0xFF, IDT >> 16, 0])
    for i, d in enumerate(GDT_ENTRIES):
        put(GDT + 8 * i, d)
    for v, g in idt_entries(case.idt).items():
        put(IDT + 8 * v, g)
    for a, bs in case.mem.items():
        put(a, bs)
    with open(path, 'w', newline='\n') as f:
        for a in sorted(mem):
            f.write('@%05X %02X\n' % (a, mem[a]))
    return mem


def run(case, vvp, work, trace, extra=()):
    img = work / ('%s.hex' % case.name)
    image(case, img)
    regs = dict({n: 0 for n in REGN}, SP=SP0)
    regs.update(case.regs)
    lo = min([STK + SP0 - 16, GDT] + [a for a, _ in case.dump] + list(case.expect.get('mem8', {}))
             + list(case.expect.get('mem16', {})))
    plus = ['+image=' + img.as_posix(),
            '+regs=' + ','.join('%x' % regs[n] for n in REGN),
            '+segs=0,1000,4000,2000', '+ip=0', '+flags=%x' % case.flags,
            '+dump=%x' % lo, '+dumpn=%d' % (0x50000 - lo)]
    plus += ['+' + p for p in extra]
    if trace:
        plus.append('+trace')
    r = subprocess.run([iverilog._tool('vvp'), '-n', str(vvp)] + plus,
                       capture_output=True, text=True, env=iverilog.ENV)
    out = r.stdout
    st = {'MEM': {}}
    for line in out.splitlines():
        t = line.split()
        if not t:
            continue
        if t[0] == 'END':
            st['END'] = t[1]
        elif t[0] == 'REGS':
            v = int(t[1], 16)
            for i, n in enumerate(REGN):
                st[n] = (v >> (16 * i)) & 0xFFFF
        elif t[0] == 'SEGS':
            v = int(t[1], 16)
            for i, n in enumerate(SEGN):
                st[n] = (v >> (16 * i)) & 0xFFFF
        elif t[0] == 'IP':
            st['IP'] = int(t[1], 16)
            st['FLAGS'] = int(t[3], 16)
            st['IF'] = (st['FLAGS'] >> 9) & 1
            st['ZF'] = (st['FLAGS'] >> 6) & 1
            st['PE'] = int(t[5])
        elif t[0] == 'MEM':
            st['MEM'][int(t[1], 16)] = int(t[2], 16)
    return st, out


# ------------------------------------------------------------------ HOLD
HOLD_ARG = ('seeds of random HOLD (sim/hold_agent.sv): each scenario runs once without HOLD and once '
            'per seed, must pass, keep the hold rules and give the same data cycles')


def compile_tb(top, srcs, vvp, hold, compact=0, ce_div=2):
    srcs = list(srcs) + ([ROOT / 'sim' / 'hold_agent.sv'] if hold else [])
    cmd = [iverilog._tool('iverilog'), '-g2012', '-s', top, '-o', str(vvp)] + (['-DHOLD_TEST'] if hold else [])
    cmd += ['-P%s.COMPACT_CPU=%d' % (top, compact), '-P%s.CE_DIV=%d' % (top, ce_div)]
    cmd += ['-I' + d for d in dict.fromkeys(str(Path(s).parent) for s in srcs)] + [str(s) for s in srcs]
    r = subprocess.run(cmd, capture_output=True, text=True, env=iverilog.ENV)
    if r.returncode != 0:
        raise SystemExit('iverilog failed:\n' + r.stdout + r.stderr)


def hold_lines(log):
    return [line.split() for line in log.read_text().splitlines()]


def hold_runs(case, seeds, work, go, split=False, waits=0, compare=True):
    """go(extra plusargs) -> (errors, output). Compares the data cycles of a
    run per seed with those of a run without HOLD; split: the cycles of the
    execution unit and those of the data channel each in their own order
    (which of them goes first depends on the clocks)."""
    log = work / (case.name + '.hold')
    errs, out = go(['hold_log=' + log.as_posix()])
    base, stat = hold_lines(log), []
    for s in seeds:
        e, out = go(['hold_log=' + log.as_posix(), 'hold_seed=%d' % s, 'hold_waits=%d' % waits])
        errs += ['seed %d: %s' % (s, x) for x in e]
        m = re.search(r'HOLD_SUMMARY fails=(\d+) (.*)', out)
        if not m or m.group(1) != '0':
            errs.append('seed %d: hold rules: %s' % (s, re.findall(r'HOLD_ERR.*', out)[:2] if m else 'no summary'))
        stat.append(m.group(2) if m else '')
        got = hold_lines(log)
        if split:
            same = [part(base, k) == part(got, k) for k in (True, False)] == [True, True]
        else:
            same = base == got
        if compare and not same:
            errs.append('seed %d: the data cycles differ' % s)
    return errs, stat


def part(cycles, chan):
    """the data channel transfers (from a cycle with PEACK to the first
    without LOCK) or the other cycles"""
    out, inside = [], False
    for c in cycles:
        inside = inside or c[5] == '1'
        if inside == chan:
            out.append(c)
        if inside and c[4] == '0':
            inside = False
    return out


def hold_total(stats):
    """sums and extremes of the HOLD_SUMMARY lines"""
    d = [dict((k, int(v)) for k, v in re.findall(r'(\w+)=(\d+)', s)) for s in stats if s]
    d = [x for x in d if x['grants']]
    return 'HOLD: %d grants, latency %d to %d clocks (%d outside locked runs), %d instructions retired in Th' % (
        sum(x['grants'] for x in d), min(x['latency_min'] for x in d), max(x['latency_max'] for x in d),
        max(x['unlocked_max'] for x in d), sum(x['retired_in_th'] for x in d))


def check(case, st):
    exp = dict(case.expect)
    errs = []
    want_end = exp.pop('END', 'halted')
    if st.get('END') != want_end:
        errs.append('end %s, expected %s' % (st.get('END'), want_end))
    if want_end == 'halted':
        exp.setdefault('PE', 1 if case.pe else 0)
    m8 = exp.pop('mem8', {})
    m16 = exp.pop('mem16', {})
    for k, v in exp.items():
        if st.get(k) != v:
            errs.append('%s=%s expected %04X' % (k, '%04X' % st[k] if k in st else '?', v))
    mem = st['MEM']
    for a, v in m8.items():
        if mem.get(a) != v:
            errs.append('[%05X]=%s expected %02X' % (a, '%02X' % mem[a] if a in mem else '?', v))
    for a, v in m16.items():
        g = (mem.get(a, 0) | mem.get(a + 1, 0) << 8) if a in mem else None
        if g != v:
            errs.append('[%05X]w=%s expected %04X' % (a, '%04X' % g if g is not None else '?', v))
    for a, bs in case.dump:
        got = [mem.get(a + i) for i in range(len(bs))]
        if got != bs:
            errs.append('[%05X..]=%s expected %s' % (a, got, bs))
    return errs


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument('--work', required=True)
    ap.add_argument('--dut', nargs='+', required=True)
    ap.add_argument('--only', nargs='*')
    ap.add_argument('--compact', type=int, default=0, help='COMPACT_CPU parameter of the processor')
    ap.add_argument('--ce-div', type=int, default=2, help='fabric clocks per processor clock')
    ap.add_argument('--trace', action='store_true')
    ap.add_argument('--hold', type=int, nargs='+', help=HOLD_ARG)
    ap.add_argument('--waits', type=int, default=0, help='random wait states with --hold')
    a = ap.parse_args()
    work = Path(a.work)
    work.mkdir(parents=True, exist_ok=True)
    srcs = [ROOT / 'sim' / 'pm_tb.sv'] + [Path(d) for d in a.dut]
    vvp = work / 'pm_tb.vvp'
    compile_tb('pm_tb', srcs, vvp, a.hold, a.compact, a.ce_div)
    bad, stats = 0, []
    cs = [c for c in cases() if not a.only or c.name in a.only]
    for c in cs:
        if a.hold:
            def go(plus):
                st, out = run(c, vvp, work, a.trace, plus)
                return check(c, st), out
            errs, stat = hold_runs(c, a.hold, work, go, waits=a.waits)
            stats += stat
        else:
            st, out = run(c, vvp, work, a.trace)
            errs = check(c, st)
        print('%-22s %s  (%s)' % (c.name, 'PASS' if not errs else 'FAIL: ' + '; '.join(errs), c.cite))
        if a.trace and not a.hold:
            print('\n'.join(l for l in out.splitlines() if not l.startswith('MEM')))
        bad += bool(errs)
    print('%d of %d scenarios pass' % (len(cs) - bad, len(cs)))
    if a.hold:
        print(hold_total(stats))
    return 1 if bad else 0


if __name__ == '__main__':
    sys.exit(main())
