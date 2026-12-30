# Benches

All benches drive the CPU through the PCS 286 CPU contract: module
`pcs286_palim286`, one `cpu_ce_i` pulse per 80286 processor clock, the Ts/Tc
bus (`bus_valid_o`, `bus_phase_o` 1 = Ts, 2 = Tc, `bus_kind_o`,
`bus_be_o`, `ready_i`), and the `test_*` ports to load an initial state.
Capture data and generated vectors are never written inside the repository;
every tool takes a `--work` directory outside it.

Tools: Icarus Verilog 13.0 (`iverilog -g2012`, `vvp`), the reference
version for every result in this repository, and Python 3 standard library.
Set `PALIM_IVERILOG_HOME` to the Icarus 13 prefix (the directory holding
`bin/iverilog`; on Windows the `ucrt64` directory of the MSYS2 package
`mingw-w64-ucrt-x86_64-iverilog` 13.0) and, on Windows,
`PALIM_TOOLCHAIN_BIN` to an MSYS2 `ucrt64/bin` directory for its runtime
libraries. The tools print a warning when another version is found.
The CPU files carry `` `timescale 1ns/1ps``, the same as the benches, so
the compile order does not matter.
Every bench has the parameters `COMPACT_CPU` (the processor variant, default
0) and `CE_DIV` (fabric clocks per processor clock); the tools set them with
`--compact` and `--ce-div`, a direct `iverilog` run with
`-P<bench>.COMPACT_CPU=1`. Every bench must pass with the variants 0 and 1,
and with 2 at `CE_DIV` 8 or more (`--compact 2 --ce-div 8`).

## SST bench (`sst_tb.sv`, `tools/sim/run_sst.py`)

Runs SingleStepTests 80286 captures (MOO files, read by `tools/sst/moo.py`)
processor clock by processor clock: T-state, and on Ts the address, cycle
kind, byte enables and LOCK; on write Tc the data; then registers, flags
with the undefined ones masked (capture metadata) and memory. Revoked tests
are skipped. `--notrace` checks the final state only.

    python3 tools/sim/run_sst.py --captures CAPTURES/v1_real_mode \
        --work WORK --dut rtl/*.sv --forms 00 F6.1 --count 50

Contract choices the bench fixes (from `spec/bus.md`):

- HALT is `bus_kind_o` 5, SHUTDOWN 6, both with A1 as on the chip, and
  neither waits for READY; INTA is two cycles on `inta_valid_o` /
  `inta_cycle_o` (`spec/bus.md`, mapping to the contract).
- `bus_addr_o` is the byte address; `bus_be_o` 1 = low byte, 2 = high byte,
  3 = word, as A0/BHE on the chip.
- Address pipelining (address of the next cycle during Tc) is not compared:
  the contract does not carry it.

## Interrupt acknowledge bench (`inta_tb.sv`)

Real mode, IF = 1, a run of NOPs; INTR rises and an interrupt controller
model answers each INTA cycle with one wait state. Checks the two INTA
cycles (`inta_cycle_o` 0 then 1), LOCK at the Ts of both and none in the
pushes, HOLD granted only after the first push, no bus cycle during the acknowledge, three idle clocks between the cycles, five idle
clocks before the first push, the frame and the jump through the vector,
and a HALT cycle that ends without READY (`spec/bus.md` C2, I1-I5). Ends
with `RESULT PASS` or `RESULT FAIL`.

    iverilog -g2012 -Irtl -s inta_tb -o WORK/inta.vvp rtl/palim286_pkg.sv         rtl/palim286_drom.sv rtl/palim286_srom.sv rtl/palim286_bus.sv         rtl/palim286_decode.sv rtl/palim286_exec.sv rtl/pcs286_palim286.sv         sim/inta_tb.sv
    vvp -n WORK/inta.vvp

## NMI masking bench (`nmi_tb.sv`)

Real mode, a run of NOPs; an NMI enters a handler that sets IF and runs
NOPs. While it runs, a second NMI edge arrives and INTR rises; the INTR
handler (vector 08h) is an IRET. Checks the interrupt table reads in the
order NMI, vector 08h, NMI (the second NMI waits for the IRET of the INTR
handler), the two INTA cycles, the stack and the final HLT
(`spec/exceptions.md` M3). Ends with `RESULT PASS` or `RESULT FAIL`.

    iverilog -g2012 -Irtl -s nmi_tb -o WORK/nmi.vvp rtl/palim286_pkg.sv         rtl/palim286_drom.sv rtl/palim286_srom.sv rtl/palim286_bus.sv         rtl/palim286_decode.sv rtl/palim286_exec.sv rtl/pcs286_palim286.sv         sim/nmi_tb.sv
    vvp -n WORK/nmi.vvp

## Rules bench (`rules_tb.sv`)

Short directed programs in real mode, one section per rule: `step`, the
single step trap and INT n, INT 3, INTO; `stack`, stack words at offset FFFFh;
`table`, the operand of SGDT, SIDT, LGDT and LIDT at offset FFFFh (all
`spec/exceptions.md`); `lock`, LOCK over a repeated MOVS, INS or OUTS;
`reset`, the first bus cycle after RESET (both `spec/bus.md`). The parameter
`COMPACT` is the `COMPACT_CPU` of the CPU. Ends with `RESULT PASS` or
`RESULT FAIL`.

    iverilog -g2012 -Irtl -s rules_tb -o WORK/rules.vvp rtl/palim286_pkg.sv \
        rtl/palim286_drom.sv rtl/palim286_srom.sv rtl/palim286_bus.sv \
        rtl/palim286_decode.sv rtl/palim286_exec.sv rtl/pcs286_palim286.sv \
        sim/rules_tb.sv
    vvp -n WORK/rules.vvp

## Bus hold bench (`hold_tb.sv`, `hold_agent.sv`)

`hold_agent.sv` is the HOLD source and the checker of the hold rules
(`spec/bus.md`, "Hold"). `hold_tb.sv` runs eight short programs with HOLD
raised at every clock of the run, with 0 and 1 wait states, and compares data
cycles, registers and memory with the run without HOLD; then the clocks of
a grant and of a release, a withdrawn HOLD and HOLD against INTR. Ends with
`RESULT PASS` or `RESULT FAIL`.

    iverilog -g2012 -Irtl -s hold_tb -o WORK/hold.vvp rtl/palim286_pkg.sv         rtl/palim286_drom.sv rtl/palim286_srom.sv rtl/palim286_bus.sv         rtl/palim286_decode.sv rtl/palim286_exec.sv rtl/pcs286_palim286.sv         sim/npx287_model.sv sim/hold_agent.sv sim/hold_tb.sv
    vvp -n WORK/hold.vvp +npx

`run_sst.py --hold SEED [--waits N]`, `pm_bench.py --hold SEED...` and
`npx_bench.py --hold SEED...` run their tests with HOLD at random: the final
state and the order of the data cycles are compared, not the clocks.

## Lockstep (`tools/sim/lockstep.py`)

Two versions of the RTL side by side behind the same contract, every output
compared on every fabric clock; any bench runs on it unchanged.

    git archive COMMIT rtl | tar -x -C REF
    python3 tools/sim/lockstep.py --ref-rtl REF/rtl --rtl rtl --out LS
    python3 tools/sim/run_sst.py --captures CAPTURES/v1_real_mode --work WORK --dut LS/*.sv

## Clock bench (`cpi_tb.sv`, `tools/sim/cpi.py`)

Builds, for each row of `spec/clocks.json` it can encode, a program of 12
identical instructions and HLT, runs it and compares the steady-state
interval between `retired_o` pulses with the table. Options: `--align` (start
offset of the program, 0-3), `--waits` (extra Tc per bus cycle).
`--list` shows the rows it builds and the ones it skips, with the reason.

## Self-check (`tools/sim/selfcheck.py`)

Runs before there is a CPU, on models whose answer is known:

| Model | Bench | Expected |
| --- | --- | --- |
| `stub/pcs286_palim286_replay.sv` (plays the capture back) | SST | pass |
| same, `+mutate_row=2` (wrong address) / `+mutate_reg` (wrong AX) | SST | fail |
| `stub/pcs286_palim286_empty.sv` (does nothing) | SST, CPI | fail |
| `stub/pcs286_palim286_cpi_stub.sv` at the table speed / faster / slower | CPI | pass / fail / fail |
| table-speed stub with a mutated `clocks.json` row | CPI | fail |

It also runs the MOO reader unit tests and reads every local capture file.

These are simulation checks of the benches only. They say nothing about a
CPU's timing closure or its behaviour on the board.

## Protected mode bench (`pm_tb.sv`, `tools/sim/pm_bench.py`)

Directed scenarios, one program each, from the rules of the Programmer's
Reference Manual (`spec/protected.md`): the program enters protected mode
(LGDT, LIDT, LMSW, a short jump), runs a body and halts; the tool checks
registers, selectors, flags and memory (stack frames, error codes, the
accessed bit) against values written from the manual. 1 MB of zero wait
state memory; the clock counts are not checked (SST has no protected mode).

    python3 tools/sim/pm_bench.py --work WORK --dut rtl/*.sv [--only NAME] [--trace]

## Processor extension bench (`npx_tb.sv`, `npx287_model.sv`, `tools/sim/npx_bench.py`)

The protected mode bench's memory and prologue with a model of the 80287
port side on I/O 00F8h-00FFh and the BUSY#, ERROR#, PEREQ, PEACK# pins
(`spec/bus.md`, "Processor extension"). The model has no numerics: it
records the words it receives, sends 0A000h + n for a store, keeps BUSY
for a set time and raises ERROR# on request; it flags commands while busy
and transfers nobody asked for. Scenarios: transfers both ways at even and
odd addresses, in halt, BUSY waits for ESC and WAIT, FNINIT while busy,
#16 at ESC and WAIT, WAIT with EM = 1, the no-wait forms, FNSTSW AX, data
synchronisation of FNSTCW and FLDCW, #13 for the first word and interrupt
9 for a later one in both modes, read-only and expand-down segments, and
INTR during a wait. Every data channel transfer on the bus trace is
checked for PEACK#, LOCK, its cycles and its data.

    python3 tools/sim/npx_bench.py --work WORK --dut rtl/*.sv [--only NAME] [--trace] [--plus ARG...]

`--back-to-back [--quick] [--jobs N]` runs pairs of memory ESCs with no WAIT
between them, a store and then a load or another store: integers of 16, 32
and 64 bits, reals of 32, 64 and 80 bits, BCD, the control word, FSTENV and
FLDENV, FSAVE and FRSTOR. It varies the distance between the two (0 to 7
NOPs), the wait states of the ports and of memory, and the clock at which
BUSY# ends (`+npx_early`: that many clocks after the Ts of the read of the
last word); then an interrupt between the two, whose handler stores and loads
too. Every word must go to its own operand. `--quick` takes one in eleven.
