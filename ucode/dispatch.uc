# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (c) 2026 rtzor (Palimbit)
#
# Dispatch microcode of the palim286 execution unit (real address and
# protected virtual address modes).
#
# One word per instruction form: the opcode, and for grouped opcodes the
# ModRM REG field. The execution unit reads the word of the head of the
# decoded queue in the clock it takes the instruction (its first clock); the
# ROM address register loads the next head on each processor clock, so it is
# a processor register like any other. Conditions that depend on registers,
# the operand form or the bus stay in logic (rtl/palim286_exec.sv).
#
# Clock counts: spec/clocks.json (PRM Appendix B, real mode, register and
# memory forms); the count starts at the first clock of the instruction.
# Assemble: python tools/ucode/uasm.py ucode/dispatch.uc rtl/palim286_drom.sv

rom drom 9

# instruction class: selects the script of the later clocks
field cls 6 prefix=CL_ NONE=0 RM=1 PUSH=2 POP=3 JMP=4 CALL=5 RET=6 RETF=7 IRET=8
  INT=9 STR=10 SHF=11 MUL=12 DIV=13 HLT=14 IN=15 OUT=16 PUSHA=17 POPA=18
  ENTER=19 LXS=20 BOUND=21 JMPM=22 CALLM=23 CALLF=24 ESC=25 DESC=26 POPM=27
  PUSHM=28 XCHG=29 AAM=30 JMPF=31 CALLFM=32 JMPFM=33 LDESC=34
  DLD=35 PFAR=36 PTSK=37 LDALL=38 WAIT=39
# last clock, register form and memory form (31: ends by its script)
field kr 5
field km 5
# invalid forms: #6 always or with a register operand; #7 when the MSW asks
# for it (WAIT: MP and TS; ESC: EM or TS); #0 for AAM 0 (spec/exceptions.md)
field ud 3 prefix=UD_ NO=0 ALL=1 REG=2 WAIT=3 ESC=4 AAM=5 RM=6
# first-clock operation
field fop 6 prefix=FOP_ NONE=0 RMNOW=1 ALU=2 ADJ=3 XCHGR=4 MOVRM=5 MOVI=6
  LEA=7 MOVSEG=8 PUSHRM=9 XCHGAX=10 CBW=11 CWD=12 SAHF=13 LAHF=14 STR=15
  JCC=16 JMPN=17 LOOP=18 JCXZ=19 SHF=20 ENTER=21 LEAVE=22 INT3=23 INTN=24
  INTO=25 AAD=26 SALC=27 CMC=28 CLCSTC=29 CLI=30 STI=31 CLDSTD=32 LMSW=33
  CLTS=34 CNT0=35 LSYS=36 FAR=37 LDALL=38
# ALU operation (palim286_pkg A_*), or the REG field when aopr=1
field aop 4 prefix=AOP_ ADD=0 OR=1 ADC=2 SBB=3 AND=4 SUB=5 XOR=6 CMP=7 INC=8
  DEC=9 NEG=10 NOT=11 PASS=12 TEST=13 ARPL=14
field aopr 1
# writes FLAGS from the ALU
field flwr 1
# destination is a register: register form, memory form
field drr 1
field drm 1
# memory operand read / written (memory form only)
field mrd 1
field mwr 1
# memory form whatever the ModRM byte (instructions without one keep the
# previous instruction's ModRM byte in the decoded entry); DS unless prefixed
field fm 1
# the memory operand is the ALU's second operand
field swap 1
# LOCK prefix applies to the read
field lk 1
# destination is a segment register
field dsr 1
# operand size: opcode bit 0, word, byte, opcode bit 3
field wsel 2 prefix=W_ OP0=0 ONE=1 ZERO=2 OP3=3
# destination register
field dsel 3 prefix=DSEL_ RG=0 RM=1 ROP=2 AX=3 BP=4 SEGOP=5
# first temporary: kept, REG / R/M register (byte or word), immediate,
# segment of the opcode, register of the opcode, FLAGS, segment of REG, MSW,
# SP, SP-2, IP+displacement, R/M word, AL/AX, REG word
field tbs 4 prefix=TBS_ KEEP=0 RG=1 RM=2 IMM=3 SEGOP=4 ROP=5 FLAGS=6 SEGRG=7
  MSW=8 SP=9 SPM2=10 IPIMM=11 RMW=12 AXWB=13 RGW=14 SYS=15
