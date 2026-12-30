# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (c) 2026 rtzor (Palimbit)
#
# Script microcode of the palim286 execution unit (real address and
# protected virtual address modes): the bus requests, waits for read data and jumps of each clock k of an
# instruction (k = 2 is the first clock after the instruction is taken).
#
# A request made in clock k starts its Ts in clock k+1 (spec/bus.md, "Data
# transfers"); the script holds at a clock while its request is not
# accepted or the read data it waits for has not arrived. The word is read
# with the address of the next script and clock, loaded on cpu_ce, so the
# ROM address is a processor register. Conditions that depend on registers
# or on the bus stay in logic (rtl/palim286_exec.sv): the guards below, the
# repeat set-up and string faults, the interrupt delay, shutdown, the jump
# clock of short jumps, the last write of a shift to memory, POPA's last
# read and ENTER.
# Assemble: python tools/ucode/uasm.py ucode/script.uc rtl/palim286_srom.sv rtl/palim286_srom.svh

rom srom 10 script

# request and its kind (memory read/write, I/O read/write, halt, shutdown)
field req 1
field kind 3 prefix=SK_ MR=1 MW=2 IR=3 IW=4 HALT=5 SHUT=6
# address: segment base, IDT base, zero, descriptor table (the GDT or LDT of
# the selector, the IDT for a gate, the TSS for its stack pointers) or the
# stack being left by a call to an inner level; segment; offset register
field bk 3 prefix=SBK_ SEG=0 IDT=1 ZERO=2 DT=3 OSS=4
field seg 2 prefix=SSG_ ESEG=0 SS=1 SSEG=2 ES=3
field os 3 prefix=SOS_ EA=0 SP=1 SI=2 DI=3 DX=4 TB=5 TD=6 VEC=7
# offset constant, -16..15
field oc 5
# operand size: the instruction's, word, opcode bit 0, byte
field word 2 prefix=SW_ W=0 ONE=1 OP0=2 ZERO=3
# LOCK: none, the instruction's for its read, always, the prefix
field lock 2 prefix=SL_ NO=0 RD=1 ONE=2 IL=3
# a string write that follows its read at once
field fwd 1
# write data and its register
# TSW: a word of a task switch, by the count (state saved in the TSS, the
# back link, the access byte of the old TSS with the busy bit cleared)
field ds 4 prefix=SDS_ TB=0 TC=1 DIN=2 IPN=3 CS=4 F=5 RET=6 REG=7 DT=8 ESC=9 IP0=10 EA=11 ESEG=12
  ERR=13 AR=14 TSW=15
field di 3
# jump; fj: far, with a new CS
field jmp 1
field fj 1
field jip 2 prefix=SJI_ TB=0 DIN0=1 DIN1=2 GOFF=3
field jsel 2 prefix=SJS_ TC=0 DIN1=1 DIN2=2 GSEL=3
# wait for read response number wn
field wt 1
field wn 2
# guard of the request: a word at offset FFFFh (#13 instead, see the
# script side effects), SP at FFFFh, operand pointer of 4 bytes past FFFCh
field gd 3 prefix=SG_ NONE=0 WFF=1 SPFF=2 EAFF=3 EAFD=4 OPFF=5 SIFF=6 DIFF=7
# the last request of the instruction (LOCK, spec/bus.md)
field lr 1

default req=0 kind=MR bk=SEG seg=ESEG os=EA oc=0 word=ZERO lock=NO fwd=0 ds=TB
  di=0 jmp=0 fj=0 jip=TB jsel=TC wt=0 wn=0 gd=NONE lr=0

