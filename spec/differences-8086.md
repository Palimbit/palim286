# 80286 behaviour that differs from the 8086

Decision of 2026-12-02: palim8086 has a clean origin and its pure
functions may be reused, but the CPU must behave as an 80286, never as an
8086. Every difference the documents state is listed here with its source.
Code taken from palim8086 is checked against this table before it is used.

`SST` names the local SingleStepTests 80286 form that exercises the point
(captures of a Harris 80C286-12, CMOS); "not local" means the form exists in
the full test set but is not in the library record yet.

## Documented differences

| # | 8086 | 80286 (real mode) | Source | Evidence |
| --- | --- | --- | --- | --- |
| D1 | Reset to CS:IP = FFFF:0000, address FFFF0h | CS:IP = F000:FFF0, CS base FF0000h: first fetch at FFFFF0h, A23-A20 high on CS cycles until the first far JMP or CALL | PRM C-2 item 7, C-3 hardware 1 (PDF 328-329); HWR 3-67 (PDF 117) | board |
| D2 | 20-bit address, wraps at 1 MB | base (24 bit) + 16-bit offset: FFFF:0010 and up reach above 1 MB; the system forces A20 low to emulate the wrap | PRM C-3 item 16, hardware 2 (PDF 329) | SST (addresses above 1 MB in 00) |
| D3 | PUSH SP pushes the decremented SP | pushes SP as it was before the instruction | PRM B-87 (PDF 295); PRM C-2 item 8 (PDF 328) | SST 54 |
| D4 | shift and rotate counts use all 8 bits of CL or the immediate | count masked to 5 bits (mod 32); longest shift 39 clocks | PRM C-2 item 9 (PDF 328) | SST D2.6, D3.6 (CL not masked by the generator) |
| D5 | divide error saves the address of the next instruction | saved CS:IP points at the DIV/IDIV, prefixes included; the same for every exception | PRM C-1 item 3 (PDF 327); PRM 9-10 (PDF 172) | SST F6.6, F7.6 |
| D6 | IDIV of 80h/8000h quotient raises #0 | IDIV can return the most negative quotient | PRM C-3 item 13 (PDF 329) | SST F6.7, F7.7 (not local) |
| D7 | no exceptions 5-16 | new vectors: 5 BOUND, 6 invalid opcode, 7 ESC/WAIT with EM or TS, 8 IDT limit too small, 9 NPX segment overrun, 13 segment overrun, 16 NPX error | PRM Table C-1 (PDF 327); PRM Table 5-2 (PDF 106) | SST 8D, 8E, 8F, C6, C7, FF.5 (#6); many forms (#13) |
| D8 | a word at offset FFFFh wraps to offset 0 | #13; no bus cycle for the word | PRM B-7 (PDF 215); PRM 5-7 (PDF 107) | SST 01, 03, 17, 85, 87, 89, 8B, A5, ... |
| D9 | no instruction length limit | 10 bytes; only repeated prefixes exceed it | PRM C-2 item 10 (PDF 328); PRM B-9 (PDF 217) | SST C6, C7, EA, F7.1 (all #13) |
| D10 | undefined opcodes execute as something | #6 for undefined first bytes, second bytes after 0Fh, invalid REG extensions, invalid segment registers (MOV CS / POP CS), register operands where memory is required | PRM B-12 (PDF 220); PRM C-2 item 6 (PDF 328); PRM 5-7 (PDF 107) | SST 8D, 8E, 8F, C6, C7, FF.5 |
| D11 | 0Fh is POP CS | 0Fh starts the two-byte opcodes (system instructions) | PRM C-2 item 6 (PDF 328); PRM Appendix B | SST 0Fxx (not local) |
| D12 | the 80186/80286 instructions do not exist | PUSH imm (68, 6A), PUSHA/POPA (60, 61), IMUL imm (69, 6B), shifts by immediate (C0, C1), ENTER/LEAVE (C8, C9), BOUND (62), INS/OUTS (6C-6F); system instructions 0F 00-0F 06 and ARPL (63) | PRM Appendix B (PDF 223-324) | SST 60, 61, 68, 6A, C0.6, C1.6, C8, C9 |
| D13 | single step has lower priority than some external interrupts | single step before NMI and INTR; external handlers are not single-stepped | PRM C-2 item 12 (PDF 328); HWR Table 3-2 (PDF 61); PRM 9-14 (PDF 176) | doc (SST does not exercise TF) |
| D14 | a second NMI can interrupt the NMI handler | NMI (and NPX segment overrun) masked until the first IRET; one NMI remembered | PRM C-3 item 14 (PDF 329); PRM 9-3 (PDF 165) | doc |
| D15 | LOCK active through the whole locked group | LOCK means "lock this cycle to the next": not active on the last cycle of the group; XCHG with memory always locks; never on prefetch | PRM C-2 item 11, C-3 hardware 3 (PDF 328-329) | SST 87 (LOCK pin) |
| D16 | MOV SS / POP SS: (8086 has its own rule) | MOV SS and POP SS inhibit all interrupts, NMI included, until after the next instruction | PRM B-73, B-83 (PDF 281, 291) | doc |
| D17 | 8086 clock counts | different counts (spec/clocks.json); do not reuse 8086 timing | PRM C-1 item 2 (PDF 327) | cpi bench |
| D18 | four-clock bus, multiplexed address/data | two-clock bus (Ts, Tc), separate address and data, pipelined address | PRM C-3 hardware 5 (PDF 329); HWR 3-18 (PDF 68) | SST cycles |
| D19 | 8087 interface through the bus | ESC instructions talk to the 80287 through I/O ports 00F8h-00FFh; ERROR/BUSY pins; WAIT checks MSW | PRM C-3 items 15, 17, hardware 4 (PDF 329); HWR 6-3 (PDF 213) | doc |
| D20 | interrupt table fixed at 0, 256 vectors | real mode IDT base/limit set by LIDT; a vector beyond the limit is #8 | PRM 5-7 (PDF 107); PRM Table C-1 (PDF 327) | doc |
| D21 | the 8086 has no MSW | MSW (PE, MP, EM, TS); FFF0h after reset; SMSW/LMSW | HWR Table 3-6 (PDF 117); PRM B-67, B-103 (PDF 275, 311) | doc |

## Where the documents disagree with each other or with the chip

| # | Point | Readings | Status |
| --- | --- | --- | --- |
| Q1 | Instruction longer than 10 bytes | PRM C-2 (PDF 328): exception 6. PRM B-9 (PDF 217): #GP(13). SST README: #13 ("an errata on the 286"); local captures C6, C7, EA, F7.1: #13. | Follow the chip: #13. |
| Q2 | Invalid REG field of POP mem (8F /1-/7) | PRM C-2 (PDF 328): exception 13. SST 8F: #6 in all 198 invalid cases. | Follow the chip: #6. |
| Q3 | F6 /1, F7 /1 | PRM B-12 (PDF 220) gives `F6 /1` as an example of #6. SST F6.1, F7.1 execute as TEST (no #6; metadata "alias"). | Follow the chip: alias of TEST. |
| Q4 | IDT limit after reset | HWR Table 3-6 (PDF 117): FFFFh. PRM C-1 (PDF 327): 3FFh. AMD 1-84 (PDF 93) and DS -013/-014/-018: base 000000h, "size set to 03FF(H)". | Settled: base 0, limit 03FFh; the HWR value is a document error. |
| Q5 | `D6` (SALC), `C0 /6`, `D0-D3 /6`, `82` | not in Appendix B. SST: D6 sets AL from CF; /6 shifts behave as SAL; 82 is 80. | Follow the chip (SST D6, C0.6, C1.6, D0.6, D1.6, D2.6, D3.6, 82.x). |
| Q6 | FLAGS bits 15-12 in real mode | PRM B-89 (PDF 297): bit 15 undefined, 14 NT, 13-12 IOPL. SST 9D: POPF in real mode leaves bits 15-12 at 0 whatever the popped value (4999 of 4999 tests that check FLAGS); SST 9C: PUSHF stores them as 0. | Settled: in real mode bits 15-12 always read 0. |

## Reuse rule

A function taken from palim8086 is accepted only if none of D1-D21 and
Q1-Q6 touch it, or after it is changed to the 80286 behaviour and the
change is tested against the SST form listed. ALU and flag equations are
checked against PRM Appendix B "Flags Modified/Undefined" and the SST
metadata flag masks, never against palim8086's own benches.
