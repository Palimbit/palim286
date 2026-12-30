# 80286 local bus

Source: HWR chapter 3 unless stated. `HWR 3-n` is PDF page 50 + n.
Each entry: what the chip does, the page, and how a bench can see it
(`SST` = per-cycle capture, `board` = only on the real machine, `doc` = only
the document, nothing to compare against yet).

## Units

| # | Fact | Source | Seen by |
| --- | --- | --- | --- |
| U1 | Four units working in parallel: Bus Unit (BU), Instruction Unit (IU), Execution Unit (EU), Address Unit (AU). | HWR 3-2 (PDF 52) | doc |
| U2 | BU prefetches into a 6-byte queue; on a control transfer it resets the queue and fetches from the new address at once. | HWR 3-2, 3-3 (PDF 52-53) | SST |
| U3 | IU decodes from the prefetch queue into a 3-deep queue of decoded instructions. | HWR 3-3 (PDF 53) | doc |
| U4 | AU translates logical to physical addresses and checks protection, with a register (descriptor) cache. | HWR 3-3 (PDF 53) | doc |
| U5 | Real mode uses a 20-bit physical address; A23-A20 "must be ignored" by the system in real mode. The CPU forms base (24 bit) + offset, so real-mode addresses can exceed 1 MB (no 8086 wrap). | HWR 3-3 (PDF 53); PRM C-3 (PDF 329) | SST |

## Bus states

| # | Fact | Source | Seen by |
| --- | --- | --- | --- |
| B1 | States: Ti (idle), Ts (send status), Tc (perform command), Th (hold). Each state is one processor clock, two CLK cycles (phase 1, phase 2). | HWR 3-17, 3-18 (PDF 67-68) | SST |
| B2 | A bus cycle is one Ts followed by one or more Tc. At full speed the bus alternates Ts, Tc: one word every two clocks. | HWR 3-18 (PDF 68) | SST |
| B3 | After Tc the bus goes straight to Ts (back to back) or to Ti. | HWR 3-18 (PDF 68) | SST |
| B4 | Address pipelining: address, M/IO and COD/INTA for a cycle are driven from phase 2 of the state before its Ts; S1/S0 from phase 1 of Ts; status removed at the start of the first Tc; at phase 2 of Tc the address lines change to the next cycle. | HWR 3-18..3-21 (PDF 68-71) | SST |
| B5 | READY is sampled at the end of each Tc; READY high (inactive) adds another Tc. | HWR 3-19, 3-21 (PDF 69, 71) | SST |
| B6 | BHE is driven at the start of Ts with the status; low means D15-D8 is used. | HWR 3-18, 3-21 (PDF 68, 71) | SST |
| B7 | Write data is driven from phase 2 of Ts and held into phase 2 of the following Ts or Ti. | HWR 3-21 (PDF 71) | SST |
| B8 | If HOLD arrives while in Tc, one Ti precedes Th. In Th address, data and status float and HLDA is high. Rules: section "Hold". | HWR 3-18 (PDF 68) | bench |

## Cycle types

Status decoding: `bus_status.json` (HWR Table 3-1, 3-5, PDF 55).

| # | Fact | Source | Seen by |
| --- | --- | --- | --- |
| C1 | Six operations: memory read, memory write, I/O read, I/O write, interrupt acknowledge, halt/shutdown. Code fetch is a memory read with COD/INTA high. | HWR 3-5, 3-18 (PDF 55, 68) | SST |
| C2 | HALT and SHUTDOWN: S1 = S0 = 0, COD/INTA = 0, M/IO = 1; A1 = 1 halt, A1 = 0 shutdown. No ALE, no READY needed. | HWR 3-23 (PDF 73); DS 2-93 (210253-018, PDF 34); PRM 9-10, 11-7 (PDF 172, 193) | SST (halt) |
| C3 | In halt the CPU serves PEREQ and HOLD and leaves halt on NMI, RESET, processor extension segment overrun or INTR with IF = 1. In shutdown only NMI or RESET; INTR is ignored. | HWR 3-23 (PDF 73); PRM 11-7 (PDF 193) | board |

