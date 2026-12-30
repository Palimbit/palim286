# Interrupts and exceptions

Sources: PRM chapters 5 and 9 and Appendix B; HWR chapter 3.

## Vectors

| Vector | Name | Real mode cause | Saved CS:IP | Error code | Source |
| --- | --- | --- | --- | --- | --- |
| 0 | Divide error | DIV, IDIV | the DIV/IDIV, prefixes included | none | PRM Table 5-2, 5-6 (PDF 106); PRM C-1 (PDF 327) |
| 1 | Single step | TF = 1 after an instruction | next instruction | none | PRM 5-6 (PDF 106); PRM 9-14 (PDF 176) |
| 2 | NMI | NMI pin, rising edge | interrupted instruction (first byte) | none | PRM 5-6 (PDF 106); HWR 3-12 (PDF 62) |
| 3 | Breakpoint | INT 3 | next instruction | none | PRM 5-6 (PDF 106) |
| 4 | Overflow | INTO with OF = 1 | next instruction | none | PRM 5-7 (PDF 107) |
| 5 | BOUND range | BOUND | the BOUND | none | PRM 5-7 (PDF 107) |
| 6 | Invalid opcode | undefined opcode; register operand where memory is required (BOUND, LDS, LES, LIDT, ...) | the opcode or its prefixes | none | PRM 5-7 (PDF 107); PRM 9-10 (PDF 172); PRM B-12 (PDF 220) |
| 7 | Processor extension not available | ESC with MSW.EM = 1 or TS = 1; WAIT with MP = TS = 1 | the ESC or WAIT | none | PRM 5-7 (PDF 107); PRM B-10 (PDF 218) |
| 8 | Interrupt table limit too small (real); double fault (protected) | vector outside the IDT limit set by LIDT | the instruction, or the one about to run | none (real); 0 (protected) | PRM 5-7 (PDF 107); PRM 9-10 (PDF 172) |
| 9 | Processor extension segment overrun | a later word of an 80287 operand beyond the segment (offset past FFFFh in real mode); an external interrupt from the data channel, taken at an instruction boundary after NMI and before INTR, masked like NMI until IRET | the next instruction (DS 3-82; PRM 5-7 says the ESC, recorded as `unknown`) | none | PRM 5-7 (PDF 107); PRM 9-10, 9-11 (PDF 172-173); PRM B-9 (PDF 217); DS 3-82 (handbook PDF 243) |
| 10 | Invalid TSS | protected mode only | | selector | PRM Table 9-3 (PDF 171) |
| 11 | Segment not present | protected mode only | | selector | PRM Table 9-3 (PDF 171) |
| 12 | Stack fault | protected mode only | | selector or 0 | PRM Table 9-3 (PDF 171) |
| 13 | Segment overrun (real); general protection (protected) | word operand at offset FFFFh; executing past the segment | the instruction | none (real); selector or 0 (protected) | PRM 5-7 (PDF 107); PRM B-7 (PDF 215) |
| 16 | Processor extension error | ERROR pin active at ESC or WAIT once BUSY is inactive (not for the no-wait control forms, nor WAIT with EM = 1; spec/bus.md X3) | the ESC or WAIT | none | PRM 5-7 (PDF 107); PRM B-9 (PDF 217) |

Every saved CS:IP that points at a failing instruction includes its prefixes
(PRM 9-10, PDF 172; PRM C-1, PDF 327).

## Real-mode facts that tests exercise

| # | Fact | Source |
| --- | --- | --- |
| X1 | A word operand at offset FFFFh raises #13 (the second byte would be at 10000h). | PRM B-7 (PDF 215); PRM 5-7 (PDF 107) |
| X2 | BOUND: #13 for the memory operand at offset FFFDh or FFFFh. The manual says FFFDh or higher; the captures at FFFEh have no #13, the second word is read at offset 0. | PRM B-22 (PDF 230); SST 62 (tests 2729, 3983, 4271, 4678) |
| X3 | A push whose word is at offset FFFFh (an odd SP that wraps) is not written. The CPU shuts down: PUSH and PUSHF with SP = 1; INT n, INT 3, INTO with SP = 1, 3 or 5; CALL. See "Stack wrap". | PRM B-50, B-87, B-89 (PDF 258, 295, 297); DS 3-75 (PDF 236) |
| X4 | IDIV can return the most negative quotient (80h, 8000h) instead of #0. | PRM C-3 (PDF 329) |
| X5 | Undefined encodings of bits 5-3 of the ModRM of POP mem / PUSH mem raise #13. | PRM C-2 (PDF 328) |
| X6 | POP CS / MOV CS,op raise #6 or perform a protection setup operation such as LIDT. | PRM C-2 (PDF 328); PRM B-12 (PDF 220) |
| X7 | #6 cases: invalid first byte (e.g. 64h), invalid second byte after 0Fh, invalid register (MOV CS,AX), invalid REG extension (F6 /1), register operand where memory is required (LGDT AX). | PRM B-12 (PDF 220) |
| X8 | Instruction length limit 10 bytes; only reachable by repeating prefixes. | PRM C-2 (PDF 328); PRM B-9 (PDF 217) |
| X9 | SGDT, SIDT, LGDT, LIDT: #13 when a word of the six byte operand is at offset FFFFh (operand at FFFBh, FFFDh or FFFFh). LGDT and LIDT leave the register as it was. An even operand address wraps without a fault. | PRM B-65, B-101 (PDF 273, 309) |