field tcs 2 prefix=TCS_ KEEP=0 IMM=1 DISP=2
# operand offset: ModRM address, immediate, port (DX or imm8), BX+AL
field eas 2 prefix=EAS_ EA=0 IMM=1 PORT=2 XLAT=3
# first-clock ALU operands
field ua 2 prefix=UA_ RM=0 RG=1 AX=2 ROP=3
field ub 2 prefix=UB_ IMM=0 RG=1 RM=2 ONE=3
# a memory or stack request in clock 2: no prefetch starts in that clock
field early 2 prefix=EARLY_ NO=0 MEM=1 YES=2
# script of the later clocks (ucode/script.uc), register form and memory
# form; instructions without a ModRM byte give the same script in both
field ucr 6 scripts=ucode/script.uc
field ucm 6 scripts=ucode/script.uc

default cls=NONE kr=2 km=2 ud=NO fop=NONE aop=PASS aopr=0 flwr=0 drr=0 drm=0
  mrd=0 mwr=0 fm=0 swap=0 lk=0 dsr=0 wsel=OP0 dsel=RM tbs=KEEP tcs=KEEP eas=EA
  ua=RM ub=IMM early=NO ucr=NONE ucm=NONE

group 80 81 82 83 8C 8E 8F C6 C7 F6 F7 FE FF 0F:01 0F:00
ext 0F:06 0F:02 0F:03 0F:05

# ------------------------------------------------------------ invalid
op 0F,26,2E,36,3E,63-67,F0-F3 : ud=ALL          # spec/exceptions.md: #6
0f * : ud=ALL

# ------------------------------------------------------------ ALU r/m,r and r,r/m
# spec/clocks.json ADD..CMP: reg,reg 2; mem,reg 7; reg,mem 7; CMP mem,reg 6
op 00-03,08-0B,10-13,18-1B,20-23,28-2B,30-33,38-3B : cls=RM fop=RMNOW flwr=1
  tbs=RG lk=1 mrd=1 kr=2 km=7 early=MEM
op 00-03 : aop=ADD
op 08-0B : aop=OR
op 10-13 : aop=ADC
op 18-1B : aop=SBB
op 20-23 : aop=AND
op 28-2B : aop=SUB
op 30-33 : aop=XOR
op 38-3B : aop=CMP
# r/m,r: destination R/M; r,r/m: destination REG, memory operand second
op 00,01,08,09,10,11,18,19,20,21,28,29,30,31 : drr=1 mwr=1 dsel=RM ua=RM ub=RG
op 02,03,0A,0B,12,13,1A,1B,22,23,2A,2B,32,33 : drr=1 drm=1 swap=1 dsel=RG ua=RG ub=RM
op 38,39 : dsel=RM ua=RM ub=RG km=6
op 3A,3B : swap=1 dsel=RG ua=RG ub=RM

# TEST r/m,r 2 / 6; MOV r/m,r 2 / 3; MOV r,r/m 2 / 5
op 84,85 : cls=RM fop=RMNOW aop=TEST flwr=1 tbs=RG lk=1 mrd=1 dsel=RM ua=RM ub=RG
  kr=2 km=6 early=MEM
op 88,89 : cls=RM fop=RMNOW tbs=RG lk=1 drr=1 mwr=1 dsel=RM ua=RM ub=RG kr=2 km=3
  early=MEM
op 8A,8B : cls=RM fop=RMNOW tbs=RG lk=1 drr=1 drm=1 mrd=1 swap=1 dsel=RG ua=RG
  ub=RM kr=2 km=5 early=MEM