## Interrupt acknowledge

| # | Fact | Source | Seen by |
| --- | --- | --- | --- |
| I1 | Two back-to-back INTA cycles. From phase 2 of the state before the first, address lines float and M/IO = COD/INTA = 0. | HWR 3-21 (PDF 71); DS 2-92, 2-93 Figure 30 (210253-018, PDF 33-34) | SST if captured |
| I2 | LOCK is active at the Ts of both cycles (B-2 stepping on): the first is locked to the second, the second to the next cycle, the first push of the interrupt. | C-2 information p.4; B-2/B-3 sheet p.5; DS 2-93 Figure 30 note 4 (PDF 34); AMD 1-101 (PDF 110) | bench |
| I3 | Each INTA cycle has two Tc: the bus controller holds READY high for the first (8259A pulse width). Both INTA cycles end with READY. | HWR 3-22 (PDF 72); DS 2-92 and Figure 30 notes 2, 3 (PDF 33-34) | board (82284/82288) |
| I4 | Three Ti are inserted between the two INTA cycles. | HWR 3-23 (PDF 73) | SST if captured |
| I5 | The vector is read from D7-D0 at the end of the second cycle; at least five Ti follow; the CPU drives the bus again from phase 2 of the last Ti. | HWR 3-23 (PDF 73) | SST if captured |
| I6 | NMI has a fixed vector 2 and no INTA cycles. | HWR 3-12 (PDF 62); PRM 9-3 (PDF 165) | SST |

Note: I3's two Tc come from READY, not from the CPU: HWR 3-22 ("READY is
high to force a second Tc state") and DS 2-92 ("The second INTA bus
operation must always have at least one extra Tc state added via logic
controlling READY"), with Figure 30 notes 2 and 3 (a wait state in each
cycle). The CPU ends each INTA cycle on READY, like a read.