Besides X2, the captures contradict the manual in three places (`differences-8086.md`
Q1-Q3): a length violation is #13 (PRM C-2 says 6); `8F /1-/7` is #6 (PRM
C-2 says 13); `F6 /1` and `F7 /1` execute as TEST (PRM B-12 gives `F6 /1`
as #6). The CPU follows the chip.

Not set by the documents for X9 (`unknown`): whether the words before the one
at FFFFh are transferred, and the clocks. The CPU transfers them, as the
protected mode limit check does. Bench: `sim/rules_tb.sv`, section `table`.

## Stack wrap (real mode)

"A CALL, INT or PUSH instruction attempts to wrap around the stack segment
when SP is not even" shuts the CPU down (DS 3-75, handbook PDF 236). The cases:

| Instruction | SP | Result | Source |
| --- | --- | --- | --- |
| PUSH (all forms), PUSHF | 1 | shutdown | PRM B-87, B-89 (PDF 295, 297) |
| INT n, INT 3, INTO taken | 1, 3, 5 | shutdown | PRM B-50 (PDF 258) |
| CALL near; CALL far | 1; 1, 3 | shutdown | DS 3-75; the odd values follow from the two and four bytes pushed (PRM B-26 lists only #13 for a word operand at FFFFh) |
| PUSHA | 1, 3, 5 | shutdown | PRM B-88 (PDF 296) |
| PUSHA | 7, 9, 11, 13, 15 | #13 | PRM B-88; SST 60 (SP = 15) |
| ENTER | a push at FFFFh | #13, so shutdown with SP = 1, 3 or 5 | PRM B-41 (PDF 249) lists no exception; SST C8 (SP = 15) |

PUSHA and ENTER follow one rule: the push at FFFFh is #13 with SP as before
the instruction, and the three pushes of that exception shut the CPU down
when SP is 1, 3 or 5. The two captures give the clocks: the first push of the
exception starts 18 clocks after the clock of the faulting push (17 after the
read of ENTER has ended). The interrupt sequence is the same for an
exception, NMI and INTR, so it shuts down too; DS 3-75 says it for NMI ("SP is
greater than 0005H"). An even SP wraps without a fault.

Not set by the documents (`unknown`): the clock of the shutdown cycle, the
pushes before the one at FFFFh (they are written) and the registers left; the
clocks of #13 at a later word of PUSHA (SP = 7 to 13). Bench:
`sim/rules_tb.sv`.

## Simultaneous events

Two tables, both a processing order: the first entry is processed first.

AMD Table 4, AMD 1-82 (PDF 91), read on the page image (the reference part):

1. INT instruction or exception
2. Single step
3. NMI
4. Processor extension segment overrun
5. INTR

Intel: HWR Table 3-2, 3-11 (PDF 61), PRM Table 9-4, 9-9 (PDF 171) and DS
Table 5 (same in -013, -014, -018) list six entries: 1 instruction exception,
2 single step, 3 NMI, 4 processor extension segment overrun, 5 INTR, 6 INT
instruction. The two agree on everything the CPU can observe: an INT n or
an exception is the instruction's own event and is processed with it,
before any pending external event; the AMD table only merges the two rows.
The CPU follows AMD Table 4.

The last one processed is the first one serviced: pending events are
processed before the first instruction of the handler (HWR 3-11; PRM 9-9;
AMD 1-82). Single step therefore wins over an external interrupt, and the
external handler is not single-stepped (PRM 9-14, PDF 176; PRM C-2, PDF 328).

INT n clears TF before the handler (B-2 stepping onward, real and protected
mode): no single-step trap follows INT n; the pushed FLAGS keep the old TF
(ERR B-2/B-3 sheet p.5; C-2 information p.4; PRM 9-14, PDF 176, "INT
instructions ... do clear TF"). INT 3 and a taken INTO are forms of the same
instruction (PRM B-48, PDF 256) and behave the same; an INTO not taken is an
ordinary instruction, with its trap. One text disagrees: PRM C-2 item 12 (PDF
328) says that a handler invoked by INT is single-stepped, which describes
the steppings before B-2. That item also names the handler of an instruction
exception, where the CPU keeps the trap. Bench: `sim/rules_tb.sv`.

## Masking

| # | Fact | Source |
| --- | --- | --- |
| M1 | INTR is level-sensitive and recognized at an instruction boundary when IF = 1; it starts two INTA cycles. | HWR 3-11, 3-21 (PDF 61, 71) |
| M2 | NMI is edge-triggered (low to high), latched, cannot be disabled; low for 4 clocks before and high for 4 after. Recognized at an instruction boundary. | HWR 3-12 (PDF 62) |
| M3 | After NMI is recognized, NMI and the processor extension segment overrun interrupt are masked until the first IRET; one further NMI is remembered. | PRM 9-3 (PDF 165); PRM C-3 (PDF 329) |
| M4 | Any interrupt or exception clears IF in real mode (INTR masked until IRET or STI). Real mode INT also clears TF. | HWR 3-11 (PDF 61); PRM B-48 (PDF 256) |
| M5 | MOV SS and POP SS inhibit all interrupts, NMI included, until after the next instruction. | PRM B-73 (PDF 281); PRM B-83 (PDF 291) |
| M6 | NMI and INTR are not recognized during the internal reset. | HWR 3-67 (PDF 117) |
| M7 | Shutdown: entered on a fault while invoking the double-fault handler; signalled as HALT with A1 = 0; left by NMI (stays in protected mode) or RESET. | PRM 9-10 (PDF 172); PRM 11-7 (PDF 193) |

## Double fault (protected mode)

Two faults in one instruction where the first is #0, #10, #11, #12 or #13
give #8 with error code 0; no #8 while invoking handlers for 1, 2, 3, 4, 5,
6, 7, 9 and 16 (PRM 9-10, PDF 172; PRM B-8, PDF 216). A fault while
invoking #8 shuts the CPU down.