# ------------------------------------------------------------ ALU acc,imm: 3
op 04,05,0C,0D,14,15,1C,1D,24,25,2C,2D,34,35,3C,3D,A8,A9 : fop=ALU dsel=AX ua=AX
  ub=IMM kr=3 km=3
op 04,05 : aop=ADD
op 0C,0D : aop=OR
op 14,15 : aop=ADC
op 1C,1D : aop=SBB
op 24,25 : aop=AND
op 2C,2D : aop=SUB
op 34,35 : aop=XOR
op 3C,3D : aop=CMP
op A8,A9 : aop=TEST

# ------------------------------------------------------------ segment push/pop
op 06,0E,16,1E : cls=PUSH tbs=SEGOP kr=3 km=3 early=YES     # PUSH sreg 3
op 07,17,1F : cls=POP dsr=1 dsel=SEGOP kr=5 km=5 early=YES  # POP sreg 5
op 27,2F,37,3F : fop=ADJ kr=3 km=3                          # DAA DAS AAA AAS 3

# ------------------------------------------------------------ one-byte register forms
op 40-47 : fop=ALU aop=INC wsel=ONE dsel=ROP ua=ROP ub=ONE  # INC r16 2
op 48-4F : fop=ALU aop=DEC wsel=ONE dsel=ROP ua=ROP ub=ONE  # DEC r16 2
op 50-57 : cls=PUSH tbs=ROP kr=3 km=3 early=YES             # PUSH r16 3
op 58-5F : cls=POP dsel=ROP kr=5 km=5 early=YES             # POP r16 5
op 60 : cls=PUSHA fop=CNT0 tbs=SP kr=17 km=17 early=YES     # PUSHA 17
op 61 : cls=POPA fop=CNT0 tbs=SP kr=19 km=19 early=YES      # POPA 19
op 62 : ud=REG cls=BOUND tbs=RGW kr=13 km=13 early=MEM      # BOUND 13
op 68,6A : cls=PUSH tbs=IMM kr=3 km=3 early=YES             # PUSH imm 3
op 69,6B : cls=MUL tcs=IMM dsel=RG tbs=RMW kr=21 km=24 early=MEM  # IMUL imm 21 / 24
op 6C-6F,A4-A7,AA-AF : cls=STR fop=STR kr=31 km=31 early=YES      # string, by script
op 70-7F : fop=JCC                                          # Jcc 7+m / 3

# ------------------------------------------------------------ group 1: ALU r/m,imm
# reg 3; mem 7; CMP mem 6
op 80-83 : cls=RM fop=RMNOW aopr=1 flwr=1 tbs=IMM dsel=RM drr=1 mrd=1 mwr=1 lk=1
  ua=RM ub=IMM kr=3 km=7 early=MEM
grp 80,81,82,83 7 : drr=0 mwr=0 km=6

# ------------------------------------------------------------ XCHG, MOV forms
op 86,87 : cls=XCHG fop=XCHGR tbs=RG dsel=RG kr=3 km=5 early=MEM  # XCHG 3 / 5
op 8C : cls=RM fop=MOVRM tbs=SEGRG wsel=ONE dsel=RM mwr=1 kr=2 km=3 early=MEM
grp 8C 4-7 : ud=ALL
op 8D : ud=REG fop=LEA dsel=RG kr=3 km=3                    # LEA 3
op 8E : cls=RM fop=MOVSEG dsr=1 dsel=RG drr=1 drm=1 swap=1 wsel=ONE mrd=1 kr=2
  km=5 early=MEM                                            # MOV sreg,r/m 2 / 5