# ------------------------------------------------------------ scripts
script NONE 8          # no bus work after the first clock
script RM_RD 8         # ModRM operand read
script RM_WR 8         # ModRM operand write
script RM_RW 8         # read, ALU, write back
script XCHG 8
script PUSH 8
script PUSHM 8         # PUSH r/m
script POP 8           # POP r16, sreg, POPF, LEAVE, POP r/m register form
script POPM 8          # POP r/m memory form
script RET 16
script JMP 0           # short and near jumps: jump clock in logic
script JMPF 8
script CALL 8          # CALL rel16, CALL r16
script CALLF 16
script CALLM 16        # CALL m16
script JMPM_R 8
script JMPM 8          # JMP m16
script LXS 16          # LES LDS BOUND: two words
script CALLFM 16
script JMPFM 16
script RETF 16
script IRET 16
script INT 32 koff=16  # interrupts and exceptions: pushes from clock 20
script HLT 8
script IN 8
script OUT 8
script PUSHA 32
script POPA 32
script SHF 8           # shift/rotate memory: last write in logic
script MULDIV 8        # MUL/IMUL/DIV/IDIV memory operand
script MOVS 8
script MOVS_REP 8
script STOS 8
script LODS 8
script SCAS 8
script CMPS 16
script INS 8
script INS_REP 8
script OUTS 8
script ENTER 0         # in logic: depends on the nesting level
script LDESC_S 8       # SGDT SIDT
script LDESC_L 16      # LGDT LIDT
script ESC_R 16 koff=4  # ESC without an 80287: the processor extension port writes
script ESC_M 16 koff=12
script DLD 16 koff=2   # protected mode: descriptor read and accessed bit (checks in logic)
script PINT 32 koff=16 # protected mode: interrupt and exception pushes after the gate
script PFAR 32         # protected mode: far JMP, CALL, RET, IRET after their descriptors
script PTSK 32         # protected mode: task switch
script LDALL 16        # LOADALL (spec/loadall.md)
script ESC_AX 16 koff=4 # FNSTSW AX: ESC_R and the read of the status word

# ------------------------------------------------------------ ModRM forms
at RM_RD 2 : req=1 kind=MR seg=ESEG os=EA word=W lock=IL gd=WFF
at RM_RD 5 : wt=1 wn=0
at RM_WR 2 : req=1 kind=MW seg=ESEG os=EA word=W ds=TB gd=WFF lock=IL
at RM_RW 2 : req=1 kind=MR seg=ESEG os=EA word=W lock=IL gd=WFF
at RM_RW 5 : wt=1 wn=0
at RM_RW 6 : req=1 kind=MW seg=ESEG os=EA word=W ds=TC lock=IL
at XCHG 2 : req=1 kind=MR seg=ESEG os=EA word=W lock=ONE gd=WFF   # LOCK is implicit
at XCHG 4 : req=1 kind=MW seg=ESEG os=EA word=W ds=TB lock=ONE
at XCHG 5 : wt=1 wn=0

# ------------------------------------------------------------ stack
at PUSH 2 : req=1 kind=MW seg=SS os=SP oc=-2 word=ONE ds=TB lock=IL
at PUSHM 2 : req=1 kind=MR seg=ESEG os=EA word=ONE gd=EAFF lock=IL
at PUSHM 5 : wt=1 wn=0
at PUSHM 6 : req=1 kind=MW seg=SS os=SP oc=-2 word=ONE ds=DIN lock=IL
at POP,POPM,RET 2 : req=1 kind=MR seg=SS os=SP word=ONE gd=SPFF lock=IL
at POP,POPM,RET 5 : wt=1 wn=0
at POPM 6 : req=1 kind=MW seg=ESEG os=EA word=ONE ds=TC lock=IL gd=EAFF
at RET 7 : jmp=1 jip=DIN0

