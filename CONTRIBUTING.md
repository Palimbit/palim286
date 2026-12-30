# Contributing to palim286

palim286 is meant to be an 80286 designed as the real chip, not an 8086 or a
386 adapted to look like one. If you want to change it, these are the rules
the project follows.

## What the design aims for

The reference part is an AMD 80286-12 of 1990, the one fitted to the Olivetti
PCS 286. The CPU has to be small and close timing with margin, so it uses one
clock domain with clock enables, avoids combinational loops and long
combinational paths, and keeps its state resettable. It also follows the chip
wherever that is feasible: the Ts/Tc bus cycle with address pipelining and
READY, the separate bus, instruction, execution and address units, the 6-byte
prefetch queue, and the clock counts of the Intel tables. Where it departs
from the real chip, the departure is a decision and is written down as one.

## Sources

The CPU is clean-room work, written from documents: Intel's 80286 Hardware
Reference (210760) and Programmer's Reference (210498), the AMD 80286 data
sheet, and the errata. Please do not open, read or compare against another CPU
core or emulator while you work on it. That includes CoreMach, BluMach, 86Box,
PCem, MAME, ao486, z8086, any other 80286 core, and the internals of the
earlier 286 core of this same project. The exceptions are palim8086 and
palim386sx, which were also written from documents and may be reused as long
as the behaviour stays that of an 80286.

The expected values in the tests come from documents and from the
SingleStepTests captures of a real 80286, never from another implementation.

## Before you send a change

Say how you checked it, and keep simulation, fit and timing, and tests on a
physical board apart, because one does not prove the others. A new version of
the CPU goes into a machine core only after it passes every test that the
previous one passed there.

The RTL and the original tools are GPL-3.0-or-later, `Copyright (c) 2026 rtzor
(Palimbit)`. BIOS images, fonts, disks, data sheets and test vector files stay
out of the repository, and so do local paths, user names and personal data.