grp 8E 1,4-7 : ud=ALL                                       # CS and REG 4-7: #6
op 8F : cls=POPM dsel=RM kr=5 km=7 early=YES                # POP r/m 5 / 7
grp 8F 1-7 : ud=ALL
op 90-97 : fop=XCHGAX kr=3 km=3                             # XCHG AX,r16 3
op 98 : fop=CBW                                             # CBW 2
op 99 : fop=CWD                                             # CWD 2
op 9A : cls=CALLF fop=FAR tbs=IMM tcs=DISP kr=31 km=31      # CALL far
op 9B : ud=WAIT cls=WAIT kr=7 km=7                          # WAIT 3, as seen 7
op 9C : cls=PUSH tbs=FLAGS kr=3 km=3 early=YES              # PUSHF 3
op 9D : cls=POP dsel=AX flwr=1 kr=6 km=6 early=YES          # POPF 5, as seen 6
op 9E : fop=SAHF                                            # SAHF 2
op 9F : fop=LAHF                                            # LAHF 2
op A0,A1 : cls=RM fm=1 eas=IMM tbs=AXWB dsel=AX mrd=1 drr=1 drm=1 swap=1 kr=5 km=5
  early=YES                                                 # MOV acc,moffs 5
op A2,A3 : cls=RM fm=1 eas=IMM tbs=AXWB dsel=AX mwr=1 kr=3 km=3 early=YES  # MOV moffs,acc 3
op B0-BF : fop=MOVI wsel=OP3 dsel=ROP tbs=IMM               # MOV r,imm 2

# ------------------------------------------------------------ shifts and rotates
# by 1: 2 / 7; by CL or imm8: 5+n / 8+n
op C0,C1,D0-D3 : cls=SHF fop=SHF aopr=1 dsel=RM tbs=RM kr=5 km=8 early=MEM
op D0,D1 : kr=2 km=7

# ------------------------------------------------------------ transfers and the rest
op C2,C3 : cls=RET kr=31 km=31 early=YES
op C4,C5 : ud=REG cls=LXS dsel=RG kr=7 km=7 early=MEM       # LES LDS 7
op C6,C7 : cls=RM fop=MOVRM tbs=IMM dsel=RM mwr=1 kr=2 km=3 early=MEM  # MOV r/m,imm
grp C6,C7 1-7 : ud=ALL
op C8 : cls=ENTER fop=ENTER tbs=SPM2 kr=31 km=31
op C9 : cls=POP fop=LEAVE dsel=BP tbs=SP kr=5 km=5 early=YES  # LEAVE 5
op CA,CB : cls=RETF tbs=SP kr=31 km=31 early=YES
op CC : fop=INT3
op CD : fop=INTN
op CE : fop=INTO kr=3 km=3                                  # INTO not taken 3
op CF : cls=IRET tbs=SP kr=31 km=31 early=YES
op D4 : ud=AAM cls=AAM kr=16 km=16                          # AAM 16
op D5 : fop=AAD kr=14 km=14                                 # AAD 14
op D6 : fop=SALC
op D7 : cls=RM fm=1 mrd=1 drr=1 drm=1 swap=1 wsel=ZERO dsel=AX eas=XLAT kr=5 km=5
  early=YES                                                 # XLAT 5
op D8-DF : ud=ESC cls=ESC kr=15 km=28                       # SST v1_real_mode D8
op E0-E2 : fop=LOOP
op E3 : fop=JCXZ
op E4,E5,EC,ED : cls=IN eas=PORT kr=5 km=5 early=YES        # IN 5
op E6,E7,EE,EF : cls=OUT eas=PORT kr=3 km=3 early=YES       # OUT 3
op E8 : cls=CALL tbs=IPIMM kr=31 km=31
op E9,EB : fop=JMPN
op EA : cls=JMPF fop=FAR tbs=IMM tcs=DISP kr=31 km=31
op F4 : cls=HLT kr=31 km=31
op F5 : fop=CMC
op F8,F9 : fop=CLCSTC
op FA : fop=CLI kr=3 km=3                                   # CLI 3
op FB : fop=STI
op FC,FD : fop=CLDSTD

# ------------------------------------------------------------ group 3
grp F6,F7 0,1 : cls=RM fop=RMNOW aop=TEST flwr=1 tbs=IMM mrd=1 dsel=RM ua=RM ub=IMM
  kr=3 km=6 early=MEM                                       # TEST r/m,imm 3 / 6