# ------------------------------------------------------------ transfers
at JMPF 6 : jmp=1 fj=1 jip=TB jsel=TC
at CALL 2 : jmp=1 jip=TB
at CALL 4 : req=1 kind=MW seg=SS os=SP oc=-2 word=ONE ds=IPN lock=IL
at CALLF 4 : req=1 kind=MW seg=SS os=SP oc=-2 word=ONE ds=CS lock=IL
at CALLF 8 : jmp=1 fj=1 jip=TB jsel=TC
at CALLF 10 : req=1 kind=MW seg=SS os=SP oc=-2 word=ONE ds=IPN lock=IL
at CALLM 2 : req=1 kind=MR seg=ESEG os=EA word=ONE gd=EAFF lock=IL
at CALLM 4 : req=1 kind=MW seg=SS os=SP oc=-2 word=ONE ds=IPN lock=IL
at CALLM 5 : wt=1 wn=0
at CALLM 7 : jmp=1 jip=DIN0
at JMPM_R 2 : jmp=1 jip=TB
at JMPM 2 : req=1 kind=MR seg=ESEG os=EA word=ONE gd=EAFF lock=IL
at JMPM 5 : wt=1 wn=0
at JMPM 6 : jmp=1 jip=DIN0
at LXS,CALLFM,JMPFM 2 : req=1 kind=MR seg=ESEG os=EA word=ONE gd=EAFD lock=IL
at LXS,CALLFM,JMPFM 4 : req=1 kind=MR seg=ESEG os=EA oc=2 word=ONE lock=IL
at LXS,CALLFM,JMPFM 7 : wt=1 wn=1
at CALLFM 7 : req=1 kind=MW seg=SS os=SP oc=-2 word=ONE ds=CS lock=IL
at CALLFM 10 : jmp=1 fj=1 jip=DIN0 jsel=DIN1
at CALLFM 12 : req=1 kind=MW seg=SS os=SP oc=-2 word=ONE ds=IPN lock=IL
at JMPFM 10 : jmp=1 fj=1 jip=DIN0 jsel=DIN1
at RETF 2,4 : req=1 kind=MR seg=SS os=SP word=ONE lock=IL
at RETF 2 : gd=SPFF
at RETF 7 : wt=1 wn=1
at RETF 10 : jmp=1 fj=1 jip=DIN0 jsel=DIN1
# IRET reads FLAGS first, then IP and CS (from the SP taken at dispatch)
at IRET 3 : req=1 kind=MR seg=SS os=TB oc=4 word=ONE lock=IL
at IRET 5 : req=1 kind=MR seg=SS os=TB oc=0 word=ONE lock=IL
at IRET 7 : req=1 kind=MR seg=SS os=TB oc=2 word=ONE lock=IL
at IRET 10 : wt=1 wn=2
at IRET 13 : jmp=1 fj=1 jip=DIN1 jsel=DIN2

# ------------------------------------------------------------ interrupts (spec/exceptions.md)
# FLAGS, CS, IP pushed; vector read from the IDT; shutdown when the IDT
# limit is too small for #8 (in logic)
at INT 20 : req=1 kind=MW seg=SS os=SP oc=-2 word=ONE ds=F lock=IL
at INT 22 : req=1 kind=MW seg=SS os=SP oc=-2 word=ONE ds=CS lock=IL
at INT 24 : req=1 kind=MW seg=SS os=SP oc=-2 word=ONE ds=RET lock=IL
at INT 26 : req=1 kind=MR bk=IDT os=VEC oc=0 word=ONE lock=IL
at INT 28 : req=1 kind=MR bk=IDT os=VEC oc=2 word=ONE lock=IL
at INT 29 : wt=1 wn=1
at INT 32 : jmp=1 fj=1 jip=DIN0 jsel=DIN1

# ------------------------------------------------------------ halt, I/O
at HLT 2 : req=1 kind=HALT bk=ZERO
at IN 2 : req=1 kind=IR bk=ZERO os=EA word=OP0 lock=IL
at IN 5 : wt=1 wn=0
at OUT 2 : req=1 kind=IW bk=ZERO os=EA word=OP0 ds=REG di=0 lock=IL

