# Reading the Appendix B clock counts

Source: PRM B-6 (PDF 214), "Clocks", unless another page is given.

One clock is one processor clock (CLK/2): a 12 MHz part (24 MHz CLK) runs a
clock in 83.3 ns.

## Labels in `clocks`

| Key | Meaning (PRM B-6) |
| --- | --- |
| `base` | the unlabelled count: register operand; jump taken; real mode |
| `mem` | operand in memory |
| `noj` | conditional jump or interrupt not taken |
| `pm` | protected mode, when it takes longer than real mode |

Rows with only a large number and a `case` (e.g. CALL gate, task switch) are
protected-mode cases; the `case` text names which.

## Adders that apply to every count

| Adder | Source |
| --- | --- |
| +1 clock for base + index + displacement addressing (`[BX+SI+d]`, `[BX+DI+d]`, `[BP+SI+d]`, `[BP+DI+d]`) | PRM B-6 (PDF 214) |
| +2 clocks for each 16-bit memory operand at an odd physical address | PRM B-6 |
| +1 clock for each wait state in each memory read | PRM B-6 |
| wait states in memory writes and in instruction fetches "do not necessarily increase execution time" | PRM B-6 |
| real programs average 5-10 % more than the sum, because of instructions that execute faster than they can be fetched | PRM B-6 |

## Adders printed with a table

| Instructions | Adder | Source |
| --- | --- | --- |
| CALL, JMP, RET, IRET, Jcc taken, INT/INTO | +1 clock per byte of the next instruction executed (written `m` below) | PRM B-23, B-51, B-54, B-56, B-94 (PDF 231, 259, 262, 264, 302), B-48 (PDF 256) |
| RCL, RCR, ROL, ROR, SAL, SAR, SHR | +1 clock per bit shifted or rotated (header "Clocks-N") | PRM B-90 (PDF 298), B-97 (PDF 305) |
| INTO | the INT counts plus 1 for the overflow test | PRM B-48 (PDF 256), Operation |
| shift and rotate counts are masked to 5 bits; the longest is 39 clocks | PRM C-2 (PDF 328) |

The Loop and Jcc rows (`8,noj=4`, `7,noj=3`) carry the "taken" count first.

## Variables

| Variable | Meaning | Source |
| --- | --- | --- |
| `X` | number of parameters copied through a call gate | PRM B-23 (PDF 231) |
| `db` in ENTER | nesting level | PRM B-40 (PDF 248) |
| `CX` | repetition count of REP | PRM B-92 (PDF 300) |
| `N` | iterations actually executed (REPE/REPNE) | PRM B-92 (PDF 300) |
| `(2)` after a count | real mode | PRM B-48 (PDF 256) |

## What a test bench can and cannot check

The counts are documented maxima for zero wait states with the instruction
already in the queue. A bench that runs each instruction from a full queue,
with zero wait states and even operands, can compare the EU time to `base` or
`mem` exactly. With prefetch effects, the bus captures (SST) are the
reference and the table is a lower bound plus the `m` adder.