grp F6,F7 2,3 : cls=RM fop=RMNOW mrd=1 mwr=1 dsel=RM drr=1 lk=1 kr=2 km=7 early=MEM
grp F6,F7 2 : aop=NOT                                       # NOT 2 / 7
grp F6,F7 3 : aop=NEG flwr=1                                # NEG 2 / 7
grp F6 4,5 : cls=MUL tbs=RM kr=13 km=17 early=MEM           # MUL/IMUL r/m8 13 / 16
grp F7 4,5 : cls=MUL tbs=RM kr=21 km=25 early=MEM           # MUL/IMUL r/m16 21 / 24
grp F6,F7 6,7 : cls=DIV fop=CNT0 tbs=RM kr=31 km=31 early=MEM

# ------------------------------------------------------------ groups 4 and 5
op FE,FF : early=MEM
grp FE,FF 0,1 : cls=RM fop=RMNOW flwr=1 mrd=1 mwr=1 dsel=RM drr=1 lk=1 ub=ONE kr=2
  km=7                                                      # INC DEC r/m 2 / 7
grp FE,FF 0 : aop=INC
grp FE,FF 1 : aop=DEC
grp FE 2-7 : ud=ALL
grp FF 7 : ud=ALL
grp FF 2 : cls=CALLM tbs=RMW kr=31 km=31
grp FF 3 : ud=REG cls=CALLFM kr=31 km=31
grp FF 4 : cls=JMPM tbs=RMW kr=31 km=31
grp FF 5 : ud=REG cls=JMPFM kr=31 km=31
grp FF 6 : cls=PUSHM fop=PUSHRM tbs=RMW kr=3 km=7           # PUSH r/m 3 / 5, as seen 7

# ------------------------------------------------------------ 0F
grp 0F:01 0,2 : ud=REG cls=LDESC kr=31 km=11                # SGDT LGDT: 11 (PRM B-101, B-65)
grp 0F:01 1,3 : ud=REG cls=LDESC kr=31 km=12                # SIDT LIDT: 12
grp 0F:01 4 : cls=RM fop=MOVRM tbs=MSW wsel=ONE dsel=RM mwr=1 kr=2 km=3  # SMSW 2 / 3
grp 0F:01 5,7 : ud=ALL
grp 0F:01 6 : cls=RM fop=LMSW wsel=ONE dsel=AX drr=1 drm=1 swap=1 mrd=1 kr=3 km=6
                                                            # LMSW 3 / 6
# protected mode only (#6 in real mode, PRM 8-66, 8-72, SLDT, STR); SYS is
# the LDTR selector for /0, the TR selector for /1
grp 0F:00 0,1 : ud=RM cls=RM fop=MOVRM tbs=SYS wsel=ONE dsel=RM mwr=1 kr=2 km=3  # SLDT STR 2 / 3
grp 0F:00 2,3 : ud=RM cls=RM fop=LSYS wsel=ONE drm=1 mrd=1 kr=31 km=31          # LLDT LTR 17 / 19
grp 0F:00 4,5 : ud=RM cls=RM fop=LSYS wsel=ONE drm=1 mrd=1 kr=31 km=31          # VERR VERW 14 / 16
grp 0F:00 6,7 : ud=ALL
# LAR LSL 14 / 16: the selector is the R/M operand, the result goes to REG
0f 02 : ud=RM cls=RM fop=LSYS wsel=ONE dsel=RG drm=1 mrd=1 kr=31 km=31
0f 03 : ud=RM cls=RM fop=LSYS wsel=ONE dsel=RG drm=1 mrd=1 kr=31 km=31
# ARPL 10 / 11 (PRM 8-21): read, adjust, write back, as the ALU r/m,r forms
op 63 : ud=RM cls=RM fop=RMNOW aop=ARPL flwr=1 tbs=RG lk=1 mrd=1 mwr=1 drr=1
  dsel=RM ua=RM ub=RG kr=10 km=11 early=MEM
0f 06 : fop=CLTS                                            # CLTS 2
# LOADALL (spec/loadall.md): real mode, or CPL 0 in protected mode (logic)
0f 05 : cls=LDALL fop=LDALL kr=31 km=31