# ------------------------------------------------------------ PUSHA, POPA
# PUSHA: the lowest address first: DI, SI, BP, SP (as taken), BX, DX, CX, AX
at PUSHA 2 : req=1 kind=MW seg=SS os=TB oc=-16 word=ONE ds=REG di=7 lock=IL
at PUSHA 4 : req=1 kind=MW seg=SS os=TB oc=-14 word=ONE ds=REG di=6 lock=IL
at PUSHA 6 : req=1 kind=MW seg=SS os=TB oc=-12 word=ONE ds=REG di=5 lock=IL
at PUSHA 8 : req=1 kind=MW seg=SS os=TB oc=-10 word=ONE ds=TB di=4 lock=IL
at PUSHA 10 : req=1 kind=MW seg=SS os=TB oc=-8 word=ONE ds=REG di=3 lock=IL
at PUSHA 12 : req=1 kind=MW seg=SS os=TB oc=-6 word=ONE ds=REG di=2 lock=IL
at PUSHA 14 : req=1 kind=MW seg=SS os=TB oc=-4 word=ONE ds=REG di=1 lock=IL
at PUSHA 16 : req=1 kind=MW seg=SS os=TB oc=-2 word=ONE ds=REG di=0 lock=IL
# POPA: AX first, then from the lowest address: DI, SI, BP, (SP), BX, DX, CX;
# with LOCK only the first two reads are locked
at POPA 2 : req=1 kind=MR seg=SS os=TB oc=14 word=ONE lock=IL
at POPA 4 : req=1 kind=MR seg=SS os=TB oc=0 word=ONE lock=IL
at POPA 6 : req=1 kind=MR seg=SS os=TB oc=2 word=ONE
at POPA 8 : req=1 kind=MR seg=SS os=TB oc=4 word=ONE
at POPA 10 : req=1 kind=MR seg=SS os=TB oc=6 word=ONE
at POPA 12 : req=1 kind=MR seg=SS os=TB oc=8 word=ONE
at POPA 14 : req=1 kind=MR seg=SS os=TB oc=10 word=ONE
at POPA 16 : req=1 kind=MR seg=SS os=TB oc=12 word=ONE

# ------------------------------------------------------------ shifts, multiply, divide
at SHF 2 : req=1 kind=MR seg=ESEG os=EA word=W lock=IL gd=WFF
at SHF 5 : wt=1 wn=0
at MULDIV 2 : req=1 kind=MR seg=ESEG os=EA word=OP0 gd=OPFF lock=IL
at MULDIV 5 : wt=1 wn=0

# ------------------------------------------------------------ strings
# a repeated MOVS/INS writes as soon as its read is done
at MOVS,MOVS_REP 2 : req=1 kind=MR seg=SSEG os=SI word=OP0 lock=IL
at MOVS 5 : wt=1 wn=0
at MOVS 6 : req=1 kind=MW seg=ES os=DI word=OP0 ds=DIN lock=IL gd=DIFF
at MOVS_REP 4 : req=1 kind=MW seg=ES os=DI word=OP0 fwd=1 lock=IL gd=DIFF
at STOS 2 : req=1 kind=MW seg=ES os=DI word=OP0 ds=REG di=0 lock=IL
at LODS 2 : req=1 kind=MR seg=SSEG os=SI word=OP0 lock=IL
at LODS 5 : wt=1 wn=0
at SCAS 2 : req=1 kind=MR seg=ES os=DI word=OP0 lock=IL
at SCAS 5 : wt=1 wn=0
# CMPS reads the destination first; a word operand at offset FFFFh
# after the first transfer faults in place of its request (gd)
at CMPS 2 : req=1 kind=MR seg=ES os=DI word=OP0 lock=IL
at CMPS 4 : req=1 kind=MR seg=SSEG os=SI word=OP0 lock=IL gd=SIFF
at CMPS 7 : wt=1 wn=1
at INS,INS_REP 2 : req=1 kind=IR bk=ZERO os=DX word=OP0 lock=IL
at INS 5 : wt=1 wn=0
at INS 6 : req=1 kind=MW seg=ES os=DI word=OP0 ds=DIN lock=IL gd=DIFF
at INS_REP 4 : req=1 kind=MW seg=ES os=DI word=OP0 fwd=1 lock=IL gd=DIFF
at OUTS 2 : req=1 kind=MR seg=SSEG os=SI word=OP0 lock=IL
at OUTS 4 : req=1 kind=IW bk=ZERO os=DX word=OP0 fwd=1 lock=IL

