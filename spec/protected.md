# Protected virtual address mode

Rules of the 80286 protected mode as the RTL implements them, with the page
of the *80286 and 80287 Programmer's Reference Manual* (PRM, 210498-005)
they come from. The scheme is the real-mode one (`spec/bus.md`, "Execution
unit microcode"): bus sequences are script words (`ucode/script.uc`), the
checks that raise #GP, #NP, #SS and #TS are logic
(`rtl/palim286_exec.sv`).

## State

| Register | Content | Source |
| --- | --- | --- |
| MSW | PE, MP, EM, TS; bits 15-4 read 1; LMSW cannot clear PE | PRM LMSW, SMSW; table 5-3 |
| GDTR, IDTR | 24-bit base, 16-bit limit; SGDT/SIDT store FFh as the sixth byte | PRM LGDT, SGDT |
| LDTR | selector and descriptor cache (base, limit); null after reset | PRM 6.4 |
| ES, CS, SS, DS | selector and descriptor cache: base, limit, access byte | PRM 7.4 |

CPL is the RPL of CS (PRM 7.3), kept with it; LOADALL alone takes it from
the DPL of the CS cache (`loadall.md`). After reset the caches hold base 0
(CS FF0000h), limit FFFFh and an access byte of a present, DPL 0 segment
(PRM 10.4 "segment registers are valid and protection bits are set to 0").
The access byte after reset is not printed: the RTL uses 93h for data and
9Bh for CS (minimal reading; it is only seen by a later protected mode check
on a segment that was never reloaded). In real mode a segment load writes
the selector, the base (selector * 16), limit FFFFh and access byte 93h
(LOADALL memo p.3; it matters only after LOADALL or once PE is set). Real
address mode has no privilege levels (PRM 3-28): a CS load there leaves
CPL 0, the DPL of that 93h access byte, whatever bits 1-0 of the paragraph
are, so code at such a paragraph can set PE and jump to DPL 0 code.

## Segment register loads (PRM 8-73 MOV, 7.4.1, table 7-2)

DS, ES and SS by MOV, POP, LDS and LES:

1. Null selector (0000h-0003h): into SS #GP(0); into DS or ES the selector
   is loaded and the cache marked invalid (access byte 0), no memory read.
2. Index past the GDT limit, or TI = 1 with no LDT loaded or past its
   limit: #GP(selector).
3. The three descriptor words are read (limit, base 15-0, access byte and
   base 23-16).
4. SS: RPL = CPL, writable data segment, DPL = CPL, else #GP(selector);
   not present #SS(selector).
   DS, ES: data or readable code, else #GP(selector); data or
   non-conforming code needs RPL <= DPL and CPL <= DPL, else
   #GP(selector); not present #NP(selector).
5. The cache is loaded; if the accessed bit was 0, the access byte is
   written back with it set (PRM 7.4, one byte write at descriptor + 5).
6. MOV SS and POP SS inhibit interrupts for one instruction.

The error code is the selector with bits 1-0 cleared (PRM figure 7-5). A
fault restarts the instruction: POP leaves SP as before, LDS/LES leave the
offset register unchanged.

## LDTR and TR (PRM 8-66 LLDT, 8-72 LTR, SLDT, STR)

- SLDT, STR, LLDT, LTR, and the rest of 0F 00, give #6 in real mode.
- LLDT and LTR: CPL must be 0, else #GP(0). The selector must be in the GDT
  (TI = 0) and within its limit, else #GP(selector).
- LLDT with a null selector marks the LDT invalid: a later selector with
  TI = 1 gives #GP(selector). Otherwise the descriptor must be an LDT
  (type 2), else #GP(selector); not present #NP(selector).
- LTR: the descriptor must be an available TSS (type 1), else #GP(selector),
  so a busy TSS and the null descriptor fault; not present #NP(selector).
  The access byte is written back with the busy bit (type 3).
- The caches of the segment registers are not changed.

## LAR, LSL, VERR, VERW, ARPL (PRM 8-60, 8-70, 8-110, 8-21, 11.3)

All five give #6 in real mode. The selector of LAR, LSL, VERR and VERW
never faults: a null selector, or one past its table (or in an LDT that is
not loaded), clears ZF without a descriptor read. Otherwise the descriptor
is read (DLD, no accessed-bit write) and ZF says whether:

- the descriptor is visible: DPL >= CPL and DPL >= RPL, or it is
  conforming code (any level);
- LAR: it is a segment, or a system descriptor of type 1-7 (TSS, LDT,
  gates); the destination gets the access byte in its high byte, 0 in the
  low byte;
- LSL: it is a segment, a TSS (types 1, 3) or an LDT (type 2); the
  destination gets the limit;
- VERR: it is data or readable code; VERW: it is writable data.

The destination is written only when ZF is set. The present bit is not
tested by any of them (PRM 11.3.1 lists the conditions; present is not one).

ARPL: when RPL of the destination is below RPL of the source register, it
is raised to it and ZF set; otherwise ZF is cleared. The memory form reads
and writes back the word in both cases, as the other read-modify-write
forms.

Readings the manual leaves open (minimal choice): LAR and LSL treat the
null selector as not visible; LAR rejects the undefined system types 0 and
8-15; LSL applies no privilege test to conforming code, as LAR does;
the ARPL memory form always writes.

## Segment limit and type checks (PRM 7.4.1, 7.4.2, 9.6.6, 9.6.7, 11.2.2)

Every memory request through a segment register (data, stack, string,
descriptor-table operands of LGDT/SGDT) is checked in the clock it would
be made, before its Ts, in this order:

1. The register holds a segment: a null DS or ES (access byte 0) faults.
2. The type allows the access: no write to code or read-only data, no read
   of execute-only code (also through a CS override).
3. Every byte is within the limit: offsets 0 to the limit, or limit + 1 to
   FFFFh for expand-down data (ED = 1); a word at FFFFh never fits.

A violation through SS is #SS(0), through any other register #GP(0), with
the instruction's own CS:IP. In protected mode these checks replace the
real-mode offset FFFFh rules (spec/exceptions.md). A cache marked invalid by
LOADALL (access byte bit 7 clear) is #GP(0) through any register, SS
included (`loadall.md`).

- A read-modify-write (ADD, XCHG, shifts, ARPL...) on read-only data faults
  at its write, after the flags of the operation are written; the PRM lists
  XCHG, ADC, SBB, RCL and RCR as not restartable for this reason.
- Multi-word stack instructions restore SP on a fault: PUSHA, POPA, IRET,
  LEAVE, ENTER, far RET, and RET or CALL through memory when the target
  fails.
- The first push of an interrupt through an interrupt or trap gate checks
  the whole frame (6 bytes, 8 with an error code) before any push, #SS(0),
  then the gate offset against the new CS limit, #GP(0) (PRM INT).
- An instruction whose last byte is past the CS limit is #GP(0) when it
  is executed; the prefetcher never faults. A near jump, call, return or
  loop to an offset past the CS limit is #GP(0) at the jump instruction.

A fault while delivering #0, #8 or #10-#13 is the double fault; while
delivering any other interrupt it is delivered itself, with EXT = 1 when
the interrupt was external (NMI, INTR, single step), for the interrupted
CS:IP (PRM 9.6.2).

## Interrupts and exceptions (PRM 9.2, 9.3)

The gate is read from IDT base + 8 * vector, before any push:

- 8 * vector + 7 past the IDT limit: #GP(8 * vector + 2 + EXT).
- Not an interrupt gate (type 6), a trap gate (type 7) or a task gate
  (type 5): #GP(8 * vector + 2 + EXT). A task gate switches tasks (below).
- INT n, INT 3, INTO: gate DPL < CPL is #GP(8 * vector + 2).
- Gate not present: #NP(8 * vector + 2 + EXT).
- The gate selector: null #GP(EXT), past its table #GP(selector + EXT); its
  descriptor must be code with DPL <= CPL, else #GP(selector + EXT); not
  present #NP(selector + EXT).

Then FLAGS, CS and IP are pushed, then the error code for #8 and #10-#13
(0 unless the check above gives one), and CS:IP is loaded from the gate
with the RPL of CS set to CPL. An interrupt gate clears IF and TF, a trap
gate TF only. EXT is 1 for an external interrupt.

A fault while #0, #8 or #10-#13 reads its gate or pushes its frame becomes
the double fault #8 (error code 0); a fault while #8 does so is shutdown.

## Far transfers (PRM 7.5, CALL 8-23, JMP 8-56, RET 8-94, IRET 8-51, INT 8-48)

The pointer is read as in real mode (immediate, memory, or popped); then
the selector's descriptor is read and checked in the PRM order, one check
per line of the PRM lists:

- JMP and CALL: null #GP(0); past its table #GP(selector). A code segment:
  conforming DPL <= CPL, non-conforming RPL <= CPL and DPL = CPL, else
  #GP(selector); not present #NP(selector). A call gate (type 4): DPL >=
  CPL and DPL >= RPL, else #GP(gate); not present #NP(gate); then its code
  selector: null #GP(0), past its table or not code #GP(CS); JMP keeps
  CPL (non-conforming DPL = CPL, conforming DPL <= CPL), CALL takes DPL <=
  CPL; not present #NP(CS). Any other descriptor is #GP(selector).
- RET and IRET: return RPL < CPL #GP(selector) first, then null #GP(0),
  past its table, not code, non-conforming DPL != RPL or conforming DPL >
  RPL #GP(selector), not present #NP(selector).
- The CS cache is loaded from the descriptor, with the accessed bit written
  back when it was clear, and the RPL of CS set to the new CPL.

Same level. CALL checks room for CS and IP (#SS(0)) and the offset
against the new limit (#GP(0)) before its first push, then pushes CS,
jumps and pushes IP. JMP, RET and IRET check the offset at the jump. IRET
loads FLAGS with the jump.

Inward (CALL through a gate, or an interrupt, to non-conforming code of a
lower DPL). The SS:SP of the new level is read from the TSS (offset 2 + 4
* DPL), then the new SS is checked: null #TS(EXT); past its table, RPL or
DPL not the new CPL, or not writable data #TS(SS + EXT); not present
#SS(SS + EXT); no room for the whole frame #SS(0); the offset past the code
limit #GP(0). Only then are SS and SP loaded, and the old SS and SP pushed
on the new stack, then (CALL) the parameters of the gate's word count
(bits 4-0), copied from the old stack in their order, then CS and IP
(CALL) or FLAGS, CS, IP and the error code (interrupt).

Outward (RET or IRET to a return RPL > CPL). After the code segment, SP
and SS are read above the return address (above the parameters for RET n;
the new SP is the word read, n is not added to it), the SS descriptor is
checked (null #GP(0); otherwise #GP(SS), not present #SS(SS)), the offset
is checked against the code limit, then SS, SP, CS and IP are loaded. ES
and DS are nulled (selector and access byte 0) when they do not hold data
or readable code with DPL >= the new CPL (conforming code is kept).

A fault of RET or IRET leaves SP as before the instruction; a fault of
CALL comes before any push.

## FLAGS, IOPL and privileged instructions (PRM 10.1)

- In protected mode NT (bit 14) and IOPL (bits 13-12) are kept in FLAGS;
  in real mode they read 0, as before.
- POPF and IRET change IOPL only at CPL 0, and IF only at CPL <= IOPL.
- An interrupt through an interrupt or trap gate clears NT with TF.
- CPL > IOPL: CLI, STI, IN, OUT, INS, OUTS and the LOCK prefix are #GP(0).
- CPL > 0: HLT, LGDT, LIDT, LMSW and CLTS are #GP(0) (LLDT and LTR check
  CPL in their own sequence).

## Task switch (PRM 8.3-8.5, tables 8-1, 8-2, 9-5; SWITCH_TASKS B-12, B-13)

A far JMP or CALL whose selector names a TSS (type 1 or 3) or a task gate
(type 5), an interrupt whose IDT entry is a task gate, and IRET with NT = 1
switch tasks; the offset of JMP and CALL is ignored.

Before the switch, in the old task (a fault is delivered as any other):

- JMP, CALL to a TSS: DPL >= CPL and DPL >= RPL, else #GP(TSS); the TSS
  must be in the GDT, else #GP(TSS).
- JMP, CALL to a task gate: DPL >= CPL and DPL >= RPL, else #GP(gate); not
  present #NP(gate). Interrupts: the gate checks of the interrupt gates.
  The TSS selector of the gate (its RPL ignored) must be in the GDT and
  within its limit, else #GP(TSS + EXT).
- IRET: the back link (word 0 of the current TSS) must be in the GDT and
  within its limit, else #TS(TSS).
- The new TSS must be an available TSS (busy for IRET), else #GP(TSS)
  (IRET: #TS(TSS)); not present #NP(TSS).
- JMP, CALL and interrupts write its access byte with the busy bit set.
- The current TSS limit must be at least 41, else #TS(new TSS).

Then (script PTSK): the state of the old task is written in its TSS at
offsets 14-40 (IP, FLAGS, AX, CX, DX, BX, SP, BP, SI, DI, ES, CS, SS, DS).
The saved IP is the next instruction for JMP, CALL, IRET and INT n, the
faulting instruction for an exception, the interrupted one for an external
interrupt. IRET saves FLAGS with NT cleared. CALL and interrupts write the
old TR selector as the back link of the new TSS; JMP and IRET read the
access byte of the old TSS descriptor and write it back with the busy bit
cleared (table 8-2).

TR is then loaded with the new TSS. From here every fault is the new
task's: its CS:IP (as far as loaded) is the return address, and none is a
double fault (PRM 9.6.4):

1. TSS limit below 43: #TS(TSS + EXT).
2. Offsets 14-42 are read: IP, FLAGS, the eight registers, then ES, CS,
   SS, DS and the LDT selector, the segment registers with their caches
   invalid. CALL and interrupts set NT, JMP clears it, IRET keeps the
   value read. MSW.TS is set.
3. LDT: null leaves the LDT invalid; else in the GDT within its limit, an
   LDT descriptor, present, else #TS(LDT + EXT).
4. SS: null, past its table, RPL or DPL not the CPL (the RPL of the new
   CS), not writable data #TS(SS + EXT); not present #SS(SS + EXT).
5. CS: null, past its table, not code, non-conforming DPL != CPL or
   conforming DPL > CPL #TS(CS + EXT); not present #NP(CS + EXT).
6. DS, then ES: null is left invalid; past its table, not data or readable
   code, data or non-conforming code with DPL < CPL or DPL < RPL
   #TS(selector + EXT); not present #NP(selector + EXT).
7. An exception with an error code pushes it on the new stack (#SS(0) if
   there is no room).
8. IP past the CS limit #GP(0); else the jump to CS:IP.

Each loaded descriptor gets its accessed bit as in a segment load.

Readings the manual leaves open (minimal choice, recorded):

- Order and exceptions of the new-task checks follow SWITCH_TASKS
  (LDT, SS, CS, DS, ES; #TS but for not present); table 8-1 lists CS
  before SS and #SS/#GP for some SS checks, table 9-5 lists #TS.
- A null LDT selector in the new TSS is accepted and leaves the LDT
  invalid, as LLDT does.
- A TSS descriptor named directly with TI = 1 is #GP(selector) (PRM 8.2.1:
  a TSS is only in the GDT; the JMP and CALL lists give no check).
- The old TSS limit check comes after the new TSS is marked busy (B-12
  order); the fault is delivered in the old task.
- A fault in the new task before its registers are read (limit below 43)
  returns to the old task's next IP, with the old registers.
- The busy bit test and set is not a locked bus sequence (PRM 8.4 says
  it is locked).

## LOADALL (0F 05)

`loadall.md`: the 102-byte image at physical 000800h loads MSW (PE never
cleared), TR, FLAGS, IP, LDTR, the segment registers, the general registers
and the caches of ES, CS, SS, DS, GDTR, LDTR, IDTR and TR, without
descriptor table reads or checks; #GP(0) at CPL > 0; 195 clocks.

## Clock counts (PRM Appendix B)

The protected-mode sequences take the clocks of Appendix B with zero wait
states (`tools/sim/pm_clocks.py`, 45 rows; two more for LOADALL): MOV, POP, LDS, LES to a segment
register, LLDT, LTR, LAR, LSL, VERR, VERW, ARPL; far JMP, CALL, RET, IRET
and INT at the same level, through call gates, to an inner or outer level
(4 clocks per parameter copied), and the task switches (JMP, CALL through a
TSS or task gate, INT through a task gate, IRET with NT = 1), register and
memory forms. As in real mode the count is the clocks between retirements
with the instruction in the queue; a control transfer retires before the
queue is refilled at its target, and the clocks after its retirement are
those the same transfer shows in real address mode, where the sequences
match the SST 80286 captures (JMP and task switches 5, CALL 3, RET 5,
IRET 4, INT 5).

The bus cycles of a sequence are made at its own pace; the clocks still
missing for the documented count are added at its end (`xpad`): a far
jump waits before it is made, an instruction ending with a descriptor load
waits before it ends. Wait states add to the count. Only the totals are
documented: where inside the instruction the real 80286 spends those
clocks is not, and no protected-mode capture exists to compare bus timing.
Exceptions and external interrupts in protected mode and faulting
instructions are not padded (Appendix B gives no count for them). A null
selector loaded into DS or ES reads no descriptor and gets the clocks added
to the full load, so it is shorter than the table count.

## Microcode

- `script DLD`: clock 2 is the selector check (logic), then the three
  descriptor reads (clocks 3, 5, 7), the wait for the third (9) and the
  access-byte write (10), entered by logic only when the accessed bit (or
  the busy bit of a TSS) changes. All the checks of a descriptor load are
  in one place of the logic (`dld_step`), with one fault exit.
- `script PINT`: the protected-mode pushes (FLAGS 21, CS 23, IP 25, error
  code 27) and the jump through the gate (30). Logic enters DLD at clock
  20 for the gate and its code segment and resumes PINT at 21; it skips
  clock 27 when there is no error code.
- LLDT and LTR use DLD too; LTR goes on to clock 10 to write the busy bit.
- The far transfers use DLD in more modes (target, gate code segment,
  return CS, TSS stack pointer, new SS), chained by logic (`far_cont`),
  and `script PFAR`: the jump (2), CALL's CS push, jump and IP push (4-8),
  the old SS and SP and the parameter loop of an inward CALL (10-18), and
  the SS:SP reads of an outward return (20-25). An inward interrupt pushes
  the old SS and SP in PINT clocks 32 and 34, then goes on at 21.
- The checker of memory requests also checks the frame of an inward
  change in the clock its SS descriptor is checked, so all its faults come
  before anything is loaded.
- PTSK 29 is an empty clock where an instruction ending with a descriptor
  load waits for its remaining clocks.
- `script PTSK`: the task switch: the save loop (4-5), the back link (6),
  the old busy bit (8-12), TR (14), the read loop (16-18), then DLD for
  the LDT and the segment registers (chained by `ts_next`), the error
  code push (20) and the jump (22); IRET reads the back link at 24-27.
- `script LDALL`: LOADALL's 27 words in address order (2-3), the eight cache
  entries in descriptor order (4-9, so ES, SS and DS take the one cache load
  path of DLD), the wait for its clock count (10) and the jump (12).
- The script ROM grows from 512 to 1024 words (10-bit address) for these
  regions.
