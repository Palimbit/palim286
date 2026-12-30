# palim286

License: GPL-3.0-or-later.

An 80286-compatible CPU for FPGA, written from the Intel and AMD documents and
designed as the real chip: its bus cycle, its four units, its 6-byte prefetch
queue and its instruction timing.

Status: experimental, in use. It runs real and protected mode and is the
processor of the Olivetti PCS 286 core, where it starts MS-DOS on the board.
`COMPACT_CPU` gives a smaller version of the same processor for small FPGAs. The
tests compare it with the documents and with captures of a real 80286 made by
others; the remaining differences are open issues. Its timing has not been
compared with a real machine.

## Version

0.1.0

The tag `v0.1.0` of this repository marks the commit of this version. Its RTL is
the one of commit `b08f509` of `palim286-dev`, the development repository.

## How it was made

This core/component was made with generative AI through agentic development:
AI coding agents did the work under the author's direction.

It is experimental and not production-ready, and comes with no warranty or
liability.