# ------------------------------------------------------------ descriptor tables
at LDESC_S 2 : req=1 kind=MW seg=ESEG os=EA oc=0 word=ONE ds=DT lock=IL
at LDESC_S 4 : req=1 kind=MW seg=ESEG os=EA oc=2 word=ONE ds=DT lock=IL
at LDESC_S 6 : req=1 kind=MW seg=ESEG os=EA oc=4 word=ONE ds=DT lock=IL
at LDESC_L 2 : req=1 kind=MR seg=ESEG os=EA oc=0 word=ONE lock=IL
at LDESC_L 4 : req=1 kind=MR seg=ESEG os=EA oc=2 word=ONE lock=IL
at LDESC_L 6 : req=1 kind=MR seg=ESEG os=EA oc=4 word=ONE lock=IL
at LDESC_L 9 : wt=1 wn=2

# the last request of each script: LOCK is off on it (only the first half
# of a split word stays locked after an earlier request); RET and JMP near
# through memory end with the jump, not with their read
at RM_RD 2 : lr=1
at RM_WR 2 : lr=1
at RM_RW 6 : lr=1
at XCHG 4 : lr=1
at PUSH 2 : lr=1
at PUSHM 6 : lr=1
at POP 2 : lr=1
at POPM 6 : lr=1
at CALL 4 : lr=1
at CALLF 10 : lr=1
at CALLM 4 : lr=1
at LXS 4 : lr=1
at JMPFM 4 : lr=1
at CALLFM 12 : lr=1
at RETF 4 : lr=1
at IRET 7 : lr=1
at INT 28 : lr=1
at IN 2 : lr=1
at OUT 2 : lr=1
at PUSHA 16 : lr=1
at POPA 16 : lr=1
at MULDIV 2 : lr=1
at MOVS 6 : lr=1
at MOVS_REP 4 : lr=1
at STOS 2 : lr=1
at LODS 2 : lr=1
at SCAS 2 : lr=1
at CMPS 4 : lr=1
at INS 6 : lr=1
at INS_REP 4 : lr=1
at OUTS 4 : lr=1
at LDESC_S 6 : lr=1
at LDESC_L 6 : lr=1

# ------------------------------------------------------------ ESC
# With MSW.EM = 0 the processor hands the instruction to the processor
# extension: the opcode word {ModRM, opcode} to port 00F8h, then the address
# of the instruction (IP of its first prefix, CS) and, for a memory operand,
# its offset and segment value to port 00FCh. The ports come from the vector
# register (3Eh, shifted by two). Captured on the SST v1_real_mode D8 tests,
# with no 80287 (no operand transfer, BUSY inactive).
at ESC_M 15 : req=1 kind=IW bk=ZERO os=VEC oc=0 word=ONE ds=ESC
at ESC_M 18 : req=1 kind=IW bk=ZERO os=VEC oc=4 word=ONE ds=IP0
at ESC_M 20 : req=1 kind=IW bk=ZERO os=VEC oc=4 word=ONE ds=CS
at ESC_M 22 : req=1 kind=IW bk=ZERO os=VEC oc=4 word=ONE ds=EA
at ESC_M 24 : req=1 kind=IW bk=ZERO os=VEC oc=4 word=ONE ds=ESEG
# a register operand: the three writes back to back, earlier
at ESC_R 7 : req=1 kind=IW bk=ZERO os=VEC oc=0 word=ONE ds=ESC
at ESC_R 9 : req=1 kind=IW bk=ZERO os=VEC oc=4 word=ONE ds=IP0
at ESC_R 11 : req=1 kind=IW bk=ZERO os=VEC oc=4 word=ONE ds=CS
# FNSTSW AX (DF E0): the same writes, then the status word read from port
# 00FAh into AX before the next instruction (PRM 2-17, 2-49). The clock of
# the read is not documented: it follows the last write.
at ESC_AX 7 : req=1 kind=IW bk=ZERO os=VEC oc=0 word=ONE ds=ESC
at ESC_AX 9 : req=1 kind=IW bk=ZERO os=VEC oc=4 word=ONE ds=IP0
at ESC_AX 11 : req=1 kind=IW bk=ZERO os=VEC oc=4 word=ONE ds=CS
at ESC_AX 13 : req=1 kind=IR bk=ZERO os=VEC oc=2 word=ONE
at ESC_AX 16 : wt=1 wn=0