LOCK in the INTA sequence depends on the stepping. The C-2 information
package (p.4 item 2) and the B-2/B-3 sheet (p.5) say it in so many words:
from the B-2 stepping on LOCK is active in both INTA cycles, on earlier
steppings only in the first, and "LOCK asserted means lock this cycle to the
next bus cycle", which locks the two cycles to the first push of the interrupt. DS
Figure 30 note 4 ("LOCK is also active for the second INTA cycle", 2-93, PDF 34;
handbook PDF 255) and the AMD data sheet ("For Interrupt-Acknowledge cycles,
Lock will be active for each cycle", AMD 1-101, PDF 110) agree. The texts that
give the first cycle only (HWR 3-21 to 3-23; DS 2-92 and AMD 1-104, "during Ts of
the first INTA bus operation") describe the earlier steppings. The CPU
follows the B-2 and later parts; the reference part is of 1990.

HOLD: DS 2-92 and AMD 1-104 say that it is not honored until the end of the
second INTA cycle; with the second cycle locked to the next, it waits for the
first push. In protected mode the cycle that follows the acknowledge is the
read of the gate, not a push: the CPU ends the locked run there (the
definition of LOCK), and whether the chip holds the bus up to the push is
`unknown`. `sim/inta_tb.sv` checks both points.

## Bus usage priorities

HWR Table 3-3, 3-24 (PDF 74), highest first:

1. A transfer that asserts LOCK, explicitly (LOCK prefix) or implicitly
   (descriptor access, INTA sequence, XCHG with memory).
2. The second byte transfer of a word at an odd address, or the second
   transfer of a processor extension data channel transfer.
3. HOLD.
4. PEREQ (processor extension data channel).
5. EU data transfer.
6. Prefetch.

## Prefetch

| # | Fact | Source | Seen by |
| --- | --- | --- | --- |
| P1 | A prefetch is requested when at least 2 of the 6 queue bytes are empty. | HWR 3-24 (PDF 74) | SST |
| P2 | Prefetches are words, whatever the alignment of the CS base; a control transfer to an odd physical address fetches one byte first. | HWR 3-24 (PDF 74) | SST |
| P3 | Prefetching stops when the IU places a control transfer or HLT in its queue. | HWR 3-24 (PDF 74) | SST |
| P4 | Real mode: up to six bytes past the end of the code segment may be fetched. Protected mode: no prefetch beyond the segment, never a segment-overrun exception from prefetch; #GP(13) only when executing past the last full instruction. A last byte at an even address is fetched as a word and the extra byte ignored. | HWR 3-24, 3-25 (PDF 74-75) | SST (real) |
| P5 | Prefetch cycles run back to back with other cycles, no idle clock. | HWR 3-25 (PDF 75) | SST |
| P6 | The EU inhibits prefetching two clocks before any data transfer. | HWR 3-24 (PDF 74) | SST |
| P7 | An invalid opcode is not detected by prefetching, only when executed. | PRM 9-10 (PDF 172) | SST |
| P8 | LOCK never goes active during a prefetch. | PRM C-2 (PDF 328) | SST |

## Data transfers

| # | Fact | Source | Seen by |
| --- | --- | --- | --- |
| D1 | Data has priority over prefetch when both are ready, but does not abort a started prefetch. | HWR 3-25 (PDF 75) | SST |
| D2 | One write is buffered (address and data); a second write waits until the buffer empties. | HWR 3-25 (PDF 75) | SST |
| D3 | Data reads and writes, and string and I/O transfers, run back to back with no idle states. | HWR 3-25 (PDF 75) | SST |
| D4 | A word at an odd address is two byte transfers (priority 2 above). | HWR 3-24, 3-26 (PDF 74, 76) | SST |
| D5 | Data channel (80287) transfers are words, indivisible, at least two cycles; odd memory words take three cycles. | HWR 3-25, 3-26 (PDF 75-76) | board |
| D6 | 80287 ports are I/O 00F8h-00FFh, generated by the CPU for ESC instructions. | HWR 6-3 (PDF 213); PRM C-3 (PDF 329) | doc |

## LOCK

| # | Fact | Source | Seen by |
| --- | --- | --- | --- |
| L1 | LOCK means "lock this cycle to the next"; it is not asserted on the last cycle of a locked group (differs from the 8086). | PRM C-3 (PDF 329) | SST |
| L2 | XCHG with memory always asserts LOCK, with or without the prefix. | PRM C-2 (PDF 328); PRM B-68 (PDF 276) | SST |
| L3 | Implicit LOCK: descriptor accesses and INTA. | HWR 3-24 (PDF 74) | SST (INTA) |
| L4 | In protected mode the LOCK prefix is #GP(0) when CPL > IOPL. | PRM B-68 (PDF 276) | doc |

LOCK prefix by instruction class, from the SST v1_real_mode captures (tests
with F0 among the first three bytes, up to 500 per form; L = LOCK active at
Ts, b = BHE active, c = code fetch). The rule of L1 applied to the data
transfers of one instruction: each transfer is locked to the next, so every
transfer but the last is locked, both halves of a split word included; of
the last transfer, only the first half of a split word is locked, and only
when an earlier transfer of the instruction exists. An instruction with a
single transfer runs unlocked. RET, RET imm and JMP near through memory end
with the jump, so their read is locked. Code fetches are never locked (P8).

| Class | Captured (most frequent) | Forms |
|---|---|---|
| ALU m,r and XCHG (read, write) | `RL W`; `RL RLb WL Wb` | 01 09 87 |
| Read only (ALU r,m, CMP, TEST, MOV r,m, POP r/seg, LODS) | `R`; `R Rb` | 0B 13 38 39 3A 85 8B 58 1F 07 AD |
| Write only (STOS) | `W`; `W Wb` | AB |
| PUSH mem / POP mem | `RL W`, `RL RLb W` / `RL W`, `RL WL Wb` | FF.6 8F |
| RET, RET imm, JMP near mem | `RL c`; `RL RLb c` | C3 C2 FF.4 |
| RETF, IRET, JMP far mem | `RL R c`; `RL RL R c` | CB CA CF FF.5 |
| CALL near mem, CALL far, CALL far mem | `RL W c`; `WL c W c`; `RL RL WL c W c` | FF.2 9A FF.3 |
| INT3, INT n (and the INT of an exception) | `WL WL WL RL R c` | CC CD 62 |
| MOVS, CMPS | `RL W`; `RL RLb RL Rb` | A5 A7 |
| REP MOVS, INS, OUTS | `RL WL RL WL ... RL W`: one locked run over the whole repetition | A4 A5 6C-6F |
| REP CMPS | `RL R RL R ...`: each iteration on its own | A6 A7 |
| REP STOS, LODS, SCAS | unlocked | AA-AF |
| POPA | first two reads locked, the rest unlocked | 61 |
| ENTER, level 2 or more | first push unlocked, the frame copies locked, the last push unlocked | C8 |
| Exception from the instruction (#0, #6, #13) | sequence unlocked; the #5 of BOUND stays locked | 62 8D 8F C4 |

ESC (D8-DF) with MSW.EM = 0 and TS = 0, captured on the SST v1_real_mode D8
tests (1000 of 1000 reproduced), with no 80287 attached: the processor
writes the word {ModRM, opcode} to port 00F8h, then to port 00FCh the IP of
the instruction (its first prefix) and CS and, for a memory operand, the
operand offset and segment value; there is no operand transfer and no
register changes. A memory operand at offset FFFFh raises #13 before the
writes. With EM = 1 or TS = 1 the ESC raises #7 (spec/exceptions.md).
With an 80287 the same writes start its instruction; the operand words then
move through the data channel (next section).

LOCK REP MOVS, INS and OUTS hold the bus for all N transfers (HWR Table 3-5,
3-65, PDF 115: 6 + 2N(4 + 2W1) CLK), so a HOLD waits for the end of the string.
An interrupt still enters between iterations (PRM B-93, PDF 301), and ends
the run; the LOCK of the last transfer before it is not captured (`unknown`).
Bench: `sim/rules_tb.sv`.

A jump inside an instruction (CALL far, CALL far mem) ends the locked run:
a split push after the jump is not locked. An interrupt taken between
instructions runs unlocked (no capture).

## Processor extension

Pins `busy_n_i` (BUSY#), `error_n_i` (ERROR#), `pereq_i` (PEREQ) and
`peack_n_o` (PEACK#), as on the chip (DS 3-64, handbook PDF 225; HWR 6-1 to
6-6, PDF 211-216). Tied to 1, 1 and 0 (the chip's pull-ups) the CPU runs as
without them: no wait, no #16, no data channel. Inputs are sampled on
`cpu_ce_i`. Bench: `tools/sim/npx_bench.py` with the port model
`sim/npx287_model.sv`.

| # | Fact | Source | Seen by |
| --- | --- | --- | --- |
| X1 | Before an ESC the CPU waits while BUSY is active, except FNINIT (DB E3), which must reset a busy 80287. WAIT waits while BUSY is active. | HWR 6-2, 6-4 (PDF 212, 214); PRM 9-11 (PDF 173) | bench |
| X2 | BUSY is tested at the clock the instruction starts its work and then every 5 clocks, the 5n of FWAIT 3+5n; the wait can be interrupted, the instruction runs again after the interrupt. | PRM 2-36 (PDF 428); DS 3-64 (PDF 225) | bench |
| X3 | Once BUSY is inactive, ERROR active raises #16 at the ESC or WAIT. Not tested by FNCLEX, FNINIT, FSETPM (DB E2-E4), FNSTSW AX (DF E0), FNSTCW, FNSTSW, FNSTENV, FNSAVE (D9/DD memory, REG 6, 7); nor by WAIT with MSW.EM = 1. | PRM B-9 (PDF 217); PRM 287 part 3-4 (PDF 448) | bench |
| X4 | A memory ESC checks the first operand word before the port writes: real mode offset FFFFh; protected mode segment not readable (load) or not writable (store), or the word past the limit (above it for expand-down): #13, #12 through SS. | PRM B-9 (PDF 217); 287 DS 3-127 (PDF 288) | bench |
| X5 | The data channel then carries the operand: for each PEREQ, a memory read and an I/O write of 00FAh (load) or an I/O read of 00FAh and a memory write (store), at the address the CPU set up from the ESC (segment base, offset, step 2). Direction: store for odd opcodes with ModRM REG 2, 3, 6, 7. | HWR 6-4 to 6-6 (PDF 214-216); DS 3-93 (PDF 254) | bench |
| X6 | A transfer is indivisible: two cycles, three when the memory word is odd, back to back. Each cycle but the last is LOCKed (Table 3-5, "locked automatically"; L1). PEACK# is active from the Ts to the end of the first cycle only. The second cycle keeps the address and the direction the transfer started with, also when BUSY ended after the first one and the next ESC has set up the channel. | HWR 3-25, 3-26, 3-65 (PDF 75-76, 115); HWR 6-5 (PDF 215) | bench |
| X7 | Priority: after LOCKed runs, the second half of an odd word and HOLD; before EU data and prefetch. No new transfer from an INTA request to the end of the sequence. The CPU serves PEREQ in halt. | HWR Table 3-3 (PDF 74); HWR 3-23 (PDF 73) | bench |
| X8 | A later word whose offset passes the limit (or FFFFh) is not transferred: interrupt 9 (segment overrun), taken at the next instruction boundary after NMI and before INTR and masked like NMI until IRET, the saved IP that of the next instruction. The channel stays closed until the next memory ESC. | PRM 9-10, 9-11 (PDF 172-173); DS 3-82 (PDF 243) | bench |
| X9 | FNSTSW AX (DF E0): the port writes, then one I/O read of 00FAh whose word goes to AX before the next instruction. | PRM 2-17, 2-49 (PDF 407, 439) | bench |

Not set by the documents and chosen as the minimal reading (findings
`unknown`): the clock of the #16 (two clocks after the BUSY test, as an
exception from the ESC); BUSY waits for the no-wait forms other than
FNINIT; the #9 return address (DS 3-82 against PRM 5-7); the #12/#13
choice for an SS operand; the protected mode checks of FLDENV and FRSTOR
past their first word (left to the 80287 and #9); the clock of the 00FAh
read of FNSTSW AX (script ESC_AX, clock 13). Data synchronisation (PRM
2-49) relies on the 80287 raising PEREQ before the next instruction: in
this core PEREQ must be active by the fourth processor clock after the
last 00FCh write ends.

## Hold

Pins `hold_i` (HOLD) and `hlda_o` (HLDA), active high (DS 3-64, handbook PDF
225). Tied to 0, HOLD changes nothing: every output is, clock by clock, the
one of the CPU without the pins (`tools/sim/lockstep.py`). Benches:
`sim/hold_tb.sv`, and the SST, protected mode and processor extension benches
with `--hold`. The clocks below were read from HWR Figure 3-63 (3-62, PDF
112), Figure 3-64 (3-63, PDF 113) and Figure 3-65 (3-64, PDF 114), which
agree with DS Figure 29 (210253-018 2-91, PDF 32).

| # | Rule | Source |
| --- | --- | --- |
| H1 | HOLD is sampled at the clock edge that starts each bus state. | HWR 3-61, 3-64, Figure 3-65 (PDF 111, 114) |
| H2 | A sampled HOLD is granted where a cycle could start (a Ti, or the last Tc of a cycle), except: before the second half of a split word; before the next data cycle of a locked run (LOCK prefix, XCHG, descriptor accesses); before the second operation of a data channel transfer; from the request of an interrupt acknowledge to the start of the cycle that follows it, the first push (I2). | HWR Table 3-3, 3-24 (PDF 74); PRM C-2, C-3 (PDF 328-329) |
| H3 | HOLD goes before PEREQ, EU data and prefetch: once it is granted none of them starts a cycle. | HWR Table 3-3 (PDF 74) |
| H4 | The grant is one Ti, then Th. HLDA rises at the start of Th; no cycle runs in Th. From the sample of HOLD to HLDA: two clocks at least (Figure 3-63: 2 1/2 from an asynchronous HOLD). | HWR 3-18 (PDF 68), Figure 3-63 (PDF 112), 3-64 (PDF 114) |
| H5 | In Th the EU, the IU and the queues keep running; an EU request waits. | HWR 3-63 (PDF 113) |
| H6 | HLDA falls one clock after the edge that samples HOLD low, and a waiting cycle starts its Ts one clock later (Figure 3-64). With no cycle waiting the bus stays idle. | HWR 3-63, Figure 3-64 (PDF 113), 3-64 (PDF 114) |
| H7 | HOLD is served in halt and shutdown. | HWR 3-23 (PDF 73) |
| H8 | An interrupt acknowledge requested in Th, or in the Ti of a grant, starts after the hold. | HWR 3-23 (PDF 73) |
| H9 | RESET ends a hold. The board keeps HOLD low during RESET and for 34 CLK (17 processor clocks) after it. | DS 3-91 (PDF 252) |

A locked run ends with its last data cycle, with a jump (RET: the locked
read, then the fetch at the target) or with the instruction, so that a fault
or a jump never leaves HOLD waiting. A code fetch between two locked data
cycles does not end it. The chip also locks its descriptor accesses (L3); this
CPU does not drive LOCK for them (`spec/protected.md`), so a HOLD can be
granted between them.

Under HOLD the data cycles of a program are the same and in the same order;
the code fetches between them are not, because the queue empties while the
bus is held and the EU goes on. Nor is the order between data channel
transfers and EU cycles, nor the instruction at which interrupt 9 is taken.

Not set by the documents and chosen as the minimal reading (findings
`unknown`): the Ti before Th also from an idle bus (it gives the 2 1/2
clocks of HWR 3-64 as the minimum); an interrupt acknowledge goes before a
HOLD sampled at the same clock with the bus idle; no new halt cycle after a hold
taken in halt; a HOLD withdrawn before HLDA gives no grant.

## Reset

| # | Fact | Source | Seen by |
| --- | --- | --- | --- |
| R1 | After RESET: FLAGS 0002h, MSW FFF0h, IP FFF0h, CS F000h base FF0000h, DS/SS/ES 0000h base 000000h, limits FFFFh, IDT base 000000h limit FFFFh. | HWR Table 3-6, 3-67 (PDF 117); PRM Table 5-3, 5-7 (PDF 107-108) | SST |
| R2 | The first fetch is from FFFFF0h; CS base stays FF0000h (A23-A20 high on CS cycles) until the first far JMP or CALL. | HWR 3-67 (PDF 117); PRM C-3 (PDF 329) | board |
| R3 | RESET high at least 16 processor clocks; at least 38 CLK of internal activity after RESET falls before the first bus cycle; NMI and INTR not recognized during that time. The CPU does the 38 CLK (below); the length of RESET is the board's. | HWR 3-67 (PDF 117); DS 3-65 (handbook PDF 226) | bench; board |
| R4 | Bus signal levels during RESET: HWR Table 3-7, 3-68 (PDF 118). | HWR 3-68 | board |

The CPU counts 19 whole processor clocks from the fall of RESET, whatever
the phase of `cpu_ce_i`, and starts the first fetch at the next one: 19 to 20
clocks, against "a minimum of 38 CLK" (HWR 3-67), "approximately 38 CLK" (DS
3-65) and "approximately 50" (AMD 1-72); the exact clock is `unknown`. An NMI
edge in that time is lost; an NMI still active at the end counts as an edge
then (the documents do not say). HOLD may rise 34 CLK after RESET (H9), so it can be
granted before the first fetch. A test load ends the count. Bench:
`sim/rules_tb.sv`.

Open: the IDT limit after reset. HWR Table 3-6 gives FFFFh; PRM C-1 (PDF 327)
says "the default limit after reset is 3FFH". Both are Intel; the AMD data
sheet may settle it. Recorded as a finding.

## Mapping to the PCS 286 contract

The board consumes the bus through `bus_valid_o`, `bus_phase_o`
(1 = Ts, 2 = Tc), `bus_kind_o` (0 code, 1 memory read, 2 memory write, 3 I/O
read, 4 I/O write, 5 halt, 6 shutdown; 7 is not used), `bus_be_o` (1 low
byte, 2 high byte, 3 word), `bus_addr_o[23:0]`, `ready_i`. The contract
carries the Ts/Tc sequence but not phase-2 address pipelining, which the
board does not observe.

- Halt and shutdown (C2): a cycle of kind 5 or 6, one Ts and one Tc, with
  A1 as on the chip and no transfer. It does not wait for `ready_i`; a
  board may answer READY to it, and that READY is ignored. `halted_o` and
  `shutdown_o` give the state as levels.
- Interrupt acknowledge (I1-I5): two INTA cycles outside `bus_valid_o`,
  once the bus is idle. Each cycle is one Ts (`inta_valid_o` low) and then
  Tc states with `inta_valid_o` high until `inta_ready_i` is high with
  `cpu_ce_i` (the READY of the cycle). `inta_cycle_o` is 0 in the first
  cycle and 1 in the second; `intr_vector_i` is read with the `inta_ready_i`
  of the second. `lock_o` is high at the Ts of each cycle. Three idle
  clocks lie between the cycles; the first push of the interrupt starts its
  Ts six clocks after the second cycle ends (five idle clocks). No
  prefetch starts from the request to the end of the sequence. Bench:
  `sim/inta_tb.sv`.
- `error_i` is unused and reserved. The 80286 has no bus error input; its
  ERROR pin is the processor extension error input (PRM 5-7 (PDF 107);
  HWR 6-3 (PDF 213)). A board that refuses an access stops the CPU itself.
- Processor extension: `busy_n_i`, `error_n_i`, `pereq_i` are inputs
  synchronous to `clk_i`, sampled with `cpu_ce_i`; `peack_n_o` is valid with
  the Ts of a channel transfer. A board without an 80287 ties them to 1, 1,
  0. A board with one decodes I/O 00F8h-00FFh to it (the CPU uses 00F8h,
  00FAh, 00FCh), presents BUSY# as the 80287 gives it or through a latch
  (the PCS286 holds BUSY in its gate array until OUT 00F0h), and routes
  ERROR# either to `error_n_i` (#16) or, as the PCS286 does, to IRQ13 with
  `error_n_i` tied high. Section "Processor extension".
- Hold: `hold_i` is synchronous to `clk_i` and sampled with `cpu_ce_i`;
  `hlda_o` comes from a processor register. While `hlda_o` is high
  `bus_valid_o` is low and no INTA cycle runs. The board raises `hold_i`
  again only after `hlda_o` has fallen, and drives the bus only while
  `hlda_o` is high. A board without another bus master ties `hold_i` to 0.
  Section "Hold".

## Processor clock and fabric clock

Decision of 2026-12-02. One `cpu_ce_i` pulse is one 80286 processor
clock (CLK/2 of the real chip). Every processor register updates only on a
`cpu_ce_i` pulse, and the pulses come at most once every `CE_RATIO` fabric
clocks (parameter of `pcs286_palim286`, default 4; today 48 MHz fabric,
12 MHz processor). A path from one processor register to another therefore
has the whole processor clock: `rtl/palim286.sdc` constrains those paths as
multicycle, setup `CE_RATIO` and hold `CE_RATIO - 1`, with
`palim286_ce_ratio` and `palim286_path` set by the project. Paths from and
to the board (the ports, and the pulse spacing check) keep one fabric clock.

- The microcode ROMs of the execution unit (`ucode/dispatch.uc` and
  `ucode/script.uc`, assembled by `tools/ucode/uasm.py` into
  `rtl/palim286_drom.sv`, `rtl/palim286_srom.sv` and the array
  `rtl/palim286_srom.svh` included by the execution unit) are M9K read
  ports that load their address on `cpu_ce_i` from the next value of
  processor state (the next head of the decoded queue; the next script and
  clock number), so their address register is one more processor register.
  It has no reset (an M9K cannot clear it synchronously); the word is not
  used before the first `cpu_ce_i` after reset.
  The assembler also writes the same words as memory initialization files
  (`rtl/palim286_drom.mif`, `rtl/palim286_srom.mif`) named by the
  `ram_init_file` attribute of each array; the `initial` block is for
  simulation only. A compiled design takes new ROM contents with
  `quartus_cdb <project> -c <revision> --update_mif` and `quartus_asm`,
  without a new fit.
- An entry of the decoded queue for an instruction without a ModRM byte
  carries ModRM 0 (the decoder clears it on each push and on a flush), so
  the dispatch address of such an instruction does not depend on the
  instruction before it.
- `timing_overrun_o` pulses for one fabric clock when a `cpu_ce_i` pulse
  comes sooner than `CE_RATIO` fabric clocks after the previous one.
- `tools/timing/check_ce.py` checks in the RTL that every processor register
  updates only on cpu_ce; `tools/timing/check_multicycle.tcl` checks on a
  fitted project that the multicycle set holds exactly the processor
  registers and that the path relationships are `CE_RATIO` periods inside the
  processor and one period at its boundary.
- `COMPACT_CPU = 2` keeps state in block RAM and shares adders by reaching
  them at different fabric clocks of a processor clock. The bus and the
  instruction clock counts are the same. It asks more of the board:
  - `CE_RATIO` 8 or more, and never fewer than 8 fabric clocks between two
    `cpu_ce_i` pulses, each one fabric clock wide (e.g. 96 MHz for a 12 MHz
    processor). An enable that averages less than 8 does not work.
  - `reset_n_i` low for at least 16 fabric clocks: reset writes the entries
    of the block RAMs one by one.
  - `palim286_ce_ratio` 8 (the parameter's value) and `palim286_share` 1
    before `rtl/palim286.sdc` is read, and `palim286_path`.
  - `cpu_ce_i` from a register of the fabric clock: its path has one clock.
    `ready_i`, `run_i`, `intr_i` and `nmi_i` go through the execution unit;
    in a slow device they need two: registered, stable from two fabric
    clocks before the `cpu_ce_i` edge, with a multicycle of 2 (hold 1) from
    those registers in the board's own constraints.
  - `segments_o` unconnected (a copy of the selectors in registers exists
    only for it) and the `test_*` ports tied off.
  - The `.mif` files of `rtl/`, `palim286_dromd.mif` and
    `palim286_sromd.mif` among them, where the project finds them.
  - `tools/timing/check_share.tcl` checks its constraints on a fitted
    project, in place of `check_multicycle.tcl`.
- Timing goal: the processor paths close with margin for a 25 MHz processor
  clock (40 ns, e.g. 100 MHz fabric with `CE_RATIO` 4). The instruction
  clock counts do not depend on the frequency.
