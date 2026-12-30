# LOADALL (0F 05)

Source: Intel, "Undocumented iAPX 286 Test Instruction" (LOADALL), the copy
in the library record (`LA` below, page numbers as printed). Not in this
repository.

| # | Fact | Source |
| --- | --- | --- |
| A1 | Encoding `0F 05`. | LA p.2 |
| A2 | Loads every register, including MSW, TR, LDTR, GDTR, IDTR and the descriptor caches of ES, CS, SS, DS, LDT and TSS, from 102 bytes at physical 000800h. No descriptor table access and no protection checks on the loaded values. | LA pp.1-3 |
| A3 | Allowed in real mode and at CPL 0 in protected mode; at CPL > 0, #13 with error code 0. | LA p.1 |
| A4 | Cannot leave protected mode: once in protected mode the loaded MSW must have PE = 1. | LA p.2 |
| A5 | Timing: "executes in 195 clocks and performs 51 bus cycles"; the same page also says "requires 190 clocks with no wait states". | LA p.2 |
| A6 | A later segment register load reloads the cache the normal way for the current mode: in real mode base = selector << 4, limit FFFFh, writable data. | LA p.3 |
| A7 | Cache entry, 6 bytes: base (3 bytes, low first), access rights byte (present bit acts as valid: 0 makes any use #13 with error code 0, the load itself does not fault), limit (word). DPL of the SS and CS caches sets CPL. CS may hold a writable data descriptor. | LA p.3 |
| A8 | GDTR and IDTR entries, 6 bytes: base (3 bytes), a byte that should be zero, limit (word). | LA p.3 |

## Memory image (LA p.2)

| Physical address | Register |
| --- | --- |
| 800-805 | none |
| 806-807 | MSW |
| 808-815 | none |
| 816-817 | TR |
| 818-819 | FLAGS |
| 81A-81B | IP |
| 81C-81D | LDT |
| 81E-81F | DS |
| 820-821 | SS |
| 822-823 | CS |
| 824-825 | ES |
| 826-827 | DI |
| 828-829 | SI |
| 82A-82B | BP |
| 82C-82D | SP |
| 82E-82F | BX |
| 830-831 | DX |
| 832-833 | CX |
| 834-835 | AX |
| 836-83B | ES descriptor cache |
| 83C-841 | CS descriptor cache |
| 842-847 | SS descriptor cache |
| 848-84D | DS descriptor cache |
| 84E-853 | GDTR |
| 854-859 | LDT descriptor cache |
| 85A-85F | IDTR |
| 860-865 | TSS descriptor cache |

The image was read from the page image (the text layer of the scan is
unusable from 836h on).

A5 is settled at 195 clocks and 51 bus cycles: no data sheet or erratum
lists LOADALL (AMD, DS -013/-014/-018, ERR), so the memo's headline figure
stands. Open: the order of the 51 bus cycles; only a capture or a board
measurement can settle it. The SST real-mode set does
not include LOADALL.

## Implementation

`script LDALL` (`ucode/script.uc`) makes the 51 word reads; the logic
(`la_step` in `rtl/palim286_exec.sv`) stores each word as it arrives and
makes the checks. No descriptor table is read and nothing loaded is checked.

- Real address mode, or CPL 0 in protected mode; at CPL > 0, #GP(0) before
  any read (A3). No other fault comes from LOADALL itself.
- Bus: the 27 words at 800h-835h in address order (one request every
  second clock, back to back on the bus), then each 6-byte cache entry read
  as a descriptor is: limit (bytes 4-5), base 15-0 (bytes 0-1), access byte
  and base 23-16 (bytes 2-3), so the ES, SS and DS entries take the same
  cache load path as a descriptor load. All reads are physical addresses.
- MSW: bits 3-1 loaded, PE set when the image sets it and never cleared
  (A4); bits 15-4 still read 1. FLAGS as a POPF at CPL 0 would load them in
  the mode after the MSW (NT and IOPL read 0 in real mode).
- DS, SS, ES: selector, base, limit and access byte as in the image. CS:
  selector and cache are loaded by the closing jump, so the queue refills at
  the loaded base + IP in either mode. CPL is the DPL of the CS cache (A7).
- LDTR, TR: selector, base and limit; GDTR, IDTR: base and limit.
- An access byte with bit 7 clear makes every use of that register #GP(0),
  through SS too (A7), with the faulting instruction's CS:IP; the load does
  not fault.
- In real mode a later segment load (MOV, POP, LDS, LES; CS by a far
  transfer) gives base = selector * 16, limit FFFFh and access byte 93h (A6).
- Clocks: 195 with zero wait states (A5). The reads take 102 of them (51
  two-clock cycles, back to back); the clocks still missing are a wait
  after the last read, before the jump, and LOADALL retires at its jump as a far JMP does (the last 5 clocks
  fall after it, `tools/sim/pm_clocks.py` rows `loadall_real`,
  `loadall_pm`). Wait states add to the count.
- `tools/sim/pm_bench.py`: `loadall_real_himem` (an ES cache based at
  110000h read and written with real-mode addressing, CS from its cache
  with selector 3333h, a later MOV ES back to selector * 16, GDTR, MSW,
  FLAGS), `loadall_to_protected`, `loadall_keeps_pe`,
  `loadall_real_reload`, `loadall_invalid_ds`, `loadall_invalid_ss`,
  `loadall_cpl_cache`, `loadall_level3`.

## Readings left open (minimal choice, recorded)

- The order of the 51 bus cycles and where the clocks without a bus cycle
  fall (A5): the RTL reads the image as above and waits at the end.
- CPL: the memo says the DPL fields of the SS and CS caches determine it;
  the RTL takes the DPL of the CS cache and does not use the SS one.
- Real mode after LOADALL: the memo says the limit and access rights of the
  caches are checked in either mode; the RTL keeps the real-mode rules
  (`spec/exceptions.md`, offset FFFFh) in real mode, and applies the loaded
  limits and access bytes once PE is set.
- The access bytes of the LDT and TSS entries are not kept: the LDT is
  usable when its selector is not null, as after LLDT. Byte 3 of the GDTR
  and IDTR entries is ignored.
- The access byte a real-mode load writes is 93h (present, DPL 0, writable
  data, accessed); the memo only says "a writable segment". The CS cache
  after reset stays 9Bh (`protected.md`).
- A single-step trap after LOADALL follows TF as it was before LOADALL.
- The prefetcher may fill the queue from the old CS:IP while LOADALL reads;
  the jump discards it.