# ------------------------------------------------------------ descriptors (PRM 7.4, 9.1)
# clock 2: the selector checks (logic); then the three words of a
# descriptor: limit, base 15-0, access byte and base 23-16, checked in
# clock 9 (logic), which goes on to clock 10, the write of the access byte
# (accessed bit, or the busy bit of a TSS), only when it changes.
at DLD 3 : req=1 kind=MR bk=DT os=TD oc=0 word=ONE
at DLD 5 : req=1 kind=MR bk=DT os=TD oc=2 word=ONE
at DLD 7 : req=1 kind=MR bk=DT os=TD oc=4 word=ONE
at DLD 9 : wt=1 wn=2
at DLD 10 : req=1 kind=MW bk=DT os=TD oc=5 word=ZERO ds=AR

# protected mode interrupt (PRM 9.2): clock 20 hands over to the gate read
# (DLD, in logic), which comes back at clock 21 with the gate and its code
# segment checked. FLAGS, CS, IP, then the error code of the exceptions that
# have one (logic skips clock 27 otherwise), then the jump through the gate.
# an interrupt to an inner level first pushes the old SS and SP (kept in the
# temporaries TB and TC) on the new stack, in clocks 32 and 34; logic goes
# on at 21
at PINT 32 : req=1 kind=MW seg=SS os=SP oc=-2 word=ONE ds=TB lock=IL
at PINT 34 : req=1 kind=MW seg=SS os=SP oc=-2 word=ONE ds=TC lock=IL
at PINT 21 : req=1 kind=MW seg=SS os=SP oc=-2 word=ONE ds=F lock=IL
at PINT 23 : req=1 kind=MW seg=SS os=SP oc=-2 word=ONE ds=CS lock=IL
at PINT 25 : req=1 kind=MW seg=SS os=SP oc=-2 word=ONE ds=RET lock=IL
at PINT 27 : req=1 kind=MW seg=SS os=SP oc=-2 word=ONE ds=ERR lock=IL
at PINT 30 : jmp=1 fj=1 jip=GOFF jsel=GSEL