# ------------------------------------------------------------ scripts (ucode/script.uc)
op 00,01,08,09,10,11,18,19,20,21,28,29,30,31,80-83 : ucm=RM_RW
op 02,03,0A,0B,12,13,1A,1B,22,23,2A,2B,32,33,38-3B,84,85,8A,8B,8E : ucm=RM_RD
grp 80,81,82,83 7 : ucm=RM_RD
op 88,89,8C,C6,C7 : ucm=RM_WR
op 86,87 : ucm=XCHG
op 8F : ucr=POP ucm=POPM
op 06,0E,16,1E,50-57,68,6A,9C : ucr=PUSH ucm=PUSH
op 07,17,1F,58-5F,9D,C9 : ucr=POP ucm=POP
op 60 : ucr=PUSHA ucm=PUSHA
op 61 : ucr=POPA ucm=POPA
op 62,C4,C5 : ucm=LXS
op 69,6B : ucm=MULDIV
op 6C,6D : ucr=INS ucm=INS                  # INS_REP when repeated (logic)
op 6E,6F : ucr=OUTS ucm=OUTS
op A4,A5 : ucr=MOVS ucm=MOVS                # MOVS_REP when repeated (logic)
op A6,A7 : ucr=CMPS ucm=CMPS
op AA,AB : ucr=STOS ucm=STOS
op AC,AD : ucr=LODS ucm=LODS
op AE,AF : ucr=SCAS ucm=SCAS
op 9A : ucr=CALLF ucm=CALLF
op A0,A1,D7 : ucr=RM_RD ucm=RM_RD
op A2,A3 : ucr=RM_WR ucm=RM_WR
op C0,C1,D0-D3 : ucm=SHF
op C2,C3 : ucr=RET ucm=RET
op C8 : ucr=ENTER ucm=ENTER
op CA,CB : ucr=RETF ucm=RETF
op CF : ucr=IRET ucm=IRET
op E4,E5,EC,ED : ucr=IN ucm=IN
op E6,E7,EE,EF : ucr=OUT ucm=OUT
op E8 : ucr=CALL ucm=CALL
op EA : ucr=JMPF ucm=JMPF
op F4 : ucr=HLT ucm=HLT
grp F6,F7 0,1 : ucm=RM_RD
grp F6,F7 2,3 : ucm=RM_RW
grp F6,F7 4-7 : ucm=MULDIV
grp FE,FF 0,1 : ucm=RM_RW
grp FF 2 : ucr=CALL ucm=CALLM
grp FF 3 : ucm=CALLFM
grp FF 4 : ucr=JMPM_R ucm=JMPM
grp FF 5 : ucm=JMPFM
grp FF 6 : ucr=PUSH ucm=PUSHM
grp 0F:01 0,1 : ucm=LDESC_S
grp 0F:01 2,3 : ucm=LDESC_L
grp 0F:01 4 : ucm=RM_WR
grp 0F:01 6 : ucm=RM_RD
grp 0F:00 0,1 : ucm=RM_WR
grp 0F:00 2-5 : ucm=RM_RD
0f 02 : ucm=RM_RD
0f 03 : ucm=RM_RD
0f 05 : ucr=LDALL ucm=LDALL
op 63 : ucm=RM_RW
op D8-DF : ucr=ESC_R ucm=ESC_M

# COMPACT_CPU = 2 only: the second ROM (palim286_dromd) differs in these words.
# The count of the short form: a repeated string with CX = 0, a jump not taken,
# SALC with CF = 1. tb and the second operand register hold what the late
# register write takes.
share op 6C-6F,A4,A5 : kr=7 km=7
share op AA,AB : kr=6 km=6
share op A6,A7,AC-AF : kr=5 km=5
share op 70-7F : kr=3 km=3
share op 86,87 : ub=RM
share op 90-97 : tbs=ROP
share op C2,C3 : tbs=SP
share op D6 : kr=3 km=3
share op E0-E3 : kr=4 km=4