# protected mode far transfers (PRM CALL, JMP, RET, IRET): logic enters at
# the clock of the case once the target descriptor (and, for a privilege
# change, the new stack) is checked and loaded.
#   2: the jump (JMP, RET and IRET to the same level, and after the new stack
#      of RET and IRET to an outer level)
#   4-8: CALL: CS, the jump, IP
#   10-18: CALL through a gate to an inner level: old SS and SP on the new
#      stack, then each parameter read from the old stack (TD) and pushed;
#      logic goes on at 4
#   20-25: RET and IRET to an outer level: SP and SS read from the stack
at PFAR 2 : jmp=1 fj=1 jip=GOFF
at PFAR 4 : req=1 kind=MW seg=SS os=SP oc=-2 word=ONE ds=CS lock=IL
at PFAR 6 : jmp=1 fj=1 jip=GOFF
at PFAR 8 : req=1 kind=MW seg=SS os=SP oc=-2 word=ONE ds=IPN lock=IL lr=1
at PFAR 10 : req=1 kind=MW seg=SS os=SP oc=-2 word=ONE ds=TB lock=IL
at PFAR 12 : req=1 kind=MW seg=SS os=SP oc=-2 word=ONE ds=TC lock=IL
at PFAR 14 : req=1 kind=MR bk=OSS os=TD word=ONE lock=IL
at PFAR 17 : wt=1 wn=0
at PFAR 18 : req=1 kind=MW seg=SS os=SP oc=-2 word=ONE ds=DIN lock=IL
at PFAR 20 : req=1 kind=MR seg=SS os=SP word=ONE lock=IL
at PFAR 22 : req=1 kind=MR seg=SS os=SP oc=2 word=ONE lock=IL
at PFAR 25 : wt=1 wn=1

# task switch (PRM 8.3, SWITCH_TASKS on B-12, B-13): logic enters at 4 once
# the new TSS descriptor is checked (and marked busy unless IRET), or at 24
# for IRET with NT = 1.
#   4-5: the state of the old task saved in its TSS (offsets 14-40: IP,
#      FLAGS, AX-DI, ES, CS, SS, DS), one word per pass (logic counts)
#   6: CALL and interrupts: the back link (the old TSS selector) written in
#      the new TSS
#   8-12: JMP and IRET: the access byte of the old TSS descriptor read and
#      written back with the busy bit cleared
#   14: TR loaded (logic); 16-18: the new state read (offsets 14-42), then
#      the LDT, SS, CS, DS and ES descriptors (DLD, chained by logic)
#   20: an exception with an error code pushes it on the new stack
#   22: the jump to the new CS:IP
#   24-27: IRET: the back link read from the current TSS
at PTSK 4 : req=1 kind=MW bk=DT os=TD word=ONE ds=TSW
at PTSK 6 : req=1 kind=MW bk=OSS os=TD word=ONE ds=TSW
at PTSK 8 : req=1 kind=MR bk=DT os=TD oc=4 word=ONE
at PTSK 11 : wt=1 wn=0
at PTSK 12 : req=1 kind=MW bk=DT os=TD oc=5 word=ZERO ds=TSW
at PTSK 16 : req=1 kind=MR bk=DT os=TD word=ONE
at PTSK 20 : req=1 kind=MW seg=SS os=SP oc=-2 word=ONE ds=ERR lr=1
at PTSK 22 : jmp=1 fj=1 jip=GOFF
at PTSK 24 : req=1 kind=MR bk=DT os=TD word=ONE
at PTSK 27 : wt=1 wn=0

# LOADALL (0F 05, spec/loadall.md): 51 word reads from physical 000800h
# (logic sets the offset to 0800h and stores each word as it arrives).
#   2-3: the 27 words at 800h-835h (MSW, TR, FLAGS, IP, LDT, DS, SS, CS, ES and
#      the registers), one per pass; logic counts
#   4-9: each 6-byte cache entry at 836h-865h (ES, CS, SS, DS, GDTR, LDT, IDTR,
#      TSS) read as a descriptor is: limit, base 15-0, then the access byte
#      and base 23-16; logic steps the offset by 6
#   10: the wait for the last word and the remaining clocks of the count
#   12: the jump to the loaded CS:IP, with the loaded CS cache
at LDALL 2 : req=1 kind=MR bk=ZERO os=TD word=ONE
at LDALL 4 : req=1 kind=MR bk=ZERO os=TD oc=4 word=ONE
at LDALL 6 : req=1 kind=MR bk=ZERO os=TD oc=0 word=ONE
at LDALL 8 : req=1 kind=MR bk=ZERO os=TD oc=2 word=ONE
at LDALL 12 : jmp=1 fj=1 jip=GOFF jsel=GSEL
