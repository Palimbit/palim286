// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (c) 2026 rtzor (Palimbit)
//
// 80286 execution unit, real address mode.
//
// An instruction starts in the clock the decoded queue hands it over (its
// first clock) and runs as a script indexed by its clock number k. Bus
// requests made in clock k start their Ts in clock k+1. Clock counts follow
// PRM Appendix B for the real address mode; a script holds at a step while
// a request is not accepted or read data has not arrived, so wait states
// and split words lengthen it.

`default_nettype none
`timescale 1ns/1ps

module palim286_exec #(
  // 1: the area-reduced implementation; same behaviour clock by clock
  parameter bit COMPACT = 1'b0,
  // 1 (with COMPACT): the segment and descriptor registers in block RAM and
  // one write port into the register file, used at different fabric clocks
  // of a processor clock. ce comes at least every 8 fabric clocks, and rst
  // lasts at least 16.
  parameter bit SHARE = 1'b0
) (
  input  wire          clk, ce, rst,
  input  wire          load,
  input  wire  [127:0] l_regs,
  input  wire  [63:0]  l_segs,
  input  wire  [23:0]  l_csbase,
  input  wire  [15:0]  l_ip, l_flags,
  input  wire          run,
  // decoded queue
  input  wire          head_valid, head_ready,
  input  wire  [88:0]  head,
  input  wire  [11:0]  head_nx,         // next head: 0F flag, opcode, ModRM REG
  input  wire  [8:0]   head_da,         // SHARE: dispatch ROM address of the head
  output logic         eu_take,
  // bus unit
  output logic         eu_req,
  output logic [2:0]   eu_kind,
  output logic [23:0]  eu_addr,
  output logic         eu_word, eu_lock, eu_lockx, eu_fwd,
  output logic [15:0]  eu_wdata,
  input  wire          eu_ack, rd_done,
  input  wire  [15:0]  rd_data,
  input  wire          bus_busy,
  input  wire          split_first,     // an I/O write ends with its last half
  output logic         jmp,
  output logic [15:0]  jmp_ip,
  output logic [23:0]  jmp_base,
  output logic         pf_inhibit, eu_stop,
  // processor extension: BUSY and ERROR pins (active low), the data channel
  // set-up of a memory ESC, and the segment overrun of the channel
  input  wire          npx_busy_n, npx_error_n,
  output logic         dc_init,
  output logic [23:0]  dc_base,
  output logic [15:0]  dc_off, dc_lim,
  output logic         dc_ed, dc_wr,
  input  wire          dc_ovr,
  // interrupts
  input  wire          intr, nmi,
  input  wire  [7:0]   intr_vector,
  input  wire          inta_ready,
  output logic         inta_valid,
  // state
  output logic [127:0] regs_o,
  output logic [63:0]  segs_o,
  output logic [23:0]  csbase_o,
  output logic [15:0]  ip_o, flags_o,
  output logic         halted_o, shutdown_o, retired_o, protected_o, fault_o,
  output logic [7:0]   fault_op_o,
  output logic         idle_o
);
  import palim286_pkg::*;
  import palim286_drom_pkg::*;
  import palim286_srom_pkg::*;

  // ------------------------------------------------------------ state
  logic [15:0] R [0:7];                 // AX CX DX BX SP BP SI DI
  logic [15:0] S [0:3];                 // ES CS SS DS
  logic [23:0] B [0:3];                 // segment bases
  logic [15:0] F, IP, MSW;
  logic [23:0] idt_base, gdt_base;
  logic [15:0] idt_lim, gdt_lim;
  logic        halted, shut, inh, nmi_prev, nmi_pend, nmi_mask, trap;
  // descriptor caches (PRM 7.4): limit and access rights byte of each
  // segment register; the base is B
  logic [15:0] L [0:3];
  logic [7:0]  A [0:3];
  logic [15:0] ldt_sel, ldt_lim, tr_sel, tr_lim;
  logic [23:0] ldt_base, tr_base;
  logic        pe;                      // protected virtual address mode
  // current privilege level: the RPL of CS as loaded with it; LOADALL takes
  // it from the DPL of the CS cache
  logic [1:0]  cpl;
  assign pe = MSW[0];
  // descriptor read: a data segment register, an interrupt gate or the code
  // segment of a gate, the LDT of LLDT, the TSS of LTR, the descriptor tested
  // by LAR, LSL, VERR or VERW, the target of a far JMP or CALL, the return CS
  // of RET or IRET, the stack pointer of a level in the TSS, the new stack of
  // a privilege change; in a task switch the new TSS, then the LDT and the
  // segment registers of the new task
  localparam logic [3:0] DM_SEG = 4'd0, DM_GATE = 4'd1, DM_CODE = 4'd2, DM_LDT = 4'd3, DM_TR = 4'd4,
                         DM_VER = 4'd5, DM_FAR = 4'd6, DM_RET = 4'd7, DM_TSP = 4'd8, DM_SS = 4'd9,
                         DM_TSS = 4'd10, DM_TLDT = 4'd11, DM_TSEG = 4'd12;
  logic [3:0]  dl_m;
  logic [1:0]  dl_sg, dl_post;          // segment register; 1 POP, 2 LDS/LES
  logic [15:0] dl_sel;
  logic [15:0] errc;                    // error code of the exception
  logic        x_err;                   // the exception pushes errc
  logic        x_sw;                    // INT n, INT 3, INTO: the gate DPL is checked
  logic        x_exc;                   // an exception is delivered
  logic        x_df;                    // #0, #8, #10-#13: a fault in its delivery is #8
  // SHARE: both from the vector being delivered
  logic        x_ev, x_er, x_dr;
  logic        x_shut;                  // shutdown: a fault while delivering #8, no stack
  logic        g_done, g_trap;          // gate and code segment read; trap gate
  // a protected mode far transfer: its kind, the target offset and CS
  // selector, the target code descriptor, the new CPL and whether the level
  // changes (inward for CALL and interrupts, outward for RET and IRET); the
  // base of the stack left by an inward change
  localparam logic [2:0] FK_NONE = 3'd0, FK_JMP = 3'd1, FK_CALL = 3'd2, FK_RET = 3'd3, FK_IRET = 3'd4,
                         FK_INT = 3'd5;
  logic [2:0]  fk;
  logic [15:0] f_ip, f_cs, c_lim;
  logic [23:0] c_base, n_base;
  logic [7:0]  c_ar;
  logic [1:0]  f_cpl;
  logic        f_in;
  logic        ts_new;                  // a task switch has loaded TR: its faults are the new task's
  // protected mode clock counts (PRM Appendix B): clocks still to add to
  // the path being run, loaded once the path is known; a far jump holds
  // for them, an instruction ending in a descriptor load waits at PTSK 29
  logic [7:0]  xpad;

  localparam logic [1:0] ES = 2'd0, CS = 2'd1, SS = 2'd2, DS = 2'd3;

  // ------------------------------------------------------------ SHARE
  // Fabric clocks of a processor clock: sh_ph counts them from the one after
  // ce (0). 0-3: the second register write of the last processor clock; 0-2:
  // its write into the entries, then ES and DS cleared by an outward return;
  // 0: the script word; 1: the dispatch word of the head instruction; 2: the
  // entry the address and its check use (port A) and the one the rest of the
  // unit reads (port X).
  // The segment registers (ES, CS, SS, DS) and the GDT, IDT, LDT and TR
  // registers, one 64-bit entry each: base, access byte, limit, selector.
  localparam logic [2:0] E_GDT = 3'd4, E_IDT = 3'd5, E_LDT = 3'd6, E_TR = 3'd7;
  typedef struct packed {
    logic [23:0] b;
    logic [7:0]  a;
    logic [15:0] l, s;
  } seg_t;
  localparam logic [7:0] WB_S = 8'h03, WB_L = 8'h0C, WB_A = 8'h10, WB_B = 8'hE0;
  logic [2:0]  sh_ph = 3'd0;
  seg_t        qa, qx;
  seg_t        sw_d, sr_d;              // sw_*: the write of this clock; sr_*: registered
  logic [2:0]  a_ent, x_ent, sw_e, sr_e;
  logic [7:0]  sw_b, sr_b;
  logic        dw_q, trq;               // a descriptor, a new TR is loaded
  logic [2:0]  dw_e;
  logic        nes_p, nds_p, tl_p;      // writes left for the next clocks
  logic [63:0] tl_s;                    // selectors of a test load
  logic [23:0] cs_b;                    // CS base and limit, used every clock
  logic [15:0] cs_l;
  logic [7:0]  es_a, ds_a;              // access bytes, for an outward return
  logic        p1_en;                   // second register write
  logic [2:0]  p1_i;
  logic [1:0]  p1_m, cxd;               // cxd: CX still to be lowered
  logic [15:0] p1_v, cx_n;
  // The second write is made of a source named in the last processor clock:
  // the address adder steps SP, SI, DI or tb (fabric clocks 0 to 2,
  // la_on), or it is a product or a remainder; written in fabric clock 3.
  logic        la_on, p1_go, p1_h, ixq;  // ixq: the other index left to step
  logic [4:0]  p1_s;
  logic [2:0]  la_os;
  logic [15:0] la_oc, p1_x;
  logic        la_ci;
  // the general registers again in block RAM, for the write data: gr_* is
  // the last register write, the word is read in fabric clock 5
  logic [15:0] qr, gr_d;
  logic [2:0]  gr_i;
  logic [1:0]  gr_b;
  // the cache load path of ES, SS and DS (descriptor loads and LOADALL): this
  // clock's working values, set with blocking assignments
  logic        ld_c;
  logic [1:0]  ld_sg;
  // COMPACT: the exception and the descriptor read started in a clock are
  // recorded as they are met and take effect once, at the end of the clock.
  // An exception: vector, restart address (instruction, head instruction,
  // IP, the saved return address), clocks before its first push, error
  // code, shutdown mark. A descriptor read: the source of the selector, its
  // mode, segment register and follow-up, the value kept in te.
  localparam logic [1:0] XR_I0 = 2'd0, XR_HEAD = 2'd1, XR_IP = 2'd2, XR_RET = 2'd3;
  localparam logic [3:0] QS_DV0 = 4'd0, QS_DV1 = 4'd1, QS_DV2 = 4'd2, QS_DIN1 = 4'd3, QS_RD = 4'd4,
                         QS_VEC = 4'd5, QS_RM = 4'd6, QS_DISP = 4'd7, QS_ES = 4'd8, QS_CS = 4'd9,
                         QS_SS = 4'd10, QS_DS = 4'd11;
  localparam logic [1:0] QP_ZERO = 2'd0, QP_DIN0 = 2'd1, QP_TE = 2'd2;
  logic        xq, xq_sh, dq;
  logic [15:0] sg_v, dv2;               // SHARE: the selector written; the third read word
  // and the move of the sequencer to another script: the end of the
  // instruction (or its remaining clocks), PFAR, the interrupt pushes, the
  // descriptor read, PTSK; with the clock number
  localparam logic [2:0] GQ_FIN = 3'd0, GQ_PFAR = 3'd1, GQ_INT = 3'd2, GQ_DLD = 3'd3, GQ_PTSK = 3'd4;
  logic        gq, jn;
  // and the tasks of the far transfers and the task switch that several
  // places call: each is recorded with its arguments and run once, in the
  // order code descriptor, continuation, task switch start, next
  // descriptor of the new task, protection fault, software interrupt
  logic        clq, clq_in, fq, fq_in, tgq, tnq, pq, iq, tdq;
  logic [1:0]  clq_lv, fq_lv;
  logic [7:0]  pq_v, iq_v;
  logic [15:0] pq_c;
  logic [6:0]  iq_pre;
  // and a write into a segment register: the real mode load (base from
  // the selector, limit FFFFh), the null selector (cache marked invalid),
  // the bare selector; with the source of the selector
  localparam logic [1:0] SK_REAL = 2'd0, SK_NULL = 2'd1, SK_SEL = 2'd2;
  localparam logic [2:0] SV_DV0 = 3'd0, SV_DV1 = 3'd1, SV_RM = 3'd2, SV_RD = 3'd3, SV_DLSEL = 3'd4, SV_JSEL = 3'd5;
  logic        sgq;
  logic [2:0]  sgq_sg;
  logic [1:0]  sgq_k;
  logic [2:0]  sgq_vs;
  logic [6:0]  jn_k;
  logic [2:0]  gq_c;
  logic [6:0]  gq_k;
  logic [7:0]  xq_v;
  logic [1:0]  xq_rs, dq_sg, dq_post, dq_ps;
  logic [6:0]  xq_dly;                   // SHARE: the clock the sequence starts with
  logic [2:0]  kq;
  logic [15:0] xq_ec;
  logic [3:0]  dq_ss, dq_m;

  // classes: CL_* of the dispatch microcode (ucode/dispatch.uc)

  localparam logic [2:0] K_MR = 3'd1, K_MW = 3'd2, K_IR = 3'd3, K_IW = 3'd4,
                         K_HALT = 3'd5, K_SHUT = 3'd6;

  // ------------------------------------------------------------ instruction
  logic [7:0]  I_op, I_mrm;
  logic        I_0f, I_lock, I_stop;
  logic [15:0] I_disp, I_imm, I_ip0, I_ipn;
  logic [2:0]  I_seg;
  logic [1:0]  I_rep;

  logic [5:0]  s_cls;
  logic        lda;                     // LOADALL is running
  assign lda = s_cls == CL_LDALL;
  // LOADALL: clocks added after its reads for the count of the Intel memo
  localparam logic [7:0] LA_PAD = 8'd82;
  logic [5:0]  uc;                      // script (ucode/script.uc)
  // script ROM: the word of (uc, k), read with the next uc and k
`include "palim286_srom.svh"
  srom_t       sw, sw_r;
  logic [6:0]  k_x;                     // k and uc after this clock
  logic [5:0]  u_x;
  logic        busy_i;                  // an instruction is running
  logic [6:0]  k, kend;
  // SHARE: read by script and clock in the fabric clock after cpu_ce_i; the
  // word of another clock (its tag differs) makes no request, jump or wait
  logic [43:0] sq;
  always_comb begin
    sw = sw_r;
    if (SHARE) begin
      sw = sq[41:0];
      if ({1'b0, sq[43:42]} != k[6:4]) begin sw.req = 1'b0; sw.jmp = 1'b0; sw.wt = 1'b0; end
    end
  end
  logic [1:0]  eseg;
  logic [15:0] ea;
  logic        w;                       // word operation
  logic        m_rd, m_wr, d_reg, swap, fl_wr, is_mem;
  logic [3:0]  aop;
  logic [2:0]  dreg;                    // destination register
  logic        dsreg;                   // destination is a segment register
  logic [15:0] tb, tc, td, te;          // temporaries
  logic [31:0] acc;
  logic [5:0]  cnt;
  logic [2:0]  rpw;                      // repeat set-up clocks left
  logic [4:0]  xdly;                     // extra exception delay clocks left (not SHARE)
  // a string word at offset FFFFh of either operand
  logic str_fault;
  always_comb begin
    case (I_op)
      8'hA5: str_fault = R[6] == 16'hFFFF;
      8'hA7: str_fault = R[7] == 16'hFFFF;
      8'hAB, 8'hAF: str_fault = R[7] == 16'hFFFF;
      8'hAD, 8'h6F: str_fault = R[6] == 16'hFFFF;
      default: str_fault = 1'b0;
    endcase
    str_fault = str_fault && s_cls == CL_STR && k == 7'd2 && rpw == 3'd0 && !pe;
  end
  logic [2:0]  rsp;                     // read responses in this instruction
  logic [15:0] din [0:2];
  logic [7:0]  vec;
  logic [15:0] ret_ip;
  logic        vec_ext;                 // vector read from the interrupt controller

  // ------------------------------------------------------------ helpers
  // flags as stored: bits 5, 3 and 15 read 0, bit 1 reads 1; bits 14-12 (NT,
  // IOPL) read 0 in real mode
  function automatic logic [15:0] fix(input logic [15:0] f);
    return (f & (pe ? 16'h7FD5 : 16'h0FD5)) | 16'h0002;
  endfunction

  // a flags image loaded by POPF or IRET: in protected mode IOPL changes only
  // at CPL 0 and IF only at CPL <= IOPL (PRM 10.1)
  function automatic logic [15:0] pflags(input logic [15:0] v);
    logic [15:0] r;
    r = fix(v);
    if (pe && cpl != 2'd0) r[13:12] = F[13:12];
    if (pe && cpl > F[13:12]) r[FI] = F[FI];
    return r;
  endfunction

  function automatic logic [7:0] r8(input logic [2:0] i);
    return i[2] ? R[{1'b0, i[1:0]}][15:8] : R[{1'b0, i[1:0]}][7:0];
  endfunction

  function automatic logic [23:0] lin(input logic [1:0] sg, input logic [15:0] off);
    return B[sg] + {8'd0, off};
  endfunction

  // effective address of the head instruction (registers as of now)
  logic [15:0] h_ea;
  logic [1:0]  h_seg;
  logic [7:0]  h_op, h_mrm;
  logic        h_0f;
  logic [15:0] h_disp;
  assign h_op = head[7:0];
  assign h_0f = head[8];
  assign h_mrm = head[16:9];
  assign h_disp = head[32:17];
  always_comb begin
    logic [15:0] base;
    case (h_mrm[2:0])
      3'd0: base = R[3] + R[6];
      3'd1: base = R[3] + R[7];
      3'd2: base = R[5] + R[6];
      3'd3: base = R[5] + R[7];
      3'd4: base = R[6];
      3'd5: base = R[7];
      3'd6: base = (h_mrm[7:6] == 2'b00) ? 16'd0 : R[5];
      default: base = R[3];
    endcase
    h_ea = base + ((h_mrm[7:6] == 2'b00 && h_mrm[2:0] != 3'd6) ? 16'd0 : h_disp);
    if (COMPACT) begin
      // base register (BX, BP or none) plus index register (SI, DI or none)
      logic [15:0] eb, ei;
      case (h_mrm[2:0])
        3'd0, 3'd1, 3'd7: eb = R[3];
        3'd2, 3'd3:       eb = R[5];
        3'd6:             eb = (h_mrm[7:6] == 2'b00) ? 16'd0 : R[5];
        default:          eb = 16'd0;
      endcase
      case (h_mrm[2:0])
        3'd0, 3'd2, 3'd4: ei = R[6];
        3'd1, 3'd3, 3'd5: ei = R[7];
        default:          ei = 16'd0;
      endcase
      h_ea = eb + ei + ((h_mrm[7:6] == 2'b00 && h_mrm[2:0] != 3'd6) ? 16'd0 : h_disp);
    end
    if (head[51]) h_seg = head[50:49];
    else if (h_mrm[2:1] == 2'b01 || (h_mrm[2:0] == 3'd6 && h_mrm[7:6] != 2'b00)) h_seg = SS;
    else h_seg = DS;
  end

  // ------------------------------------------------------------ dispatch ROM
  // The word of the head instruction (ucode/dispatch.uc). The address
  // register loads the next head on cpu_ce, so the word is ready in the
  // clock the instruction is taken. It is used only to take an instruction,
  // which needs a decoded entry pushed on a cpu_ce after reset.
  // SHARE: a ROM of its own (some words differ), read in the fabric clock
  // after the head, which has its address.
  drom_t dw, dw_c, dw_d;
  assign dw = SHARE ? dw_d : dw_c;
  palim286_drom u_drom (.clk(clk), .ce(ce),
                        .a_n(drom_addr(head_nx[11], head_nx[10:3], head_nx[2:0])), .q(dw_c));

  // fields of the head word resolved with the instruction's own bits
  logic        d_mem;
  logic [3:0]  d_aop;
  logic        d_w;
  logic [2:0]  d_dreg;
  logic [6:0]  d_kend;
  logic [15:0] d_tb;
  always_comb begin
    logic [4:0] kx;
    logic [2:0] rg, rm;
    rg = h_mrm[5:3]; rm = h_mrm[2:0];
    d_mem = dw.fm || h_mrm[7:6] != 2'b11;
    d_aop = dw.aopr ? {1'b0, rg} : dw.aop;
    case (dw.wsel)
      W_OP0:  d_w = h_op[0];
      W_ONE:  d_w = 1'b1;
      W_ZERO: d_w = 1'b0;
      default: d_w = h_op[3];
    endcase
    case (dw.dsel)
      DSEL_RG:  d_dreg = rg;
      DSEL_RM:  d_dreg = rm;
      DSEL_ROP: d_dreg = h_op[2:0];
      DSEL_AX:  d_dreg = 3'd0;
      DSEL_BP:  d_dreg = 3'd5;
      default:  d_dreg = {1'b0, h_op[4:3]};
    endcase
    kx = d_mem ? dw.km : dw.kr;
    d_kend = (kx == 5'd31) ? 7'd99 : {2'd0, kx};
    case (dw.tbs)
      TBS_RG:    d_tb = h_op[0] ? R[rg] : {8'h00, r8(rg)};
      TBS_RM:    d_tb = h_op[0] ? R[rm] : {8'h00, r8(rm)};
      TBS_IMM:   d_tb = head[48:33];
      TBS_SEGOP: d_tb = SHARE ? qx.s : S[h_op[4:3]];
      TBS_ROP:   d_tb = R[h_op[2:0]];
      TBS_FLAGS: d_tb = fix(F);
      TBS_SEGRG: d_tb = SHARE ? qx.s : S[rg[1:0]];
      TBS_MSW:   d_tb = MSW;
      TBS_SYS:   d_tb = SHARE ? qx.s : rg[0] ? tr_sel : ldt_sel;
      TBS_SP:    d_tb = R[4];
      TBS_SPM2:  d_tb = R[4] - 16'd2;
      TBS_IPIMM: d_tb = head[86:71] + head[48:33];
      TBS_RMW:   d_tb = R[rm];
      TBS_AXWB:  d_tb = h_op[0] ? R[0] : {8'h00, R[0][7:0]};
      TBS_RGW:   d_tb = R[rg];
      default:   d_tb = tb;
    endcase
  end

  assign x_ev = vec[7:4] == 4'd0 && (vec[3:0] == 4'd8 || (vec[3:0] >= 4'd10 && vec[3:0] <= 4'd13));
  assign x_er = SHARE ? pe && x_exc && x_ev : x_err;
  assign x_dr = SHARE ? x_exc && (x_ev || vec == 8'd0) : x_df;

  // read data, from this clock's response or a stored one
  function automatic logic rdy(input logic [2:0] n);
    return rsp > n || (rsp == n && rd_done);
  endfunction
  function automatic logic [15:0] dval(input logic [2:0] n);
    return (rsp == n) ? rd_data : din[n[1:0]];
  endfunction

  // ------------------------------------------------------------ the ALU
  // One ALU. In the first clock of an instruction its operands come from
  // the decoded entry; later from the instruction's script.
  logic [3:0]  u_op;
  logic        u_w;
  logic [15:0] u_a, u_b;
  logic [31:0] u_r;
  always_comb begin
    logic [2:0]  rg, rm;
    logic [15:0] vrg, vrm;
    rg = h_mrm[5:3]; rm = h_mrm[2:0];
    vrg = h_op[0] ? R[rg] : {8'h00, r8(rg)};
    vrm = h_op[0] ? R[rm] : {8'h00, r8(rm)};
    u_op = d_aop; u_w = d_w; u_a = vrm; u_b = head[48:33];
    if (!busy_i) begin
      case (dw.ua)
        UA_RM:  u_a = vrm;
        UA_RG:  u_a = vrg;
        UA_AX:  u_a = R[0];
        default: u_a = R[h_op[2:0]];
      endcase
      case (dw.ub)
        UB_IMM: u_b = head[48:33];
        UB_RG:  u_b = vrg;
        UB_RM:  u_b = vrm;
        default: u_b = 16'd1;
      endcase
    end else if (s_cls == CL_STR) begin
      u_op = A_CMP; u_w = I_op[0];
      if (I_op[7:1] == 7'b1010011) begin u_a = dval(3'd1); u_b = din[0]; end   // CMPS
      else begin u_a = R[0]; u_b = dval(3'd0); end                           // SCAS
    end else begin
      u_op = aop; u_w = w;
      u_a = swap ? tb : dval(3'd0); u_b = swap ? dval(3'd0) : tb;
    end
    u_r = alu(u_op, u_w, u_a, u_b, F);
  end

  // ------------------------------------------------------------ outputs
  always_comb begin
    for (int i = 0; i < 8; i++) regs_o[i * 16 +: 16] = R[i];
    for (int i = 0; i < 4; i++) segs_o[i * 16 +: 16] = S[i];
  end
  assign csbase_o = SHARE ? cs_b : B[CS];
  assign ip_o = IP;
  assign flags_o = F;
  assign halted_o = halted;
  assign shutdown_o = shut;
  assign protected_o = MSW[0];
  assign idle_o = !busy_i;
  assign eu_stop = (busy_i && I_stop) || halted || shut;


  // ------------------------------------------------------------ boundary
  logic nmi_edge, int_req, start, take_int, inta_wait;
  logic ovr_pend;                        // processor extension segment overrun
  assign nmi_edge = nmi && !nmi_prev;
  // the segment overrun is masked with NMI until IRET (PRM 9-3)
  assign int_req = ((nmi_pend || nmi_edge || ovr_pend) && !nmi_mask) || (intr && F[FI]);
  assign take_int = !busy_i && run && !shut && !inh && (trap || int_req) && !inta_wait && !load;
  assign start = !busy_i && run && !halted && !shut && !take_int && head_ready && !inta_wait && !load;
  // SHARE: cpu_ce_i has one fabric clock from the board, so the requests to
  // the other units go without it: they load only with cpu_ce_i
  assign eu_take = start && (ce || SHARE);
  assign inta_valid = inta_wait;

  // ------------------------------------------------------------ processor extension
  // ESC and WAIT examine BUSY in their clock 2, again every five clocks
  // while it is active (FWAIT 3 + 5n, PRM 2-36, PDF 428; HWR 6-2, 6-4); the
  // wait can be interrupted (DS 3-64): the instruction is left with IP at
  // its first byte and runs again after the handler. FNINIT does not wait
  // (PRM 9-11, PDF 173). Then ERROR active is #16 (PRM B-9, PDF 217),
  // except for FNCLEX, FNINIT, FSETPM, FNSTCW, FNSTSW, FNSAVE and FNSTENV;
  // WAIT tests ERROR only with MSW.EM = 0 (PRM 3-4 of the 80287 part, PDF
  // 448). A memory ESC then checks the first word of its operand (#13;
  // protected mode: the segment, its type and limit, #SS through SS; PRM
  // B-9) and sets up the data channel (HWR 6-4; DS 3-93): the operand base,
  // offset, limit and direction, the processor extension writing memory for
  // the stores (odd opcode, REG 2, 3, 6, 7).
  logic [2:0] pw;                        // clocks to the next look at BUSY
  logic npx_k2, npx_nb, npx_ne, npx_bw, npx_ec, npx_wait, npx_go, npx_err, npx_quit;
  logic esc_pv, esc_ss, esc_wr;
  assign npx_k2 = busy_i && k == 7'd2 && (s_cls == CL_ESC || s_cls == CL_WAIT);
  assign npx_nb = I_op == 8'hDB && I_mrm == 8'hE3;                                // FNINIT
  assign npx_ne = (I_op == 8'hDB && (I_mrm == 8'hE2 || I_mrm == 8'hE3 || I_mrm == 8'hE4)) ||
                  (I_op == 8'hDF && I_mrm == 8'hE0) ||
                  ((I_op == 8'hD9 || I_op == 8'hDD) && is_mem && I_mrm[5:4] == 2'b11);
  assign npx_bw = s_cls == CL_WAIT || !npx_nb;
  assign npx_ec = (s_cls == CL_WAIT) ? !MSW[2] : !npx_ne;
  assign npx_wait = npx_k2 && (pw != 3'd0 || (npx_bw && !npx_busy_n));
  assign npx_quit = npx_k2 && pw == 3'd0 && npx_bw && !npx_busy_n && int_req;
  assign npx_err = npx_k2 && !npx_wait && npx_ec && !npx_error_n;
  assign npx_go = npx_k2 && !npx_wait && !(npx_ec && !npx_error_n);
  assign esc_wr = I_op[0] && I_mrm[4];
  always_comb begin
    logic [7:0] ar;
    logic [15:0] lm;
    ar = SHARE ? qa.a : A[eseg]; lm = SHARE ? qa.l : L[eseg];
    esc_pv = !ar[7] || (esc_wr ? (ar[3] || !ar[1]) : (ar[3] && !ar[1])) ||
             ((!ar[3] && ar[2]) ? (ea <= lm || ea == 16'hFFFF) : ea >= lm);
    esc_pv = pe ? esc_pv : ea == 16'hFFFF;
    esc_ss = pe && eseg == SS && (SHARE ? ar[7] : A[SS][7]);
  end
  assign dc_init = (ce || SHARE) && npx_go && s_cls == CL_ESC && is_mem && !esc_pv;
  assign dc_base = SHARE ? qa.b : B[eseg];
  assign dc_off  = ea;
  assign dc_lim  = SHARE ? qa.l : L[eseg];
  assign dc_ed   = SHARE ? (!qa.a[3] && qa.a[2]) : (!A[eseg][3] && A[eseg][2]);
  assign dc_wr   = esc_wr;

  // ------------------------------------------------------------ actions
  // Bus requests, jumps and waits of the current clock.
  logic        a_req, a_word, a_lk, a_lr, a_fwd, a_jmp, a_far, a_wait;
  logic        had_req;                 // a request of this instruction was accepted
  logic [2:0]  a_kind;
  logic [23:0] a_addr, a_base;
  logic [15:0] a_off, a_osrc, a_oc;
  logic [2:0]  a_bk;
  logic [1:0]  a_seg;
  logic [2:0]  a_os, a_di;
  logic [3:0]  a_ds;
  localparam logic [2:0] BK_SEG = 3'd0, BK_IDT = 3'd1, BK_ZERO = 3'd2, BK_DT = 3'd3, BK_OSS = 3'd4;
  localparam logic [2:0] OS_EA = 3'd0, OS_SP = 3'd1, OS_SI = 3'd2, OS_DI = 3'd3, OS_DX = 3'd4,
                         OS_TB = 3'd5, OS_TD = 3'd6, OS_VEC = 3'd7;
  localparam logic [3:0] DS_TB = 4'd0, DS_TC = 4'd1, DS_DIN = 4'd2, DS_IPN = 4'd3, DS_CS = 4'd4,
                         DS_F = 4'd5, DS_RET = 4'd6, DS_REG = 4'd7, DS_DT = 4'd8,
                         DS_ESC = 4'd9, DS_IP0 = 4'd10, DS_EA = 4'd11, DS_ESEG = 4'd12,
                         DS_ERR = 4'd13, DS_AR = 4'd14, DS_TSW = 4'd15;
  logic [15:0] a_data, a_jip, a_jsel;
  logic [2:0]  dr_i;
  logic [1:0]  ds_i;
  logic [15:0] dr_v, ds_v;
  logic [2:0]  a_wn;
  logic        hold, int_over, a_hold, g_ok;
  logic        bb1;                     // the bus was busy in the last clock
  logic        rq_held;                 // the request of the held script word was taken
  logic        bh;                      // the bound exception held its CS push
  logic        popa_f;                  // POPA meets a word at offset FFFFh
  assign popa_f = !pe && s_cls == CL_POPA && tb[0] && tb >= 16'hFFF1;

  // LOCK REP MOVS, INS, OUTS: the whole repetition is one locked run (HWR
  // Table 3-5), so the last transfer of an iteration is locked to the next
  // iteration while there is one
  logic        str_more;
  logic [15:0] cx_m1;
  assign cx_m1 = cx_n;                   // cxd is 0 but after a fault and LODS
  assign str_more = s_cls == CL_STR && I_rep[1] && cx_m1 != 16'd0 &&
                    (I_op[7:1] == 7'b1010010 || I_op[7:2] == 6'b011011);
  logic [15:0] sp_m2, step_d;
  logic [1:0]  sseg;                     // string source segment
  assign sp_m2 = R[4] - 16'd2;
  assign step_d = F[FD] ? (I_op[0] ? 16'hFFFE : 16'hFFFF) : (I_op[0] ? 16'd2 : 16'd1);
  assign sseg = I_seg[2] ? I_seg[1:0] : DS;
  // real mode: the vector is past the IDT limit; protected mode: a fault
  // while delivering the double fault; x_shut in real mode: a push at offset
  // FFFFh
  assign int_over = x_shut || (!pe && {6'd0, vec, 2'b11} > (SHARE ? qx.l : idt_lim));

  always_comb begin
    a_req = 1'b0; a_kind = K_MR; a_bk = BK_ZERO; a_os = OS_EA; a_oc = 16'd0; a_word = 1'b0; a_lk = 1'b0; a_lr = 1'b0; a_fwd = 1'b0;
    a_ds = DS_TB; a_di = 3'd0; a_seg = 2'd0; a_jmp = 1'b0; a_far = 1'b0; a_jip = 16'd0; a_jsel = 16'd0;
    a_wait = 1'b0; a_wn = 3'd0; a_hold = 1'b0; g_ok = 1'b1;
    if (busy_i && !load) begin
      // the script word
      case (sw.gd)
        SG_WFF:  g_ok = !(w && ea == 16'hFFFF);
        SG_SPFF: g_ok = R[4] != 16'hFFFF;
        SG_EAFF: g_ok = ea != 16'hFFFF;
        SG_EAFD: g_ok = !(ea == 16'hFFFF || ea == 16'hFFFD);
        SG_OPFF: g_ok = !(I_op[0] && ea == 16'hFFFF);
        SG_SIFF: g_ok = !(I_op[0] && R[6] == 16'hFFFF);
        SG_DIFF: g_ok = !(I_op[0] && R[7] == 16'hFFFF);
        default: g_ok = 1'b1;
      endcase
      // a word held after its request was taken does not request again; in
      // protected mode the segment limit check takes the place of the guards
      a_req = sw.req && (g_ok || pe) && !rq_held; a_kind = sw.kind; a_bk = sw.bk; a_os = sw.os;
      a_oc = {{11{sw.oc[4]}}, sw.oc}; a_fwd = sw.fwd; a_ds = sw.ds; a_di = sw.di;
      a_jmp = sw.jmp; a_far = sw.fj; a_wait = sw.wt; a_wn = {1'b0, sw.wn};
      // a far call jumps two clocks after its first push has ended
      if (sw.jmp && sw.fj && (s_cls == CL_CALLF || s_cls == CL_CALLFM) && (bus_busy || bb1)) begin
        a_jmp = 1'b0; a_hold = 1'b1;
      end
      case (sw.seg)
        SSG_ESEG: a_seg = eseg;
        SSG_SS:   a_seg = SS;
        SSG_SSEG: a_seg = sseg;
        default:  a_seg = ES;
      endcase
      case (sw.word)
        SW_W:   a_word = w;
        SW_ONE: a_word = 1'b1;
        SW_OP0: a_word = I_op[0];
        default: a_word = 1'b0;
      endcase
      case (sw.lock)
        SL_ONE: a_lk = 1'b1;
        SL_IL:  a_lk = I_lock;
        default: a_lk = 1'b0;
      endcase
      a_lr = sw.lr && !str_more;
      case (sw.jip)
        SJI_DIN0: a_jip = din[0];
        SJI_DIN1: a_jip = din[1];
        SJI_GOFF: a_jip = f_ip;
        default:  a_jip = tb;
      endcase
      case (sw.jsel)
        SJS_DIN1: a_jsel = din[1];
        SJS_DIN2: a_jsel = din[2];
        SJS_GSEL: a_jsel = {f_cs[15:2], f_cpl};
        default:  a_jsel = tc;
      endcase
      // conditions of the bus, the registers and the instruction
      case (s_cls)
        CL_JMP: if (k == te[6:0]) begin a_jmp = 1'b1; a_jip = tb; end
        CL_INT: begin
          if (xdly != 5'd0) begin a_req = 1'b0; a_wait = 1'b0; a_jmp = 1'b0; a_hold = 1'b1; end
          // the bound exception pushes CS a clock later
          else if (vec == 8'd5 && k == 7'd22 && !bh) begin a_req = 1'b0; a_hold = 1'b1; end
          else if (k == 7'd20 && int_over) begin
            // shutdown when the IDT cannot hold the double fault vector
            a_req = vec == 8'd8; a_kind = K_SHUT; a_bk = BK_ZERO; a_seg = 2'd0; a_os = OS_EA;
            a_oc = 16'd0; a_word = 1'b0; a_ds = DS_TB;
          end
        end
        CL_POPA: begin
          if (k == 7'd19 && !(cnt == 6'd8 || (cnt == 6'd7 && rd_done))) a_hold = 1'b1;
          // a word at offset FFFFh: no read past the first one (none when the
          // first one is that word)
          if (popa_f && (k >= 7'd4 || tb == 16'hFFF1)) begin a_req = 1'b0; a_hold = k >= 7'd4; end
        end
        CL_SHF: if (is_mem && k == kend - 7'd1 && !te[1]) begin
          a_req = 1'b1; a_kind = K_MW; a_bk = BK_SEG; a_seg = eseg; a_os = OS_EA; a_oc = 16'd0; a_word = w; a_ds = DS_TC;
          a_lk = I_lock; a_lr = 1'b1;
        end
        CL_STR: begin
          if (rpw != 3'd0 || str_fault) begin a_req = 1'b0; a_wait = 1'b0; a_hold = rpw != 3'd0; end
          else if (I_op[7:1] == 7'b0110111 && k == 7'd5 && split_first) a_hold = 1'b1;   // OUTS
          // a word operand at FFFFh after the first transfer faults once that
          // transfer is done
          else if (!pe && sw.req && !g_ok && (sw.gd == SG_SIFF || sw.gd == SG_DIFF) && !rdy(3'd0)) a_hold = 1'b1;
        end
        // protected mode: the CS push waits for the target checks
        CL_CALLFM: if (pe && k == 7'd7) a_req = 1'b0;
        CL_ENTER: begin
          if (k == 7'd3) begin a_req = 1'b1; a_kind = K_MW; a_bk = BK_SEG; a_seg = SS; a_os = OS_SP; a_oc = 16'hFFFE; a_word = 1'b1; a_ds = DS_REG; a_di = 3'd5; end
          else if (te[1:0] == 2'd0 && k == 7'd7 && (td != 16'd1 || pe)) begin a_req = 1'b1; a_bk = BK_SEG; a_seg = SS; a_os = OS_TD; a_oc = 16'hFFFE; a_word = 1'b1; a_lk = I_lock; end
          else if (te[1:0] == 2'd0 && k == 7'd9) begin a_req = 1'b1; a_kind = K_MW; a_bk = BK_SEG; a_seg = SS; a_os = OS_SP; a_oc = 16'hFFFE; a_word = 1'b1; a_fwd = 1'b1; a_lk = I_lock; end
          // the frame pointer push starts two clocks after the bus is free
          else if (te[1:0] == 2'd1 && k == (te[3] ? 7'd9 : 7'd7) && (bus_busy || bb1)) a_hold = 1'b1;
          else if (te[1:0] == 2'd1 && k == (te[3] ? 7'd9 : 7'd7)) begin a_req = 1'b1; a_kind = K_MW; a_bk = BK_SEG; a_seg = SS; a_os = OS_SP; a_oc = 16'hFFFE; a_word = 1'b1; a_ds = DS_TB; end
        end
        default: ;
      endcase
      // a protected mode far jump waits for the clocks of its path
      if (pe && sw.jmp && sw.fj && xpad != 8'd0) begin a_jmp = 1'b0; a_hold = 1'b1; end
      // ESC and WAIT while the processor extension is busy
      if (npx_wait && !npx_quit) a_hold = 1'b1;
    end
  end

  // protected mode (PRM 7.4.1, 7.4.2, 9.6.6, 9.6.7): a memory request through
  // a segment register is checked before it starts: the register holds a
  // segment (not null), the access is allowed by the type (no write to code
  // or read-only data, no read of execute-only code) and every byte is
  // within the limit (above it for expand-down data). The first push of an
  // interrupt checks its whole frame (fx bytes below the push), then the
  // gate offset against the new CS limit. A near jump target must be within
  // the CS limit. A violation is #SS(0) through SS, else #GP(0), in place of
  // the request or the jump.
  // The same checker tests the new stack of an inward privilege change in
  // the clock its descriptor is checked (room_bad): the whole frame below
  // the new SP, before anything is loaded. Far jumps check the offset
  // against the limit of the target code segment.
  // Real mode: a push whose word is at offset FFFFh (an odd SP that wraps) is
  // not written (sk_ff). It shuts the processor down (DS 3-75; PRM B-87,
  // B-89); in PUSHA and ENTER it is #13, whose own pushes shut down when SP is
  // 1, 3 or 5 (PRM B-88). ENTER first lets its read end (sk_go). A word of the
  // operand of SGDT, SIDT, LGDT and LIDT at offset FFFFh is #13 as well (PRM
  // B-65, B-101), once the transfers before it have ended.
  logic pv, pv_ss, room_bad, sk_ff, sk_go;
  always_comb begin
    logic [7:0] ar;
    logic [16:0] lx;
    logic [15:0] fx, lm, off, d2;
    logic wr, pm, ff, rs, rv, en, hw, wff;
    ff = pe && ((s_cls == CL_INT && k == 7'd21) || (s_cls == CL_PFAR && k == 7'd4));
    rs = pe && s_cls == CL_DLD && dl_m == DM_SS && f_in && (fk == FK_CALL || fk == FK_INT);
    ar = SHARE ? qa.a : A[a_seg]; lm = SHARE ? qa.l : L[a_seg]; off = a_off; wr = a_kind == K_MW; hw = a_word;
    en = pe && a_req && a_bk == BK_SEG && (a_kind == K_MR || wr);
    fx = !ff ? 16'd0 : (s_cls == CL_PFAR) ? 16'd2 : (x_er ? 16'd6 : 16'd4);
    d2 = 16'd0;
    if (rs) begin
      d2 = dval(3'd2);
      ar = d2[15:8]; lm = din[0]; off = tc; wr = 1'b1; hw = 1'b1; en = 1'b1;
      fx = (fk == FK_INT) ? (x_er ? 16'd10 : 16'd8) : {10'd0, cnt[4:0], 1'b0} + 16'd6;
    end
    // the offset is compared with the limit as it is and with the limit
    // plus the frame (both from registers), not passed through more adders
    lx = {1'b0, lm} + {1'b0, fx};
    wff = hw && off == 16'hFFFF;
    sk_ff = !pe && a_req && wff && (s_cls == CL_LDESC || (a_kind == K_MW && (a_os == OS_SP || a_os == OS_TB)));
    rv = 1'b0;
    if (en) begin
      if (!ar[7] || (wr ? (ar[3] || !ar[1]) : (ar[3] && !ar[1]))) rv = 1'b1;
      else if (!ar[3] && ar[2]) rv = {1'b0, off} <= lx || wff || off < fx;
      else rv = off > lm || (hw && off == lm) || off < fx;
    end
    room_bad = rv && rs;
    pm = rv && !rs;
    // an invalid cache (access byte with bit 7 clear) is #GP(0) through any
    // register
    pv_ss = pm && a_seg == SS && (SHARE ? ar[7] : A[SS][7]);
    pv = pm || (pe && busy_i && a_jmp && !lda && (a_far ? a_jip > c_lim : a_jip > (SHARE ? cs_l : L[CS]))) || (ff && f_ip > c_lim);
  end

  assign hold = (a_req && !eu_ack) || (a_wait && !((rsp > a_wn) || (rsp == a_wn && rd_done))) || a_hold;
  assign sk_go    = sk_ff && !((a_fwd || s_cls == CL_LDESC) && bus_busy);
  assign eu_req   = a_req && !pv && !sk_ff && (ce || SHARE);
  assign eu_kind  = a_kind;
  // one address adder: segment base plus offset; the offset is a register
  // plus a small constant
  always_comb begin
    case (a_bk)
      BK_SEG:  a_base = B[a_seg];
      BK_IDT:  a_base = idt_base;
      BK_DT:   a_base = (dl_m == DM_GATE) ? idt_base : (dl_m == DM_TSP) ? tr_base :
                        (dl_sel[2] ? ldt_base : gdt_base);
      BK_OSS:  a_base = n_base;
      default: a_base = 24'd0;
    endcase
    if (SHARE) a_base = (a_bk == BK_OSS) ? n_base : (a_bk == BK_ZERO) ? 24'd0 : qa.b;
    case ((SHARE && la_on) ? la_os : a_os)
      OS_EA:  a_osrc = ea;
      OS_SP:  a_osrc = R[4];
      OS_SI:  a_osrc = R[6];
      OS_DI:  a_osrc = R[7];
      OS_DX:  a_osrc = R[2];
      OS_TB:  a_osrc = tb;
      OS_TD:  a_osrc = td;
      default: a_osrc = {6'd0, vec, 2'b00};
    endcase
    a_off = a_osrc + a_oc;
    if (SHARE) a_off = a_osrc + (la_on ? la_oc : a_oc) + {15'd0, la_on && la_ci};
    // COMPACT: the general register and the selector that a write may carry
    dr_i = (a_ds == DS_TSW) ? cnt[2:0] - 3'd2 : a_di;
    ds_i = (a_ds == DS_CS) ? CS : (a_ds == DS_ESEG) ? eseg : cnt[1:0] - 2'd2;
    dr_v = SHARE ? qr : R[dr_i]; ds_v = SHARE ? qx.s : S[ds_i];
    case (a_ds)
      DS_TB:  a_data = tb;
      DS_TC:  a_data = tc;
      DS_DIN: a_data = din[0];
      DS_IPN: a_data = I_ipn;
      DS_CS:  a_data = COMPACT ? ds_v : S[CS];
      DS_F:   a_data = fix(F);
      DS_RET: a_data = ret_ip;
      DS_REG: a_data = COMPACT ? dr_v : R[a_di];
      DS_ESC:  a_data = {I_mrm, I_op};
      DS_IP0:  a_data = I_ip0;
      DS_EA:   a_data = ea;
      DS_ESEG: a_data = COMPACT ? ds_v : S[eseg];
      DS_ERR:  a_data = errc;
      // the accessed bit of a segment, the busy bit of a TSS
      DS_AR:   a_data = {8'h00, din[2][15:8] | (din[2][12] ? 8'h01 : 8'h02)};
      // task switch: IP, FLAGS (NT cleared by IRET), AX-DI, ES, CS, SS, DS,
      // the back link, the old TSS access byte with the busy bit cleared
      DS_TSW:  case (cnt[3:0])
                 4'd0: a_data = ret_ip;
                 4'd1: a_data = fix(F) & ((fk == FK_IRET) ? 16'hBFFF : 16'hFFFF);
                 4'd10, 4'd11, 4'd12, 4'd13: a_data = COMPACT ? ds_v : S[cnt[1:0] - 2'd2];
                 4'd14: a_data = SHARE ? qx.s : tr_sel;
                 4'd15: a_data = {8'h00, din[0][15:8] & 8'hFD};
                 default: a_data = COMPACT ? dr_v : R[cnt[2:0] - 3'd2];
               endcase
      default: if (SHARE) a_data = (k == 7'd2) ? qx.l : (k == 7'd4) ? qx.b[15:0] : {8'hFF, qx.b[23:16]};
               else a_data = (k == 7'd2) ? (I_mrm[3] ? idt_lim : gdt_lim) :
                        (k == 7'd4) ? (I_mrm[3] ? idt_base[15:0] : gdt_base[15:0]) :
                                      {8'hFF, I_mrm[3] ? idt_base[23:16] : gdt_base[23:16]};
    endcase
  end
  assign a_addr   = a_base + {8'd0, a_off};
  assign eu_addr  = a_addr;
  assign eu_word  = a_word;
  // LOCK: every cycle of a locked instruction but its last request; of
  // that one only the first half of a split word after an earlier request
  assign eu_lock  = a_lk && !a_lr;
  assign eu_lockx = a_lk && a_lr && had_req;
  assign eu_fwd   = a_fwd;
  assign eu_wdata = a_data;
  assign jmp      = a_jmp && !pv && (ce || SHARE);
  assign jmp_ip   = a_jip;
  assign jmp_base = (a_far && (pe || lda)) ? c_base : a_far ? {4'd0, a_jsel, 4'd0} : (SHARE ? cs_b : B[CS]);
  // a memory or stack request in clock 2: no prefetch may start in clock 2
  assign pf_inhibit = start && (dw.early == EARLY_YES || (dw.early == EARLY_MEM && d_mem));

  // SHARE: the entries read in this processor clock. Port A: the segment of
  // the request, or the table of a descriptor read. Port X: the selector a
  // write or a new temporary carries, the limit of a table; in a descriptor
  // check the table in clock 2, then the register the check goes on with
  // (TR for its limit, SS before a new stack, the next selector of a new
  // task).
  always_comb begin
    logic [1:0] nx;
    case (sw.seg)
      SSG_ESEG: a_ent = {1'b0, eseg};
      SSG_SS:   a_ent = {1'b0, SS};
      SSG_SSEG: a_ent = {1'b0, sseg};
      default:  a_ent = {1'b0, ES};
    endcase
    if (s_cls == CL_ENTER) a_ent = {1'b0, SS};
    else if (sw.bk == BK_IDT) a_ent = E_IDT;
    else if (sw.bk == BK_DT) a_ent = (dl_m == DM_GATE) ? E_IDT : (dl_m == DM_TSP) ? E_TR : dl_sel[2] ? E_LDT : E_GDT;
    nx = (dl_m == DM_TLDT) ? SS : (dl_sg == SS) ? CS : (dl_sg == CS) ? DS : ES;
    // SLDT and STR; PUSH sreg; MOV r/m,sreg
    if (!busy_i) x_ent = h_0f ? {2'b11, h_mrm[3]} : h_op[7] ? {1'b0, h_mrm[4:3]} : {1'b0, h_op[4:3]};
    else if (s_cls == CL_DLD) begin
      if (k == 7'd2) case (dl_m)
        DM_GATE: x_ent = E_IDT;
        DM_TSS, DM_LDT, DM_TR: x_ent = E_GDT;
        DM_TLDT: x_ent = (dl_sel[15:2] == 14'd0) ? {1'b0, nx} : E_GDT;
        DM_TSEG: x_ent = (dl_sel[15:2] == 14'd0) ? {1'b0, nx} : dl_sel[2] ? E_LDT : E_GDT;
        default: x_ent = dl_sel[2] ? E_LDT : E_GDT;
      endcase
      else x_ent = (dl_m == DM_TSS) ? E_TR : (dl_m == DM_SS) ? {1'b0, SS} : {1'b0, nx};
    end
    else if (s_cls == CL_PTSK) x_ent = (cnt[3:1] == 3'b111) ? E_TR : {1'b0, cnt[1:0] - 2'd2};
    else if (sw.ds == DS_ESEG) x_ent = {1'b0, eseg};
    else if (sw.ds == DS_DT) x_ent = I_mrm[3] ? E_IDT : E_GDT;
    else x_ent = (s_cls == CL_INT && k == 7'd20) ? E_IDT : {1'b0, CS};
  end
  assign dv2 = (rsp == 3'd2) ? rd_data : din[2];
  generate if (SHARE) begin : g_seg
    palim286_segram u_a (.clk(clk), .wb(sr_b), .wa(sr_e), .d(sr_d), .rd(sh_ph == 3'd2), .ra(a_ent), .q(qa));
    palim286_segram u_x (.clk(clk), .wb(sr_b), .wa(sr_e), .d(sr_d), .rd(sh_ph == 3'd2), .ra(x_ent), .q(qx));
    palim286_gpram u_r (.clk(clk), .wb(gr_b), .wa(gr_i), .d(gr_d), .rd(sh_ph == 3'd5), .ra(dr_i), .q(qr));
    palim286_dromd u_dromd (.clk(clk), .rd(sh_ph == 3'd1), .a(head_da), .q(dw_d));
    palim286_sromd u_srom (.clk(clk), .rd(sh_ph == 3'd0), .uc(uc), .k(k[4:0]), .q(sq));
  end else begin : g_noseg
    assign qa = '0;
    assign qx = '0;
    assign sq = '0;
    assign dw_d = '0;
    assign qr = '0;
  end endgenerate
  assign cx_n = R[1] - {14'd0, cxd[1], cxd[0] || cxd == 2'd0};

  logic xf;                              // an exception started in this clock
  logic [6:0] sdly;                      // delay of a string fault
  // multiplier operands
  logic [16:0] mu_a, mu_b;
  logic        mu_go;
  logic [33:0] mu_p;
  logic [15:0] mu_h;
  assign mu_p = $signed(mu_a) * $signed(mu_b);
  assign mu_h = mu_p[31:16];
  // divider state
  logic [16:0] dv_rem;
  logic [15:0] dv_q, dv_d;
  // SHARE: the divider works on the fabric clocks of a processor clock with
  // one adder, two fabric clocks to a step. Operand clock: 1 load, 3 and 5
  // the magnitude of the dividend, 7 the overflow check (dv_f, used in the
  // next processor clock); then a quotient bit in fabric clock 3 of each
  // processor clock; at the end (count 40) 3 and 5 give the quotient and
  // the remainder their signs. The divisor (dv_s, dv_d) keeps its sign: it
  // is added or subtracted.
  logic        dv_s, dv_c, dv_f;
  logic        dv_go, dv_it, dv_fin;
  logic [1:0]  dv_as;                    // first operand: 0, dividend, shifted
  logic [16:0] dv_a, dv_b, dv_sum;
  logic        dv_ci, dv_co;
  logic        dvs_t, dvs_q;             // registered selects: the divisor; the quotient
  logic [15:0] dv_x;
  assign dv_go  = busy_i && ((s_cls == CL_DIV && cnt == 6'd0 && k == (is_mem ? 7'd5 : 7'd2)) || (s_cls == CL_AAM && k == 7'd2));
  assign dv_it  = busy_i && (s_cls == CL_DIV || (s_cls == CL_AAM && k != 7'd2)) && cnt != 6'd0 && !cnt[5];
  assign dv_fin = busy_i && s_cls == CL_DIV && cnt == 6'd40;
  assign dv_x   = (s_cls == CL_AAM) ? I_imm : !is_mem ? tb : (rsp == 3'd0) ? rd_data : din[0];
  always_comb begin
    dv_as = 2'd0; dv_ci = 1'b1; dv_b = {1'b1, ~dv_rem[15:0]};
    if (dvs_t) begin
      dv_as = dv_it ? 2'd2 : 2'd1;
      dv_b = {dv_s, dv_d} ^ {17{!dv_s}}; dv_ci = !dv_s;
    end else if (dvs_q) dv_b = {1'b1, ~dv_q};
    else dv_ci = dv_fin || dv_c;
    dv_a = dv_as[1] ? {dv_rem[15:0], dv_q[15]} : dv_as[0] ? dv_rem : 17'd0;
    {dv_co, dv_sum} = {1'b0, dv_a} + {1'b0, dv_b} + {17'd0, dv_ci};
  end
  logic        dv_qneg, dv_rneg;
  // two write ports into the register file for the variable-index writes
  logic        wp0_en, wp1_en;
  logic [2:0]  wp0_i, wp1_i;
  logic [15:0] wp0_v, wp1_v;
  logic [1:0]  wp0_m, wp1_m;                // byte lanes
  // COMPACT: each write has a fixed port; its value is named by a source
  // code and selected once per port (WV_X: the value given with the write)
  localparam logic [4:0] WV_X = 5'd0, WV_TB = 5'd1, WV_TBP2 = 5'd2, WV_TBP16 = 5'd3, WV_TBM16 = 5'd4,
                         WV_SPM2 = 5'd5, WV_SPP2 = 5'd6, WV_SPPI = 5'd7, WV_TE = 5'd8, WV_DV0 = 5'd9,
                         WV_DIN0 = 5'd10, WV_RD = 5'd11, WV_SI = 5'd12, WV_DI = 5'd13,
                         WV_CX = 5'd14;
  // SHARE: SP less the immediate, the high half of a product, a remainder;
  // tb, the operand offset and td as loaded with it
  localparam logic [4:0] WV_SPMI = 5'd15, WV_MH = 5'd16, WV_DR = 5'd17, WV_XT = 5'd18, WV_XEA = 5'd19,
                         WV_XTD = 5'd20;
  logic [4:0]  w0_s, w1_s;
  logic        w0_h, w1_h;

  // SHARE: the second register write
  always_comb begin
    la_os = OS_SP; la_oc = 16'd2; la_ci = 1'b0;
    case (p1_s)
      WV_TBP2:  la_os = OS_TB;
      WV_TBP16: begin la_os = OS_TB; la_oc = 16'd16; end
      WV_TBM16: begin la_os = OS_TB; la_oc = 16'hFFF0; end
      WV_SPM2:  la_oc = 16'hFFFE;
      WV_SPPI:  la_oc = I_imm;
      WV_SPMI:  begin la_oc = ~I_imm; la_ci = 1'b1; end
      WV_SI:    begin la_os = OS_SI; la_oc = step_d; end
      WV_DI:    begin la_os = OS_DI; la_oc = step_d; end
      WV_XT:    begin la_os = OS_TB; la_oc = 16'd0; end
      WV_XEA:   begin la_os = OS_EA; la_oc = 16'd0; end
      WV_XTD:   begin la_os = OS_TD; la_oc = 16'd0; end
      default:  ;
    endcase
  end
  logic [15:0] p1_y;
  assign p1_y = (p1_s == WV_MH) ? mu_h : (p1_s == WV_DR) ? dv_rem[15:0] : a_off;
  assign p1_x = p1_h ? {p1_y[7:0], p1_y[7:0]} : p1_y;

  // ------------------------------------------------------------ registers
  // k_x, u_x and the write ports wp0_*, wp1_* are this clock's working
  // values: set with blocking assignments, used at the end of the clock
  /* verilator lint_off BLKSEQ */
  always_ff @(posedge clk) begin
    if (rst) begin
      cxd <= 2'd0; ixq <= 1'b0; p1_en <= 1'b0; nes_p <= 1'b0; nds_p <= 1'b0; tl_p <= 1'b0;
      rpw <= 3'd0; xdly <= 5'd0; mu_go <= 1'b0; rq_held <= 1'b0; bh <= 1'b0; xpad <= 8'd0;
      pw <= 3'd0; ovr_pend <= 1'b0;
      for (int i = 0; i < 8; i++) R[i] <= 16'd0;
      S[ES] <= 16'd0; S[CS] <= 16'hF000; S[SS] <= 16'd0; S[DS] <= 16'd0; cpl <= 2'd0;
      for (int i = 0; i < 4; i++) begin L[i] <= 16'hFFFF; A[i] <= (i == 1) ? 8'h9B : 8'h93; end
      ldt_sel <= 16'd0; ldt_lim <= 16'd0; ldt_base <= 24'd0;
      tr_sel <= 16'd0; tr_lim <= 16'd0; tr_base <= 24'd0;
      dl_m <= DM_SEG; dl_sg <= 2'd0; dl_post <= 2'd0; dl_sel <= 16'd0;
      errc <= 16'd0; x_err <= 1'b0; x_sw <= 1'b0; x_exc <= 1'b0; x_df <= 1'b0; x_shut <= 1'b0; g_done <= 1'b0; g_trap <= 1'b0;
      f_ip <= 16'd0; f_cs <= 16'd0; c_lim <= 16'd0; c_base <= 24'd0; c_ar <= 8'd0; n_base <= 24'd0;
      fk <= FK_NONE; f_cpl <= 2'd0; f_in <= 1'b0; ts_new <= 1'b0;
      B[ES] <= 24'd0; B[CS] <= 24'hFF0000; B[SS] <= 24'd0; B[DS] <= 24'd0;
      F <= 16'h0002; IP <= 16'hFFF0; MSW <= 16'hFFF0;
      idt_base <= 24'd0; idt_lim <= 16'h03FF; gdt_base <= 24'd0; gdt_lim <= 16'hFFFF;
      halted <= 1'b0; shut <= 1'b0; inh <= 1'b0; trap <= 1'b0;
      nmi_prev <= 1'b0; nmi_pend <= 1'b0; nmi_mask <= 1'b0;
      busy_i <= 1'b0; s_cls <= CL_NONE; uc <= U_NONE; had_req <= 1'b0; k <= 7'd0; kend <= 7'd0; rsp <= 3'd0;
      retired_o <= 1'b0; fault_o <= 1'b0; fault_op_o <= 8'h00; inta_wait <= 1'b0;
      I_op <= 8'h00; I_mrm <= 8'h00; I_0f <= 1'b0; I_lock <= 1'b0; I_stop <= 1'b0;
      I_disp <= 16'd0; I_imm <= 16'd0; I_ip0 <= 16'd0; I_ipn <= 16'd0; I_seg <= 3'd0; I_rep <= 2'd0;
      eseg <= DS; ea <= 16'd0; w <= 1'b0; m_rd <= 1'b0; m_wr <= 1'b0; d_reg <= 1'b0; swap <= 1'b0;
      fl_wr <= 1'b0; is_mem <= 1'b0; aop <= 4'd0; dreg <= 3'd0; dsreg <= 1'b0;
      tb <= 16'd0; tc <= 16'd0; td <= 16'd0; te <= 16'd0; cnt <= 6'd0;
      for (int i = 0; i < 3; i++) din[i] <= 16'd0;
      vec <= 8'd0; ret_ip <= 16'd0;
    end else if (ce) begin
      k_x = k; u_x = uc;
      bb1 <= bus_busy;
      // a jump ends the locked run: a later split word is not locked
      if (a_req && eu_ack) had_req <= 1'b1;
      else if (a_jmp) had_req <= 1'b0;
      retired_o <= 1'b0;
      nmi_prev <= nmi;
      if (nmi_edge) nmi_pend <= 1'b1;
      if (dc_ovr) ovr_pend <= 1'b1;
      if (rd_done && busy_i) begin
        if (rsp < 3'd3) din[rsp[1:0]] <= rd_data;
        rsp <= rsp + 3'd1;
      end

      xq = 1'b0; xq_sh = 1'b0; xq_v = 8'd0; xq_rs = XR_I0; xq_dly = 7'd0; xq_ec = 16'd0;
      gq = 1'b0; gq_c = GQ_FIN; gq_k = 7'd0; jn = 1'b0; jn_k = 7'd0;
      kq = 3'd0;
      tdq = 1'b0; clq = 1'b0; clq_in = 1'b0; clq_lv = 2'd0; fq = 1'b0; fq_in = 1'b0; fq_lv = 2'd0; tgq = 1'b0; tnq = 1'b0;
      pq = 1'b0; pq_v = 8'd0; pq_c = 16'd0; iq = 1'b0; iq_v = 8'd0; iq_pre = 7'd0;
      sgq = 1'b0; sgq_sg = {1'b0, ES}; sgq_k = SK_REAL; sgq_vs = SV_DV0;
      dw_q = 1'b0; dw_e = 3'd0; trq = 1'b0; sw_b = 8'h00; sw_e = 3'd0; sw_d = '0;
      if (SHARE) begin nes_p <= 1'b0; nds_p <= 1'b0; tl_p <= load; tl_s <= l_segs; end
      dq = 1'b0; dq_ss = QS_DV0; dq_m = DM_SEG; dq_sg = 2'd0; dq_post = 2'd0; dq_ps = QP_ZERO;
      wp0_en = 1'b0; wp1_en = 1'b0;
      wp0_i = 3'd0; wp1_i = 3'd0; wp0_v = 16'd0; wp1_v = 16'd0; wp0_m = 2'd0; wp1_m = 2'd0;
      w0_s = WV_X; w1_s = WV_X; w0_h = 1'b0; w1_h = 1'b0;
      if (load) begin
        for (int i = 0; i < 8; i++) R[i] <= l_regs[i * 16 +: 16];
        for (int i = 0; i < 4; i++) begin
          S[i] <= l_segs[i * 16 +: 16];
          B[i] <= {4'd0, l_segs[i * 16 +: 16], 4'd0};
        end
        B[CS] <= l_csbase; cpl <= l_segs[17:16];
        IP <= l_ip; F <= fix(l_flags);
        halted <= 1'b0; shut <= 1'b0; inh <= 1'b0; trap <= 1'b0; busy_i <= 1'b0;
        nmi_pend <= 1'b0; nmi_mask <= 1'b0; inta_wait <= 1'b0; ovr_pend <= 1'b0; pw <= 3'd0;
      end else if (inta_wait) begin
        if (inta_ready) begin
          inta_wait <= 1'b0;
          busy_i <= 1'b1; s_cls <= CL_INT; u_x = pe ? U_PINT : U_INT; k_x = 7'd18; kend <= 7'd99; rsp <= 3'd0;
          vec <= intr_vector; ret_ip <= IP; halted <= 1'b0; I_stop <= 1'b1;
          x_err <= 1'b0; x_sw <= 1'b0; x_exc <= 1'b0; x_df <= 1'b0; x_shut <= 1'b0; g_done <= 1'b0;
          I_lock <= 1'b0; had_req <= 1'b0; fk <= FK_INT;
        end
      end else if (take_int) begin
        busy_i <= 1'b1; s_cls <= CL_INT; u_x = pe ? U_PINT : U_INT; rsp <= 3'd0; kend <= 7'd99; I_stop <= 1'b1;
        I_lock <= 1'b0; had_req <= 1'b0; ret_ip <= IP; halted <= 1'b0; k_x = 7'd17;
        x_err <= 1'b0; x_sw <= 1'b0; x_exc <= 1'b0; x_df <= 1'b0; x_shut <= 1'b0; g_done <= 1'b0;
        fk <= FK_INT;
        if (trap) begin vec <= 8'd1; trap <= 1'b0; end
        else if ((nmi_pend || nmi_edge) && !nmi_mask) begin vec <= 8'd2; nmi_pend <= 1'b0; nmi_mask <= 1'b1; end
        // the processor extension segment overrun: an external interrupt
        // with vector 9 and no acknowledge cycles (PRM 9-10, 9-11)
        else if (ovr_pend && !nmi_mask) begin vec <= 8'd9; ovr_pend <= 1'b0; end
        else begin busy_i <= 1'b0; inta_wait <= 1'b1; end
      end else if (start) begin
        dispatch();
      end else if (busy_i) begin
        script();
      end
      // SHARE: the end of the instruction, kq clocks from this one
      if (SHARE && kq != 3'd0) kend <= k + {4'd0, kq};
      if (COMPACT) begin
        if (clq) c_load_do(dval(3'd2), clq_in, clq_lv);
        if (fq) far_cont_do(fq_in, fq_lv);
        if (tdq) ts_take();
        if (tgq) ts_go_do();
        if (tnq) ts_next_do();
        if (pq) pm_fault_do(pq_v, pq_c);
        if (iq) int_start_do(iq_v, head[86:71], iq_pre);
        if (sgq) sg_apply();
        if (gq) go_apply();
        if (dq) dl_apply();
        if (xq) exc_apply();
      end
      // the rest of the count of a faulting repeated string, a clock later
      if (SHARE && cxd != 2'd0) begin wport(3'd1, cx_n, 2'b11, 1'b0, WV_CX); cxd <= 2'd0; end
      if (SHARE && ixq) begin wport(I_op[1] ? 3'd6 : 3'd7, 16'd0, 2'b11, 1'b0, I_op[1] ? WV_SI : WV_DI); ixq <= 1'b0; end
      if (SHARE) begin
        case (w0_s)
          WV_TB:   wp0_v = tb;
          WV_TE:   wp0_v = te;
          WV_DV0:  wp0_v = dval(3'd0);
          WV_DIN0: wp0_v = din[0];
          WV_RD:   wp0_v = rd_data;
          WV_CX:   wp0_v = cx_n;
          default: ;
        endcase
        if (w0_h) wp0_v[15:8] = wp0_v[7:0];
      end else if (COMPACT) begin
        // the value of each port from its source
        case (w0_s)
          WV_TB:    wp0_v = tb;
          WV_TBP2:  wp0_v = tb + 16'd2;
          WV_TBP16: wp0_v = tb + 16'd16;
          WV_TBM16: wp0_v = tb - 16'd16;
          WV_SPM2:  wp0_v = sp_m2;
          WV_SPP2:  wp0_v = R[4] + 16'd2;
          WV_TE:    wp0_v = te;
          WV_DV0:   wp0_v = dval(3'd0);
          WV_DIN0:  wp0_v = din[0];
          WV_RD:    wp0_v = rd_data;
          WV_SI:    wp0_v = R[6] + step_d;
          WV_DI:    wp0_v = R[7] + step_d;
          WV_CX:    wp0_v = cx_n;
          default:  ;
        endcase
        case (w1_s)
          WV_TB:    wp1_v = tb;
          WV_TBP2:  wp1_v = tb + 16'd2;
          WV_SPPI:  wp1_v = R[4] + I_imm;
          WV_DV0:   wp1_v = dval(3'd0);
          WV_RD:    wp1_v = rd_data;
          WV_SI:    wp1_v = R[6] + step_d;
          WV_DI:    wp1_v = R[7] + step_d;
          default:  ;
        endcase
        if (w0_h) wp0_v[15:8] = wp0_v[7:0];
        if (w1_h) wp1_v[15:8] = wp1_v[7:0];
      end
      if (wp0_en && !SHARE) begin
        if (wp0_m[0]) R[wp0_i][7:0] <= wp0_v[7:0];
        if (wp0_m[1]) R[wp0_i][15:8] <= wp0_v[15:8];
      end
      p1_en <= wp1_en; p1_i <= wp1_i; p1_m <= wp1_m; p1_s <= w1_s; p1_h <= w1_h;
      if (wp1_en && !SHARE) begin
        if (wp1_m[0]) R[wp1_i][7:0] <= wp1_v[7:0];
        if (wp1_m[1]) R[wp1_i][15:8] <= wp1_v[15:8];
      end
      rq_held <= k_x == k && u_x == uc && (rq_held || (sw.req && a_req && eu_ack));
      bh <= s_cls == CL_INT && k == 7'd22 && k_x == k;
      k <= k_x; uc <= u_x;
      if (!SHARE) sw_r <= srom[srom_addr(u_x, k_x)];
      if (SHARE) begin
        // the write into the segment registers, one in a processor clock
        if (dw_q) begin
          sw_e = dw_e; sw_b = WB_B | WB_A | WB_L | (lda ? 8'h00 : WB_S);
          sw_d.s = dl_sel; sw_d.l = din[0]; sw_d.a = dv2[15:8] | {7'd0, !lda}; sw_d.b = {dv2[7:0], din[1]};
        end else if (trq || (a_jmp && !pv && busy_i && a_far && (pe || lda))) begin
          sw_e = trq ? E_TR : {1'b0, CS}; sw_b = 8'hFF;
          sw_d.s = {f_cs[15:2], (trq || lda) ? f_cs[1:0] : f_cpl}; sw_d.l = c_lim; sw_d.a = c_ar;
          sw_d.b = trq ? n_base : c_base;
        end else if (sgq) begin
          sw_e = sgq_sg; sw_d.s = sg_v; sw_d.b = {4'd0, sg_v, 4'd0};
          case (sgq_k)
            SK_REAL: begin sw_b = 8'hFF; sw_d.l = 16'hFFFF; sw_d.a = 8'h93; end
            SK_NULL: sw_b = WB_S | WB_L | WB_A;
            default: sw_b = WB_S;
          endcase
        end
      end
    end
    // fabric clock (SHARE)
    if (SHARE) begin
      sh_ph <= (ce && !rst) ? 3'd0 : (sh_ph == 3'd7 && !rst) ? 3'd7 : sh_ph + 3'd1;
      if (rst || !ce) begin sw_b = 8'h00; sw_e = 3'd0; sw_d = '0; end
      // reset: every entry in turn, CS at F000 with base FF0000h, the IDT
      // limit 03FFh, no LDT and TR
      if (rst) begin
        sw_e = sh_ph; sw_b = 8'hFF; sw_d.l = 16'hFFFF; sw_d.a = 8'h93;
        case (sh_ph)
          {1'b0, CS}: begin sw_d.s = 16'hF000; sw_d.b = 24'hFF0000; sw_d.a = 8'h9B; end
          E_IDT: sw_d.l = 16'h03FF;
          E_LDT, E_TR: sw_d.l = 16'd0;
          default: ;
        endcase
      end else if (!ce) begin
        if (nes_p && sh_ph == 3'd0) begin sw_e = {1'b0, ES}; sw_b = WB_S | WB_A; end
        if (nds_p && sh_ph == 3'd1) begin sw_e = {1'b0, DS}; sw_b = WB_S | WB_A; end
        if (tl_p && !sh_ph[2]) begin
          sw_e = sh_ph; sw_b = WB_S | WB_B; sw_d.s = tl_s[sh_ph[1:0] * 16 +: 16];
          sw_d.b = (sh_ph == {1'b0, CS}) ? cs_b : {4'd0, tl_s[sh_ph[1:0] * 16 +: 16], 4'd0};
        end
      end
      sr_e <= sw_e; sr_b <= sw_b; sr_d <= sw_d;
      if (sr_b[5] && sr_e == {1'b0, CS}) begin
        cs_b <= sr_d.b;
        if (sr_b[2]) cs_l <= sr_d.l;
      end
      if (ce && load) cs_b <= l_csbase;
      if (sr_b[4] && sr_e == {1'b0, ES}) es_a <= sr_d.a;
      if (sr_b[4] && sr_e == {1'b0, DS}) ds_a <= sr_d.a;
      // the divider
      if (sh_ph[0]) begin
        dvs_t <= dv_it || sh_ph == 3'd5;
        dvs_q <= sh_ph == 3'd1;
      end
      if (dv_go) case (sh_ph)
        3'd1: begin
          logic nn, nd;
          nn = s_cls == CL_DIV && I_mrm[3] && (I_op[0] ? R[2][15] : R[0][15]);
          nd = s_cls == CL_DIV && I_mrm[3] && (I_op[0] ? dv_x[15] : dv_x[7]);
          dv_rneg <= nn; dv_qneg <= nn ^ nd; dv_s <= nd;
          dv_d <= {(s_cls == CL_DIV && I_op[0]) ? dv_x[15:8] : {8{nd}}, dv_x[7:0]};
          if (s_cls == CL_AAM) dv_rem <= 17'd0;
          else dv_rem <= {1'b0, I_op[0] ? R[2] : {8'd0, R[0][15:8]}};
          dv_q <= (s_cls == CL_DIV && I_op[0]) ? R[0] : {R[0][7:0], 8'd0};
        end
        3'd3: if (dv_rneg) begin dv_q <= dv_sum[15:0]; dv_c <= dv_co; end
        3'd5: if (dv_rneg) dv_rem <= {1'b0, I_op[0] ? dv_sum[15:8] : 8'd0, dv_sum[7:0]};
        3'd7: dv_f <= dv_co;
        default: ;
      endcase
      else if (dv_it && sh_ph == 3'd3) begin
        dv_rem <= dv_co ? dv_sum : dv_a;
        dv_q <= {dv_q[14:0], dv_co};
      end else if (dv_fin) begin
        if (sh_ph == 3'd3 && dv_qneg) dv_q <= dv_sum[15:0];
        if (sh_ph == 3'd5 && dv_rneg) dv_rem <= {1'b0, dv_sum[15:0]};
      end
      // the register file: the first write with ce, the second in clock 3
      if (!rst && !(ce && load)) begin
        logic        ren;
        logic [2:0]  ri;
        logic [1:0]  rm;
        logic [15:0] rv;
        // cpu_ce_i only enables the write: it comes from the board with one
        // fabric clock, too short to pass through the value as well
        if (!ce) begin wp0_i = 'x; wp0_m = 'x; wp0_v = 'x; end
        ren = wp0_en || p1_go;
        ri = p1_go ? p1_i : wp0_i; rm = p1_go ? p1_m : wp0_m; rv = p1_go ? p1_v : wp0_v;
        if (ren && rm[0]) R[ri][7:0] <= rv[7:0];
        if (ren && rm[1]) R[ri][15:8] <= rv[15:8];
        // a test load writes all of them in the clocks after it
        gr_b <= ren ? rm : {2{tl_p}}; gr_i <= ren ? ri : sh_ph; gr_d <= (tl_p && !ren) ? R[sh_ph] : rv;
      end else begin
        gr_b <= {2{rst}}; gr_i <= sh_ph; gr_d <= 16'd0;
      end
      if (ce || sh_ph == 3'd2) la_on <= ce;
      p1_go <= p1_en && !ce && sh_ph == 3'd2;
      p1_v <= p1_x;
      // working values, not registers
      sw_b = 8'h00; sw_e = 3'd0; sw_d = '0;
      wp0_en = 1'b0; wp0_i = 3'd0; wp0_v = 16'd0; wp0_m = 2'd0;
    end
  end
  /* verilator lint_on BLKSEQ */

  // ------------------------------------------------------------ scripts
  // Register side effects of clock k; requests and waits come from the
  // action block, hold keeps the clock number.
  task automatic script();
    logic [31:0] ar;
    logic [15:0] v;
    logic fin, again, ihold, jk;
    logic [6:0] kj;
    fin = 1'b0; again = 1'b0; ihold = 1'b0; jk = 1'b0; kj = 7'd0; xf = 1'b0; ld_c = 1'b0; ld_sg = ES;
    if (pv || sk_go) begin
      // a protection fault in place of a request or jump, or a push at offset
      // FFFFh: the stack pointer as before the instruction
      case (s_cls)
        CL_PUSHA, CL_POPA: wport(3'd4, tb, 2'b11, 1'b0, WV_TB);
        CL_POP: if (I_op == 8'hC9) wport(3'd4, tb, 2'b11, 1'b0, WV_TB);
        CL_ENTER: wport(3'd4, tb + 16'd2, 2'b11, 1'b0, WV_TBP2);

        CL_RET: if (SHARE) wport(3'd4, tb, 2'b11, 1'b0, WV_TB); else if (k != 7'd2) wport(3'd4, R[4] - 16'd2 - ((I_op == 8'hC2) ? I_imm : 16'd0), 2'b11, 1'b0, WV_X);
        CL_CALLM: if (is_mem && k == 7'd7) wport(3'd4, R[4] + 16'd2, 2'b11, 1'b0, WV_SPP2);
        default: ;
      endcase
      if (pv) pm_fault(pv_ss ? 8'd12 : 8'd13, 16'd0);
      else if (s_cls == CL_PUSHA || s_cls == CL_ENTER || s_cls == CL_LDESC) begin exc(8'd13, I_ip0, XR_I0, a_fwd ? 7'd15 : 7'd16); xf = 1'b1; end
      else begin
        // the shutdown cycle, from clock 20 of the interrupt script
        s_cls <= CL_INT; u_x = U_INT; k_x = 7'd20; kend <= 7'd99; vec <= 8'd8; x_shut <= 1'b1;
        I_lock <= 1'b0; I_stop <= 1'b1; xf = 1'b1;
      end
    end else
    // stack pointer and string index updates on accepted requests
    case (s_cls)
      CL_RM, CL_XCHG: begin
        if (k == 7'd2 && w && ea == 16'hFFFF && (m_rd || m_wr || s_cls == CL_XCHG)) begin
          exc(8'd13, I_ip0, XR_I0, 7'd4); xf = 1'b1;
        end else if (k == 7'd5 && rdy(3'd0) && s_cls == CL_XCHG) wr_reg(w, dreg, dval(3'd0), 1'b0, WV_DV0);
        else if (k == 7'd5 && m_rd && rdy(3'd0)) begin
          v = dval(3'd0);
          ar = u_r;
          if (aop == A_PASS) ar = {F, v};
          tc <= ar[15:0];
          if (fl_wr) F <= fix(ar[31:16]);
          if (d_reg) begin
            if (dsreg && pe) dl_go(v, QS_DV0, DM_SEG, dreg[1:0], 2'd0, 16'd0, QP_ZERO);
            else if (dsreg) rseg(dreg[1:0], v, SV_DV0);
            else if (I_0f && I_op != 8'h01) dl_go(v, QS_DV0, sysm(I_op, I_mrm[5:3]), 2'd0, 2'd0, 16'd0, QP_ZERO);
            else if (I_0f) MSW <= {MSW[15:4], v[3:1], MSW[0] | v[0]};
            else wr_reg(w, dreg, ar[15:0], 1'b0, WV_X);
          end
          if (m_wr) begin if (SHARE) kq = 3'd2; else kend <= 7'd7; end
        end
      end
      CL_PUSH, CL_CALL, CL_CALLF, CL_PUSHA, CL_PUSHM, CL_CALLM, CL_CALLFM: begin
        if (a_req && eu_ack && a_kind == K_MW) wport(3'd4, (s_cls == CL_PUSHA) ? tb - 16'd16 : sp_m2, 2'b11, 1'b0, (s_cls == CL_PUSHA) ? WV_TBM16 : WV_SPM2);
        if ((s_cls == CL_CALL || (s_cls == CL_CALLM && !is_mem)) && k == 7'd4 && eu_ack) fin = 1'b1;
        if (s_cls == CL_CALLF && k == 7'd10 && eu_ack) fin = 1'b1;
        if (s_cls == CL_CALLM && is_mem && k == 7'd7) fin = 1'b1;
        if (s_cls == CL_CALLFM && k == 7'd12 && eu_ack) fin = 1'b1;
        if ((s_cls == CL_PUSHM || s_cls == CL_CALLM || s_cls == CL_CALLFM) && is_mem && k == 7'd2 &&
            (ea == 16'hFFFF || (s_cls == CL_CALLFM && (ea == 16'hFFFF || ea == 16'hFFFD)))) begin exc(8'd13, I_ip0, XR_I0, 7'd4); xf = 1'b1; end
      end
      CL_JMPM, CL_JMPFM: if (is_mem && k == 7'd2 && (ea == 16'hFFFF || (s_cls == CL_JMPFM && (ea == 16'hFFFF || ea == 16'hFFFD)))) begin
        exc(8'd13, I_ip0, XR_I0, 7'd16); xf = 1'b1;
      end
      CL_POP, CL_POPM, CL_RET, CL_RETF, CL_IRET: if (k == 7'd2 && R[4] == 16'hFFFF) begin
        // a stack word across the segment end; LEAVE keeps its SP
        if (I_op == 8'hC9) wport(3'd4, tb, 2'b11, 1'b0, WV_TB);
        exc(8'd13, I_ip0, XR_I0, 7'd16); xf = 1'b1;
      end else begin
        if (a_req && eu_ack && a_kind == K_MR) wport(3'd4, R[4] + 16'd2, 2'b11, 1'b0, WV_SPP2);
        if (k == 7'd5 && rdy(3'd0) && s_cls == CL_POP) begin
          v = dval(3'd0);
          if (dsreg && pe) dl_go(v, QS_DV0, DM_SEG, dreg[1:0], 2'd1, 16'd0, QP_ZERO);
          else if (dsreg) begin
            rseg(dreg[1:0], v, SV_DV0);
            if (dreg[1:0] == SS) inh <= 1'b1;
          end else if (fl_wr) F <= pflags(v);
          else wport(dreg, v, 2'b11, 1'b1, WV_DV0);
        end
        // a popped word for a memory operand at offset FFFFh: #13 after SP moved
        if (k == 7'd6 && s_cls == CL_POPM && is_mem && ea == 16'hFFFF) begin exc(8'd13, I_ip0, XR_I0, 7'd16); xf = 1'b1; end
        if (k == 7'd5 && rdy(3'd0) && s_cls == CL_POPM) begin
          if (!is_mem) wport(dreg, dval(3'd0), 2'b11, 1'b1, WV_DV0);
          else tc <= dval(3'd0);
        end
        if (k == 7'd5 && rdy(3'd0) && s_cls == CL_RET && I_op == 8'hC2) wport(3'd4, R[4] + I_imm, 2'b11, 1'b1, WV_SPPI);
        if (k == 7'd7 && rdy(3'd1) && s_cls == CL_RETF && I_op == 8'hCA) wport(3'd4, R[4] + I_imm, 2'b11, 1'b1, WV_SPPI);
        if (k == 7'd10 && rdy(3'd2) && s_cls == CL_IRET && !pe) F <= fix(din[0]);
        if (a_jmp) fin = 1'b1;
      end
      CL_INT: begin
        if (xdly != 5'd0) xdly <= xdly - 5'd1;
        if (k == 7'd20 && int_over && vec != 8'd8) begin vec <= 8'd8; again = 1'b1; end
        else if (k == 7'd20 && int_over) begin if (eu_ack) begin shut <= 1'b1; fin = 1'b1; end end
        if (a_req && eu_ack && a_kind == K_MW) wport(3'd4, sp_m2, 2'b11, 1'b0, WV_SPM2);
        if (k == 7'd22) begin if (!(pe && g_trap)) F[FI] <= 1'b0; F[FT] <= 1'b0; F[14] <= 1'b0; end
        // protected mode: no error code, no push in clock 27
        if (pe && k == 7'd26 && !x_er && !hold) begin jk = 1'b1; kj = 7'd28; end
        // after the old SS and SP of an inward change: FLAGS
        if (pe && k == 7'd34 && !hold) begin jk = 1'b1; kj = 7'd21; end
        if (k == 7'd20 && pe && !g_done && xdly == 5'd0 && !int_over) begin
          dl_go({5'd0, vec, 3'b000}, QS_VEC, DM_GATE, 2'd0, 2'd0, 16'd0, QP_ZERO);
        end
        if (a_jmp) fin = 1'b1;
      end
      CL_DLD: dld_step();
      CL_PFAR: far_step(fin, jk, kj);
      CL_PTSK: ts_step(fin, jk, kj);
      CL_LDALL: la_step(fin, jk, kj);
      CL_HLT: if (eu_ack) begin halted <= 1'b1; fin = 1'b1; end
      // ESC: the processor checks the first word of a memory operand;
      // FNSTSW AX takes the status word read from port 00FAh
      CL_ESC: if (npx_go && is_mem && esc_pv) begin exc(esc_ss ? 8'd12 : 8'd13, I_ip0, XR_I0, 7'd27); xf = 1'b1; end
              else if (uc == U_ESC_AX && k == 7'd16 && rdy(3'd0)) wport(3'd0, dval(3'd0), 2'b11, 1'b0, WV_DV0);
      CL_IN: if (k == 7'd5 && rdy(3'd0)) wr_reg(I_op[0], 3'd0, dval(3'd0), 1'b0, WV_DV0);
      CL_LXS: if (k == 7'd2 && (ea == 16'hFFFF || ea == 16'hFFFD)) begin exc(8'd13, I_ip0, XR_I0, 7'd4); xf = 1'b1; end
      else if (k == 7'd7 && rdy(3'd1) && pe) dl_go(dval(3'd1), QS_DV1, DM_SEG, I_op[0] ? DS : ES, 2'd2, din[0], QP_DIN0);
      else if (k == 7'd7 && rdy(3'd1)) begin
        wport(dreg, din[0], 2'b11, 1'b0, WV_DIN0);
        rseg(I_op[0] ? DS : ES, dval(3'd1), SV_DV1);
      end
      CL_BOUND: begin
        if (k == 7'd2 && (ea == 16'hFFFF || ea == 16'hFFFD)) begin exc(8'd13, I_ip0, XR_I0, 7'd4); xf = 1'b1; end
        else if (k == 7'd7 && rdy(3'd1) &&
            ($signed(tb) < $signed(din[0]) || $signed(tb) > $signed(dval(3'd1)))) begin
          // the upper bound is checked three clocks after the lower one
          exc(8'd5, I_ip0, XR_I0, ($signed(tb) < $signed(din[0])) ? 7'd5 : 7'd8); xf = 1'b1; end
      end
      CL_POPA: begin
        if (popa_f) begin
          if (k == 7'd2 && tb == 16'hFFF1) begin exc(8'd13, I_ip0, XR_I0, 7'd16); xf = 1'b1; end
          else if (k >= 7'd4 && rdy(3'd0)) begin exc(8'd13, I_ip0, XR_I0, 7'd15); xf = 1'b1; end
        end
        else begin
        if (a_req && eu_ack) wport(3'd4, tb + 16'd16, 2'b11, 1'b0, WV_TBP16);
        if (rd_done) begin
          cnt <= cnt + 6'd1;
          if (cnt[2:0] == 3'd0) wport(3'd0, rd_data, 2'b11, 1'b1, WV_RD);
          else if (cnt[2:0] != 3'd4) wport(3'd0 - cnt[2:0], rd_data, 2'b11, 1'b1, WV_RD);
        end
        end
      end
      CL_SHF, CL_MUL, CL_DIV: if (is_mem && k == 7'd2 && ea == 16'hFFFF && (s_cls == CL_SHF ? w : I_op[0])) begin
        exc(8'd13, I_ip0, XR_I0, 7'd4); xf = 1'b1;
      end else case (s_cls)
        CL_SHF: shf_step();
        CL_MUL: if (mu_go) mul_end();
                else if (k == (is_mem ? 7'd5 : 7'd2) && (!is_mem || rdy(3'd0))) mul_now(is_mem ? dval(3'd0) : tb);
        default: div_step(xf);
      endcase
      CL_AAM: begin
        // AL divided by the immediate on the divider, eight steps
        if (k == 7'd2) begin
          if (!SHARE) begin dv_d <= {8'd0, I_imm[7:0]}; dv_rem <= 17'd0; dv_q <= {R[0][7:0], 8'd0}; end
          cnt <= 6'd8;
        end else if (cnt != 6'd0 && cnt < 6'd32) dv_iter();
        else if (cnt == 6'd40) begin
          wport(3'd0, {dv_q[7:0], dv_rem[7:0]}, 2'b11, 1'b0, WV_X); cnt <= 6'd41;
        end else if (cnt == 6'd41) begin
          F[FZ] <= R[0][7:0] == 8'd0; F[FS] <= R[0][7]; F[FP] <= parity8(R[0][7:0]); cnt <= 6'd0;
        end
      end
      CL_STR: begin
        if (rpw != 3'd0) rpw <= rpw - 3'd1;
        else if (str_fault) begin
          // the indexes already stepped, up to the faulting operand, and the
          // count of a repeated string
          if (SHARE) begin
            // both indexes of MOVS and CMPS: the other one a clock later
            wport((I_op == 8'hA5 || I_op == 8'hAD || I_op == 8'h6F) ? 3'd6 : 3'd7, 16'd0, 2'b11, 1'b0,
                  (I_op == 8'hA5 || I_op == 8'hAD || I_op == 8'h6F) ? WV_SI : WV_DI);
            ixq <= (I_op == 8'hA5 && R[6] != 16'hFFFF) || (I_op == 8'hA7 && R[7] != 16'hFFFF);
          end else case (I_op)
            8'hA5: begin wport(3'd6, R[6] + step_d, 2'b11, 1'b0, WV_SI); if (R[6] != 16'hFFFF) wport(3'd7, R[7] + step_d, 2'b11, 1'b1, WV_DI); end
            8'hA7: begin wport(3'd7, R[7] + step_d, 2'b11, 1'b0, WV_DI); if (R[7] != 16'hFFFF) wport(3'd6, R[6] + step_d, 2'b11, 1'b1, WV_SI); end
            8'hAD, 8'h6F: wport(3'd6, R[6] + step_d, 2'b11, 1'b0, WV_SI);
            default: wport(3'd7, R[7] + step_d, 2'b11, 1'b0, WV_DI);
          endcase
          // the count of a repeated string: one step for a faulting read,
          // two for a faulting write; CMPS one less
          if (SHARE) begin
            if (I_rep[1])
              case (I_op)
                8'hA5: cxd <= (R[6] != 16'hFFFF) ? 2'd2 : 2'd1;
                8'hA7: cxd <= (R[7] != 16'hFFFF) ? 2'd1 : 2'd0;
                8'hAD, 8'hAF, 8'h6F: cxd <= 2'd1;
                default: cxd <= 2'd2;
              endcase
          end else if (I_rep[1])
            case (I_op)
              8'hA5: R[1] <= R[1] - ((R[6] != 16'hFFFF) ? 16'd2 : 16'd1);
              8'hA7: R[1] <= R[1] - ((R[7] != 16'hFFFF) ? 16'd1 : 16'd0);
              8'hAD, 8'hAF, 8'h6F: R[1] <= R[1] - 16'd1;
              default: R[1] <= R[1] - 16'd2;
            endcase
          // a later iteration of a repeated string waits for its last
          // transfer to end
          if (!I_rep[1]) sdly = 7'd16;
          else if (!had_req) sdly = 7'd19;
          else case (I_op)
            8'hA5: sdly = 7'd21;
            8'hAB: sdly = 7'd20;
            8'hA7: sdly = 7'd4;
            default: sdly = 7'd19;
          endcase
          I_lock <= 1'b0; exc(8'd13, I_ip0, XR_I0, sdly); xf = 1'b1;
        end
        else if (!pe && sw.req && !g_ok && (sw.gd == SG_SIFF || sw.gd == SG_DIFF) && rdy(3'd0)) begin
          // the second operand at FFFFh: the first transfer and its index
          // step are done; the faulting index steps too
          if (sw.gd == SG_SIFF) wport(3'd6, R[6] + step_d, 2'b11, 1'b0, WV_SI); else wport(3'd7, R[7] + step_d, 2'b11, 1'b0, WV_DI);
          if (SHARE) begin if (I_rep[1]) cxd <= (I_op == 8'hA7) ? 2'd1 : 2'd2; end
          else if (I_rep[1]) R[1] <= R[1] - ((I_op == 8'hA7) ? 16'd1 : 16'd2);
          I_lock <= 1'b0; exc(8'd13, I_ip0, XR_I0, I_rep[1] ? 7'd18 : (I_op == 8'hA7 ? 7'd15 : 7'd16)); xf = 1'b1;
        end
        else str_step(fin, again);
      end
      CL_ENTER: enter_step(fin, jk, kj);
      CL_LDESC: if (I_mrm[4] && k == 7'd9 && rdy(3'd2)) begin
        v = dval(3'd2);
        dw_q = 1'b1; dw_e = I_mrm[3] ? E_IDT : E_GDT;
        if (I_mrm[3]) begin idt_lim <= din[0]; idt_base <= {v[7:0], din[1]}; end
        else begin gdt_lim <= din[0]; gdt_base <= {v[7:0], din[1]}; end
      end
      default: ;
    endcase
    // ESC and WAIT: BUSY looked at again five clocks later; an interrupt
    // ends the wait with IP at the instruction; ERROR is #16
    if (npx_k2 && !pv) begin
      if (pw != 3'd0) pw <= pw - 3'd1;
      else if (npx_quit) begin IP <= I_ip0; fin = 1'b1; end
      else if (npx_wait) pw <= 3'd4;
      else if (npx_err) begin exc(8'd16, I_ip0, XR_I0, 7'd4); xf = 1'b1; end
    end
    // protected mode: far JMP, CALL, RET and IRET go to their descriptor
    // checks once the pointer is read
    if (pe && !xf) begin
      if ((s_cls == CL_JMPFM || s_cls == CL_CALLFM || s_cls == CL_RETF) && k == 7'd7 && rdy(3'd1))
        far_go(dval(3'd1), QS_DV1, din[0], (s_cls == CL_RETF) ? DM_RET : DM_FAR, 16'd0, QP_ZERO);
      else if (s_cls == CL_IRET && k == 7'd10 && rdy(3'd2)) far_go(dval(3'd2), QS_DV2, din[1], DM_RET, din[0], QP_DIN0);
    end
    // one load path into the caches of ES, SS and DS (MOV, POP, LDS, LES,
    // the new stack of a privilege change, the registers of a new task,
    // LOADALL): limit, base 15-0, access byte and base 23-16 in din order
    if (ld_c) begin
      v = dval(3'd2);
      dw_q = 1'b1; dw_e = {1'b0, ld_sg};
      if (!lda) S[ld_sg] <= dl_sel;
      B[ld_sg] <= {v[7:0], din[1]}; L[ld_sg] <= din[0]; A[ld_sg] <= v[15:8] | {7'd0, !lda};
    end
    if (pe && sw.jmp && sw.fj && xpad != 8'd0) xpad <= xpad - 8'd1;
    if (a_jmp && !pv) begin
      IP <= a_jip;
      // protected mode, and LOADALL in either mode: CS from the CS
      // temporaries (LOADALL keeps the loaded selector as it is)
      if (a_far && (pe || lda)) begin
        S[CS] <= {f_cs[15:2], lda ? f_cs[1:0] : f_cpl}; cpl <= f_cpl;
        B[CS] <= c_base; L[CS] <= c_lim; A[CS] <= c_ar; g_done <= 1'b0;
      end else if (a_far) begin
        // real mode (LOADALL memo p.3): limit FFFFh, a writable data segment
        // of DPL 0; no privilege levels in real mode (PRM 3-28), so CPL 0
        if (SHARE) begin sgq = 1'b1; sgq_sg = {1'b0, CS}; sgq_k = SK_REAL; sgq_vs = SV_JSEL; end
        S[CS] <= a_jsel; B[CS] <= {4'd0, a_jsel, 4'd0}; L[CS] <= 16'hFFFF; A[CS] <= 8'h93; cpl <= 2'd0;
      end
      if (s_cls == CL_JMP || s_cls == CL_JMPF || s_cls == CL_JMPM || s_cls == CL_JMPFM) fin = 1'b1;
    end
    if (!hold && !xf) begin
      if (again && s_cls == CL_STR) begin k_x = 7'd2; rsp <= 3'd0; end
      else if (again) k_x = 7'd20;
      else if (jk) k_x = kj;
      else if (fin || (SHARE ? k == kend : k >= kend)) begin
        busy_i <= 1'b0; retired_o <= 1'b1; k_x = 7'd0;
      end else k_x = k + 7'd1;
    end
  endtask


  task automatic shf_step();
    logic [16:0] r1;
    logic [15:0] cur;
    logic go;
    go = 1'b0; cur = tc;
    if (!te[0] && k == (is_mem ? 7'd5 : 7'd2) && (!is_mem || rdy(3'd0))) begin
      cur = is_mem ? dval(3'd0) : tb; te[0] <= 1'b1; go = 1'b1;
      if (cnt == 6'd0) tc <= cur;
    end else if (te[0]) go = 1'b1;
    if (go && cnt != 6'd0) begin
      r1 = shift1(aop[2:0], w, cur, F[FC]);
      tc <= r1[15:0]; F[FC] <= r1[16];
      cnt <= cnt - 6'd1;
      if (cnt == 6'd1) begin
        F <= fix(shift_flags(aop[2:0], w, cur, r1[15:0], r1[16], F));
        if (!is_mem) wr_reg(w, dreg, r1[15:0], 1'b0, WV_X);
      end
    end
  endtask

  // the operands are taken in one clock and the product written in the next
  task automatic mul_now(input logic [15:0] x);
    logic sg;
    sg = I_op[7:4] == 4'h6 || I_mrm[3];
    if (I_op[7:4] == 4'h6) begin mu_a <= {x[15], x}; mu_b <= {tc[15], tc}; end
    else if (I_op[0]) begin mu_a <= {sg & x[15], x}; mu_b <= {sg & R[0][15], R[0]}; end
    else begin mu_a <= {{9{sg & x[7]}}, x[7:0]}; mu_b <= {{9{sg & R[0][7]}}, R[0][7:0]}; end
    mu_go <= 1'b1;
  endtask

  task automatic mul_end();
    logic [33:0] pp;
    logic [31:0] p;
    logic big;
    pp = mu_p;
    p = pp[31:0];
    mu_go <= 1'b0;
    if (I_op[7:4] == 4'h6) begin
      wport(dreg, p[15:0], 2'b11, 1'b0, WV_X);
      big = p[31:16] != {16{p[15]}};
    end else if (I_op[0]) begin
      wport(3'd0, p[15:0], 2'b11, 1'b0, WV_X); wport(3'd2, p[31:16], 2'b11, 1'b1, SHARE ? WV_MH : WV_X);
      big = I_mrm[3] ? (p[31:16] != {16{p[15]}}) : (p[31:16] != 16'd0);
    end else begin
      wport(3'd0, p[15:0], 2'b11, 1'b0, WV_X);
      big = I_mrm[3] ? (p[15:8] != {8{p[7]}}) : (p[15:8] != 8'd0);
    end
    F[FC] <= big; F[FO] <= big;
  endtask

  // Division: one quotient bit per clock after the operand clock.
  // one restoring division step
  task automatic dv_iter();
    logic [16:0] t;
    t = {dv_rem[15:0], dv_q[15]};
    if (SHARE) ;
    else if (t >= {1'b0, dv_d}) begin dv_rem <= t - {1'b0, dv_d}; dv_q <= {dv_q[14:0], 1'b1}; end
    else begin dv_rem <= t; dv_q <= {dv_q[14:0], 1'b0}; end
    cnt <= cnt - 6'd1;
    if (cnt == 6'd1) cnt <= 6'd40;
  endtask

  task automatic div_step(output logic xo);
    logic [15:0] x, hi, lo, dm;
    logic [16:0] t;
    logic neg_n, neg_d, ok;
    logic [15:0] q, r;
    xo = 1'b0;
    if (k == (is_mem ? 7'd5 : 7'd2) && cnt == 6'd0) begin
      if (!is_mem || rdy(3'd0)) begin
        x = is_mem ? dval(3'd0) : tb;
        if (I_op[0]) begin hi = R[2]; lo = R[0]; dm = x; end
        else begin hi = {8'd0, R[0][15:8]}; lo = {R[0][7:0], 8'd0}; dm = {8'd0, x[7:0]}; end
        neg_n = I_mrm[3] && (I_op[0] ? R[2][15] : R[0][15]);
        neg_d = I_mrm[3] && (I_op[0] ? x[15] : x[7]);
        if (neg_n) begin
          if (I_op[0]) {hi, lo} = -{hi, lo};
          else begin {hi[7:0], lo[15:8]} = -{R[0][15:8], R[0][7:0]}; end
        end
        if (neg_d) dm = I_op[0] ? -x : {8'd0, -x[7:0]};
        if (!SHARE) begin
          dv_d <= dm; dv_rem <= {1'b0, hi}; dv_q <= lo;
          dv_qneg <= neg_n ^ neg_d; dv_rneg <= neg_n;
        end
        if (!SHARE && (dm == 16'd0 || hi >= dm)) begin
          exc(8'd0, I_ip0, XR_I0, !I_mrm[3] ? (I_op[0] ? 7'd22 : 7'd14) : (I_op[0] ? 7'd27 : 7'd19)); xo = 1'b1;
          I_lock <= 1'b0;                       // the #0 sequence runs unlocked
        end
        else begin cnt <= I_op[0] ? 6'd16 : 6'd8; end
      end
    // SHARE: the overflow of the operand clock, found a clock later
    end else if (SHARE && dv_f && (I_op[0] ? cnt[4] : cnt[3]) && !cnt[5]) begin
      exc(8'd0, I_ip0, XR_I0, !I_mrm[3] ? (I_op[0] ? 7'd21 : 7'd13) : (I_op[0] ? 7'd26 : 7'd18)); xo = 1'b1;
      I_lock <= 1'b0;
    end else if (cnt != 6'd0 && cnt < 6'd32) dv_iter();
    else if (SHARE && cnt == 6'd40) cnt <= 6'd41;
    else if (cnt == (SHARE ? 6'd41 : 6'd40)) begin
      q = dv_qneg ? -dv_q : dv_q;
      r = dv_rneg ? -dv_rem[15:0] : dv_rem[15:0];
      ok = 1'b1;
      if (SHARE) begin
        q = dv_q; r = dv_rem[15:0];
        // a quotient of the wrong sign does not fit
        ok = !I_mrm[3] || (I_op[0] ? q[15] : q[7]) == dv_qneg || (dv_qneg && (I_op[0] ? q == 16'd0 : q[7:0] == 8'd0));
      end else if (I_mrm[3]) begin
        if (I_op[0]) ok = dv_qneg ? (dv_q <= 16'h8000) : (dv_q <= 16'h7FFF);
        else ok = dv_qneg ? (dv_q[7:0] <= 8'h80 && dv_q[15:8] == 8'd0) : (dv_q <= 16'h007F);
      end
      if (!ok) begin exc(8'd0, I_ip0, XR_I0, SHARE ? 7'd9 : 7'd10); xo = 1'b1; I_lock <= 1'b0; end
      else begin
        if (I_op[0]) begin wport(3'd0, q, 2'b11, 1'b0, WV_X); wport(3'd2, r, 2'b11, 1'b1, SHARE ? WV_DR : WV_X); end
        else wport(3'd0, {r[7:0], q[7:0]}, 2'b11, 1'b0, WV_X);
        cnt <= SHARE ? 6'd42 : 6'd41;
        if (SHARE) kq = I_mrm[3] ? 3'd5 : 3'd2;
        else kend <= k + (I_op[0] ? (I_mrm[3] ? 7'd6 : 7'd3) : (I_mrm[3] ? 7'd6 : 7'd3));
      end
    end
  endtask

  // String step; again restarts the iteration.
  task automatic str_step(output logic fin, output logic again);
    logic [6:0] kl;
    logic [31:0] ar;
    logic [15:0] cx;
    logic cont;
    fin = 1'b0; again = 1'b0;
    if (a_req && eu_ack) begin
      case (I_op)
        8'hA4, 8'hA5, 8'h6C, 8'h6D: begin
          if (a_kind == K_MR) wport(3'd6, R[6] + step_d, 2'b11, 1'b0, WV_SI);
          if (a_kind == K_MW) wport(3'd7, R[7] + step_d, 2'b11, 1'b0, WV_DI);
        end
        8'hAA, 8'hAB, 8'hAE, 8'hAF: wport(3'd7, R[7] + step_d, 2'b11, 1'b0, WV_DI);
        8'hAC, 8'hAD, 8'h6E, 8'h6F: if (a_kind == K_MR) wport(3'd6, R[6] + step_d, 2'b11, 1'b0, WV_SI);
        default: if (k == 7'd2) wport(3'd7, R[7] + step_d, 2'b11, 1'b0, WV_DI); else wport(3'd6, R[6] + step_d, 2'b11, 1'b0, WV_SI);  // CMPS
      endcase
    end
    // data
    if ((I_op[7:1] == 7'b1010110) && k == 7'd5 && rdy(3'd0)) wr_reg(I_op[0], 3'd0, dval(3'd0), 1'b1, WV_DV0);
    if ((I_op[7:1] == 7'b1010111) && k == 7'd5 && rdy(3'd0)) begin
      ar = u_r; F <= fix(ar[31:16]);
    end
    if ((I_op[7:1] == 7'b1010011) && k == 7'd7 && rdy(3'd1)) begin
      ar = u_r; F <= fix(ar[31:16]);
    end
    // end of an iteration
    case (I_op[7:1])
      7'b1010010: kl = I_rep[1] ? 7'd5 : 7'd7;     // MOVS
      7'b1010101: kl = I_rep[1] ? 7'd4 : 7'd3;     // STOS
      7'b1010110: kl = 7'd5;                       // LODS
      7'b1010111: kl = I_rep[1] ? 7'd9 : 7'd7;     // SCAS
      7'b1010011: kl = I_rep[1] ? 7'd10 : 7'd8;    // CMPS
      7'b0110110: kl = I_rep[1] ? 7'd5 : 7'd7;     // INS
      default:    kl = 7'd5;                       // OUTS
    endcase
    if (k == kl && !hold) begin
      if (!I_rep[1]) fin = 1'b1;
      else begin
        cx = cx_m1;
        // SHARE: LODS writes AX in this clock, and its count in the next
        if (SHARE && I_op[7:1] == 7'b1010110) cxd <= 2'd1;
        else if (SHARE) wport(3'd1, cx, 2'b11, 1'b0, WV_CX); else R[1] <= cx;
        cont = cx != 16'd0;
        if (I_op[7:1] == 7'b1010111 || I_op[7:1] == 7'b1010011) cont = cont && (F[FZ] == I_rep[0]);
        if (cont && int_req) begin IP <= I_ip0; fin = 1'b1; end
        else if (cont) again = 1'b1;
        else if (I_op[7:1] == 7'b1010101) fin = 1'b1;   // STOS leaves the loop at once
        else if (SHARE) kq = (I_op[0] && R[7][0] && (I_op[7:1] == 7'b1010010 || I_op[7:1] == 7'b0110110)) ? 3'd3 : 3'd1;
        else kend <= kl + ((I_op[0] && R[7][0] && (I_op[7:1] == 7'b1010010 || I_op[7:1] == 7'b0110110)) ? 7'd3 : 7'd1);   // leaving the loop takes a clock more, three after a split MOVS or INS write
      end
    end
  endtask


  task automatic enter_step(output logic fin, output logic jk, output logic [6:0] kj);
    fin = 1'b0; jk = 1'b0; kj = 7'd0;
    if (a_req && eu_ack && a_kind == K_MW) wport(3'd4, sp_m2, 2'b11, 1'b0, WV_SPM2);
    if (k == 7'd4) begin
      if (cnt == 6'd0) te <= 16'h0012;        // te[4]: level 0
      else if (cnt == 6'd1) te <= 16'd1;
      else begin te <= 16'd0; cnt <= cnt - 6'd1; end
    end
    if (te[1:0] == 2'd0 && k == 7'd7 && td == 16'd1 && !pe) begin
      // a frame pointer word across the segment end: SP is restored
      wport(3'd4, tb + 16'd2, 2'b11, 1'b1, WV_TBP2); exc(8'd13, I_ip0, XR_I0, 7'd16); xf = 1'b1;
    end
    if (te[1:0] == 2'd0 && k == 7'd7 && eu_ack) td <= td - 16'd2;
    if (te[1:0] == 2'd0 && k == 7'd10) begin
      if (cnt == 6'd1) te <= 16'd9; else cnt <= cnt - 6'd1;
      jk = 1'b1; kj = 7'd7;
    end
    if (te[1:0] == 2'd1 && k == (te[3] ? 7'd9 : 7'd7) && eu_ack) te[1:0] <= 2'd2;
    if (te[1:0] == 2'd2 && k >= 7'd5) begin
      // once, after the last push: BP takes the frame, SP drops by the size
      if (!te[2]) begin wport(3'd5, tb, 2'b11, 1'b0, WV_TB); wport(3'd4, R[4] - I_imm, 2'b11, 1'b1, SHARE ? WV_SPMI : WV_X); te[2] <= 1'b1; end
      if (k >= (te[3] ? 7'd15 : (te[4] ? 7'd10 : 7'd13))) fin = 1'b1;
    end
  endtask

  // ------------------------------------------------------------ dispatch
  // First clock of an instruction, from its dispatch word.
  task automatic dispatch();
    logic [7:0] op;
    logic [2:0] rg, rm;
    logic mem, ww, ud, cslf, iof;
    logic [7:0] uv;
    logic [31:0] ar;
    op = h_op; rg = h_mrm[5:3]; rm = h_mrm[2:0];
    mem = d_mem;
    ww = op[0];
    I_op <= op; I_mrm <= h_mrm; I_0f <= h_0f; I_disp <= h_disp; I_imm <= head[48:33];
    I_seg <= head[51:49]; I_lock <= head[52]; I_rep <= head[54:53];
    I_ip0 <= head[70:55]; I_ipn <= head[86:71]; I_stop <= head[88];
    IP <= head[86:71];
    eseg <= h_seg; ea <= h_ea;
    busy_i <= 1'b1; k_x = 7'd2; rsp <= 3'd0;
    inh <= 1'b0;
    fault_op_o <= op;
    trap <= F[FT];
    xpad <= 8'd0;
    had_req <= 1'b0;
    if (dw.cls == CL_ESC) vec <= 8'h3E;    // processor extension ports 00F8h, 00FCh
    s_cls <= dw.cls; u_x = mem ? dw.ucm : dw.ucr; kend <= d_kend; is_mem <= mem; w <= d_w;
    // FNSTSW AX (DF E0): the register form writes and then the read of 00FAh
    if (dw.cls == CL_ESC && op == 8'hDF && h_mrm == 8'hE0) begin u_x = U_ESC_AX; kend <= 7'd16; end
    aop <= d_aop; fl_wr <= dw.flwr; d_reg <= mem ? dw.drm : dw.drr;
    m_rd <= mem && dw.mrd; m_wr <= mem && dw.mwr; swap <= dw.swap;
    dsreg <= dw.dsr; dreg <= d_dreg;
    case (dw.cls)
      CL_JMPF, CL_JMPFM: fk <= FK_JMP;
      CL_CALLF, CL_CALLFM: fk <= FK_CALL;
      CL_RETF: fk <= FK_RET;
      // IRET ends the NMI mask (PRM 9-3)
      CL_IRET: begin fk <= FK_IRET; nmi_mask <= 1'b0; end
      default: fk <= FK_NONE;
    endcase
    if (dw.tbs != TBS_KEEP) tb <= d_tb;
    case (dw.tcs)
      TCS_IMM:  tc <= head[48:33];
      TCS_DISP: tc <= h_disp;
      default: ;
    endcase
    if (dw.fm) eseg <= head[51] ? head[50:49] : DS;
    case (dw.eas)
      EAS_IMM:  ea <= head[48:33];
      EAS_PORT: ea <= op[3] ? R[2] : {8'd0, head[40:33]};
      EAS_XLAT: ea <= R[3] + {8'd0, R[0][7:0]};
      default: ;
    endcase
    // invalid forms (spec/exceptions.md)
    uv = 8'd6;
    case (dw.ud)
      UD_ALL:  ud = 1'b1;
      UD_REG:  ud = !mem;
      UD_WAIT: begin ud = MSW[1] && MSW[3]; uv = 8'd7; end
      UD_ESC:  begin ud = MSW[2] || MSW[3]; uv = 8'd7; end
      UD_AAM:  begin ud = head[40:33] == 8'd0; uv = 8'd0; end
      UD_RM:   ud = !pe;
      default: ud = 1'b0;
    endcase
    ar = u_r;
    // the exception sequences run unlocked
    // an instruction past the CS limit (protected mode, PRM 7.4.2) or past
    // offset FFFFh
    cslf = head[87] || (pe && head[86:71] - 16'd1 > (SHARE ? cs_l : L[CS]));
    if (cslf || ud || iof) I_lock <= 1'b0;
    // protected mode, CPL > IOPL: CLI, STI, IN, OUT, INS, OUTS and LOCK are
    // #GP(0) (PRM 10.1, LOCK); CPL > 0: HLT, LGDT, LIDT, LMSW, CLTS
    iof = pe && ((cpl > F[13:12] && (head[52] || (!h_0f && (op == 8'hFA || op == 8'hFB ||
          (op[7:4] == 4'hE && op[2]) || op[7:2] == 6'b011011)))) ||
          (cpl != 2'd0 && (h_0f ? (op == 8'h06 || op == 8'h05 || (op == 8'h01 && (rg == 3'd2 || rg == 3'd3 || rg == 3'd6)))
                                : op == 8'hF4)));
    if (cslf) exc(8'd13, head[70:55], XR_HEAD, 7'd4);
    else if (ud && dw.ud == UD_AAM) begin
      // AAM 0: the divider leaves the flags of AL shifted right by one
      logic [7:0] hv;
      hv = {1'b0, R[0][7:1]};
      F <= fix({F[15:12], 1'b0, F[10:8], 1'b0, hv == 8'd0, F[5], 1'b0, F[3], parity8(hv), F[1], 1'b0});
      exc(8'd0, head[70:55], XR_HEAD, 7'd16);
    end
    // MOV to CS or to no segment register: a based and indexed displacement
    // form faults a clock earlier
    else if (ud || iof) exc(ud ? uv : 8'd13, head[70:55], XR_HEAD, (op == 8'h8E && !h_0f && (h_mrm[7:6] == 2'b01 || h_mrm[7:6] == 2'b10) && !h_mrm[2]) ? 7'd3 : 7'd4);
    else case (dw.fop)
      FOP_RMNOW, FOP_ALU: if (!mem || dw.fop == FOP_ALU) begin
        if (d_aop != A_CMP && d_aop != A_TEST) wr_reg(d_w, d_dreg, ar[15:0], 1'b0, WV_X);
        if (d_aop != A_PASS) F <= fix(ar[31:16]);
      end
      FOP_ADJ: begin
        ar = adjust({op[4], op[3]}, R[0], F);
        wport(3'd0, ar[15:0], 2'b11, 1'b0, WV_X); F <= fix(ar[31:16]);
      end
      FOP_XCHGR: if (!mem) begin
        s_cls <= CL_NONE;
        wr_reg(ww, rg, SHARE ? ar[15:0] : ww ? R[rm] : {8'h00, r8(rm)}, 1'b0, WV_X);
        wr_reg(ww, rm, ww ? R[rg] : {8'h00, r8(rg)}, 1'b1, SHARE ? WV_XT : WV_X);
      end
      FOP_MOVRM: if (!mem) wr_reg(d_w, d_dreg, d_tb, 1'b0, SHARE ? WV_XT : WV_X);
      FOP_MOVI: wr_reg(d_w, d_dreg, d_tb, 1'b0, SHARE ? WV_XT : WV_X);
      FOP_LEA: wport(d_dreg, h_ea, 2'b11, 1'b0, SHARE ? WV_XEA : WV_X);
      FOP_MOVSEG: begin
        if (rg[1:0] == SS) inh <= 1'b1;
        if (!mem && pe) dl_go(R[rm], QS_RM, DM_SEG, rg[1:0], 2'd0, 16'd0, QP_ZERO);
        else if (!mem) rseg(rg[1:0], R[rm], SV_RM);
      end
      FOP_PUSHRM: if (!mem) s_cls <= CL_PUSH;
      FOP_XCHGAX: if (SHARE) begin wport(op[2:0], R[0], 2'b11, 1'b0, WV_X); wport(3'd0, 16'd0, 2'b11, 1'b1, WV_XT); end
      else begin wport(3'd0, R[op[2:0]], 2'b11, 1'b0, WV_X); wport(op[2:0], R[0], 2'b11, 1'b1, WV_X); end
      FOP_CBW: wport(3'd0, {{8{R[0][7]}}, 8'h00}, 2'b10, 1'b0, WV_X);
      FOP_CWD: wport(3'd2, {16{R[0][15]}}, 2'b11, 1'b0, WV_X);
      FOP_SAHF: F <= fix({F[15:8], R[0][15:8]});
      FOP_LAHF: wport(3'd0, {F[7:0], 8'h00}, 2'b10, 1'b0, WV_X);
      FOP_STR: begin
        if (head[54] && R[1] == 16'd0) begin s_cls <= CL_NONE; u_x = U_NONE; if (!SHARE) kend <= (op[7:1] == 7'b1010110 || op[7:1] == 7'b1010011 || op[7:1] == 7'b1010111) ? 7'd5 : (op[7:1] == 7'b1010101 ? 7'd6 : 7'd7); end   // CX = 0: STOS one clock more, MOVS, INS, OUTS two
        else begin
          if (head[54] && (u_x == U_MOVS || u_x == U_INS)) u_x = u_x + 6'd1;   // MOVS_REP, INS_REP
          if (SHARE) kend <= 7'd99;
        end
        rpw <= !head[54] ? 3'd0 : ((op[7:1] == 7'b1010110 || op[7:1] == 7'b1010011 || op[7:1] == 7'b1010111) ? 3'd3 : 3'd4);   // LODS, CMPS, SCAS 3
      end
      FOP_JCC: begin
        if (cond(op[3:0], F)) jump_near(head[86:71] + head[48:33], 7'd2);
        else if (!SHARE) kend <= 7'd3;
      end
      FOP_JMPN: jump_near(head[86:71] + head[48:33], 7'd2);
      FOP_LOOP: begin
        if (SHARE) wport(3'd1, cx_n, 2'b11, 1'b0, WV_CX); else R[1] <= R[1] - 16'd1;
        if ((R[1] != 16'd1) && (op[1] || (F[FZ] == op[0]))) jump_near(head[86:71] + head[48:33], 7'd3);
        else if (!SHARE) kend <= 7'd4;
      end
      FOP_JCXZ: begin
        if (R[1] == 16'd0) jump_near(head[86:71] + head[48:33], 7'd4);
        else if (!SHARE) kend <= 7'd4;
      end
      FOP_SHF: begin
        logic [4:0] n;
        n = op[4] ? (op[1] ? R[1][4:0] : 5'd1) : head[37:33];
        te <= {14'd0, n == 5'd0, 1'b0}; cnt <= {1'b0, n};   // te[1]: count 0, no write
        if (!(op[4] && !op[1])) kend <= d_kend + {2'b0, n} - {5'd0, mem && n == 5'd0, 1'b0};   // no write: two clocks less
      end
      FOP_ENTER: begin te <= 16'd0; cnt <= {1'b0, h_disp[4:0]}; td <= R[5]; end
      FOP_LEAVE: begin wport(3'd4, R[5], 2'b11, 1'b0, SHARE ? WV_XTD : WV_X); if (SHARE) td <= R[5]; end
      FOP_INT3: int_start(8'd3, head[86:71], 7'd2);
      FOP_INTN: int_start(head[40:33], head[86:71], 7'd1);
      FOP_INTO: begin
        if (F[FO]) int_start(8'd4, head[86:71], 7'd2);
        else I_stop <= 1'b0;
      end
      FOP_AAD: begin
        logic [7:0] al;
        al = R[0][7:0] + R[0][15:8] * head[40:33];
        wport(3'd0, {8'h00, al}, 2'b11, 1'b0, WV_X);
        F <= fix({F[15:8], al[7], al == 8'd0, F[5], F[4], F[3], parity8(al), F[1], F[0]});
      end
      FOP_SALC: begin wport(3'd0, {8'h00, {8{F[FC]}}}, 2'b01, 1'b0, WV_X); kend <= SHARE ? {4'd0, !F[FC], {2{F[FC]}}} : F[FC] ? 7'd3 : 7'd4; end
      FOP_CMC: F[FC] <= ~F[FC];
      FOP_CLCSTC: F[FC] <= op[0];
      FOP_CLI: F[FI] <= 1'b0;
      FOP_STI: begin F[FI] <= 1'b1; inh <= 1'b1; end
      FOP_CLDSTD: F[FD] <= op[0];
      FOP_LMSW: if (!mem) begin
        MSW <= {MSW[15:4], R[rm][3:1], MSW[0] | R[rm][0]};
        d_reg <= 1'b0;
      end
      FOP_CLTS: MSW[3] <= 1'b0;
      FOP_LSYS: if (!mem) dl_go(R[rm], QS_RM, sysm(op, rg), 2'd0, 2'd0, 16'd0, QP_ZERO);
      FOP_FAR: if (pe) far_go(h_disp, QS_DISP, head[48:33], DM_FAR, 16'd0, QP_ZERO);
      // LOADALL: the image at physical 000800h; the clocks after the reads
      FOP_LDALL: begin td <= 16'h0800; cnt <= 6'd0; te <= 16'd0; xpad <= LA_PAD; end
      FOP_CNT0: cnt <= 6'd0;
      default: ;
    endcase
    // COMPACT: the relative jump taken in this clock, to the end of the
    // instruction plus its displacement
    if (COMPACT && jn) begin
      s_cls <= CL_JMP; u_x = U_JMP; tb <= head[86:71] + head[48:33]; te <= {9'd0, jn_k}; kend <= 7'd99;
    end
    // IRET with NT = 1: a task switch to the task of the back link
    if (!cslf && !ud && !iof && dw.cls == CL_IRET && pe && F[14]) begin
      s_cls <= CL_PTSK; u_x = U_PTSK; k_x = 7'd24; kend <= 7'd99; dl_m <= DM_TSP; td <= 16'd0;
    end
  endtask

  // a segment register load in real mode: base = selector * 16; the cache
  // gets limit FFFFh and a writable data segment (LOADALL memo p.3)
  task automatic rseg(input logic [1:0] sg, input logic [15:0] v, input logic [2:0] vs);
    if (COMPACT) sgw(sg, SK_REAL, vs);
    else begin
    S[sg] <= v; B[sg] <= {4'd0, v, 4'd0}; L[sg] <= 16'hFFFF; A[sg] <= 8'h93;
    end
  endtask

  // COMPACT: a segment register write is recorded, and takes effect
  task automatic sgw(input logic [1:0] sg, input logic [1:0] kd, input logic [2:0] vs);
    sgq = 1'b1; sgq_sg = {1'b0, sg}; sgq_k = kd; sgq_vs = vs;
  endtask

  // the same for the selector of LDTR or TR (SHARE); a null LDT selector
  // also clears the limit
  task automatic sysw(input logic [2:0] e, input logic [1:0] kd, input logic [2:0] vs);
    if (SHARE) begin sgq = 1'b1; sgq_sg = e; sgq_k = kd; sgq_vs = vs; end
  endtask

  task automatic sg_apply();
    logic [15:0] v;
    case (sgq_vs)
      SV_DV0:  v = dval(3'd0);
      SV_DV1:  v = dval(3'd1);
      SV_RM:   v = R[h_mrm[2:0]];
      SV_RD:   v = rd_data;
      default: v = dl_sel;
    endcase
    sg_v = (SHARE && sgq_vs == SV_JSEL) ? a_jsel : v;
    if (!sgq_sg[2] && sgq_vs != SV_JSEL) begin
      S[sgq_sg[1:0]] <= v;
      if (sgq_k == SK_REAL) begin B[sgq_sg[1:0]] <= {4'd0, v, 4'd0}; L[sgq_sg[1:0]] <= 16'hFFFF; A[sgq_sg[1:0]] <= 8'h93; end
      if (sgq_k == SK_NULL) A[sgq_sg[1:0]] <= 8'h00;
    end
  endtask

  // A register file write. p and vs are used by COMPACT only: the port (the
  // second write of a clock that has two is on port 1) and the source of the
  // value (WV_X: the value v itself).
  task automatic wport(input logic [2:0] i, input logic [15:0] v, input logic [1:0] m,
                       input logic p, input logic [4:0] vs);
    if (COMPACT) wq(i, v, m, p, vs, 1'b0);
    else if (!wp0_en) begin wp0_en = 1'b1; wp0_i = i; wp0_v = v; wp0_m = m; end
    else begin wp1_en = 1'b1; wp1_i = i; wp1_v = v; wp1_m = m; end
  endtask

  task automatic wr_reg(input logic ww, input logic [2:0] i, input logic [15:0] v,
                        input logic p, input logic [4:0] vs);
    if (COMPACT) begin
      if (ww) wq(i, v, 2'b11, p, vs, 1'b0);
      else if (i[2]) wq({1'b0, i[1:0]}, v, 2'b10, p, vs, 1'b1);
      else wq({1'b0, i[1:0]}, v, 2'b01, p, vs, 1'b0);
    end
    else if (ww) wport(i, v, 2'b11, p, vs);
    else if (i[2]) wport({1'b0, i[1:0]}, {v[7:0], 8'h00}, 2'b10, p, vs);
    else wport({1'b0, i[1:0]}, {8'h00, v[7:0]}, 2'b01, p, vs);
  endtask

  // SHARE: the sources of the second register write
  function automatic logic wv_late(input logic [4:0] vs);
    case (vs)
      WV_TBP2, WV_TBP16, WV_TBM16, WV_SPM2, WV_SPP2, WV_SPPI, WV_SPMI, WV_SI, WV_DI, WV_MH, WV_DR, WV_XT, WV_XEA, WV_XTD: return 1'b1;
      default: return 1'b0;
    endcase
  endfunction

  // COMPACT: the write on its port; hb: the low byte of the value goes to
  // the high byte of the register
  task automatic wq(input logic [2:0] i, input logic [15:0] v, input logic [1:0] m,
                    input logic p, input logic [4:0] vs, input logic hb);
    if (SHARE ? !wv_late(vs) : !p) begin
      wp0_en = 1'b1; wp0_i = i; wp0_m = m; w0_s = vs; w0_h = hb;
      if (vs == WV_X) wp0_v = v;
    end else begin
      wp1_en = 1'b1; wp1_i = i; wp1_m = m; w1_s = vs; w1_h = hb;
      if (vs == WV_X && !SHARE) wp1_v = v;
    end
  endtask

  task automatic jump_near(input logic [15:0] t, input logic [6:0] kj);
    if (COMPACT) begin jn = 1'b1; jn_k = kj; end
    else begin s_cls <= CL_JMP; u_x = U_JMP; tb <= t; te <= {9'd0, kj}; kend <= 7'd99; end
  endtask

  // software interrupt: pre is the number of extra clocks before the pushes.
  // INT n, INT 3 and INTO clear TF: no single step trap follows them (PRM
  // 9-14; B-2 stepping on, C-2 information p.4)
  task automatic int_start(input logic [7:0] v, input logic [15:0] rip, input logic [6:0] pre);
    if (COMPACT) begin iq = 1'b1; iq_v = v; iq_pre = pre; end
    else int_start_do(v, rip, pre);
  endtask

  task automatic int_start_do(input logic [7:0] v, input logic [15:0] rip, input logic [6:0] pre);
    x_err <= 1'b0; x_sw <= 1'b1; x_exc <= 1'b0; x_df <= 1'b0; x_shut <= 1'b0; g_done <= 1'b0; fk <= FK_INT;
    s_cls <= CL_INT; u_x = pe ? U_PINT : U_INT; vec <= v; ret_ip <= rip; kend <= 7'd99;
    k_x = 7'd19 - pre; trap <= 1'b0;
  endtask

  // exception: restart address rip; kpush is the clock of the first push
  task automatic exc(input logic [7:0] v, input logic [15:0] rip, input logic [1:0] rs,
                     input logic [6:0] dly);
    if (COMPACT) begin
      xq = 1'b1; xq_v = v; xq_rs = rs; xq_dly = SHARE ? 7'd20 - dly : dly; xq_ec = 16'd0; xq_sh = 1'b0;
    end else begin
    busy_i <= 1'b1; s_cls <= CL_INT; u_x = pe ? U_PINT : U_INT; vec <= v; ret_ip <= rip; kend <= 7'd99;
    I_stop <= 1'b1; rsp <= 3'd0;
    if (v != 8'd5) I_lock <= 1'b0;   // the sequence runs unlocked, but for BOUND
    // protected mode: #8 and #10-#13 push an error code (PRM 9.2), 0 unless set
    x_err <= pe && (v == 8'd8 || (v >= 8'd10 && v <= 8'd13)); errc <= 16'd0;
    x_sw <= 1'b0; x_exc <= 1'b1; x_shut <= 1'b0; g_done <= 1'b0; fk <= FK_INT; ts_new <= 1'b0;
    xpad <= 8'd0;
    x_df <= v == 8'd0 || v == 8'd8 || (v >= 8'd10 && v <= 8'd13);
    if (dly > 7'd16) begin k_x = 7'd4; xdly <= dly[4:0] - 5'd16; end
    else k_x = 7'd20 - dly;
    end
  endtask

  // COMPACT: the recorded exception takes effect
  task automatic exc_apply();
    busy_i <= 1'b1; s_cls <= CL_INT; u_x = pe ? U_PINT : U_INT; vec <= xq_v; kend <= 7'd99;
    case (xq_rs)
      XR_HEAD: ret_ip <= head[70:55];
      XR_IP:   ret_ip <= IP;
      XR_RET:  ;
      default: ret_ip <= I_ip0;
    endcase
    I_stop <= 1'b1; rsp <= 3'd0;
    if (xq_v != 8'd5) I_lock <= 1'b0;
    x_err <= pe && (xq_v == 8'd8 || (xq_v >= 8'd10 && xq_v <= 8'd13)); errc <= xq_ec;
    x_sw <= 1'b0; x_exc <= 1'b1; x_shut <= xq_sh; g_done <= 1'b0; fk <= FK_INT; ts_new <= 1'b0;
    xpad <= 8'd0;
    x_df <= xq_v == 8'd0 || xq_v == 8'd8 || (xq_v >= 8'd10 && xq_v <= 8'd13);
    // SHARE: longer delays start before clock 0
    if (SHARE) k_x = xq_dly;
    else if (xq_dly > 7'd16) begin k_x = 7'd4; xdly <= xq_dly[4:0] - 5'd16; end
    else k_x = 7'd20 - xq_dly;
  endtask

  // ------------------------------------------------------------ protected mode
  // a selector index past its table, or in an LDT that is not loaded
  function automatic logic sel_bad(input logic [15:0] sel);
    if (SHARE) return (sel[2] && qx.s[15:2] == 14'd0) || {sel[15:3], 3'b111} > qx.l;
    return sel[2] ? (ldt_sel[15:2] == 14'd0 || {sel[15:3], 3'b111} > ldt_lim)
                  : {sel[15:3], 3'b111} > gdt_lim;
  endfunction

  // the descriptor read of 0F 00 /2-/5, 0F 02, 0F 03
  function automatic logic [3:0] sysm(input logic [7:0] op, input logic [2:0] rg);
    return (op != 8'h00 || rg[2]) ? DM_VER : (rg[0] ? DM_TR : DM_LDT);
  endfunction

  // EXT bit of an error code: the event is an external interrupt
  function automatic logic x_ext();
    return !x_sw && !x_exc;
  endfunction

  // a descriptor read: the selector is checked in clock 2, the descriptor
  // read in clocks 3-9 (script DLD) and checked in clock 9
  task automatic dl_go(input logic [15:0] sel, input logic [3:0] ss, input logic [3:0] m,
                       input logic [1:0] sg, input logic [1:0] post, input logic [15:0] pv,
                       input logic [1:0] ps);
    if (COMPACT) begin
      dq = 1'b1; dq_ss = ss; dq_m = m; dq_sg = sg; dq_post = post; dq_ps = ps; xf = 1'b1;
    end else begin
    dl_m <= m; dl_sg <= sg; dl_post <= post; dl_sel <= sel; td <= {sel[15:3], 3'b000}; te <= pv;
    // the clocks of PRM Appendix B for the loads that end here (busy_i: a
    // memory operand, the request is from a later clock)
    case (m)
      DM_SEG: xpad <= (post == 2'd1) ? 8'd5 : (post == 2'd2 || busy_i) ? 8'd4 : 8'd6;
      DM_LDT: xpad <= busy_i ? 8'd5 : 8'd7;
      DM_TR:  xpad <= busy_i ? 8'd4 : 8'd6;
      DM_VER: xpad <= busy_i ? 8'd2 : 8'd4;
      default: ;
    endcase
    s_cls <= CL_DLD; u_x = U_DLD; k_x = 7'd2; kend <= 7'd99; rsp <= 3'd0; xf = 1'b1;
    end
  endtask

  // COMPACT: the recorded descriptor read takes effect
  task automatic dl_apply();
    logic [15:0] sel;
    case (dq_ss)
      QS_DV0:  sel = dval(3'd0);
      QS_DV1:  sel = dval(3'd1);
      QS_DV2:  sel = dval(3'd2);
      QS_DIN1: sel = din[1];
      QS_RD:   sel = rd_data;
      QS_VEC:  sel = {5'd0, vec, 3'b000};
      QS_RM:   sel = R[h_mrm[2:0]];
      QS_DISP: sel = h_disp;
      QS_ES:   sel = SHARE ? qx.s : S[ES];
      QS_CS:   sel = SHARE ? qx.s : S[CS];
      QS_SS:   sel = SHARE ? qx.s : S[SS];
      default: sel = SHARE ? qx.s : S[DS];
    endcase
    dl_m <= dq_m; dl_sg <= dq_sg; dl_post <= dq_post; dl_sel <= sel; td <= {sel[15:3], 3'b000};
    case (dq_ps)
      QP_DIN0: te <= din[0];
      QP_TE:   ;
      default: te <= 16'd0;
    endcase
    case (dq_m)
      DM_SEG: xpad <= (dq_post == 2'd1) ? 8'd5 : (dq_post == 2'd2 || busy_i) ? 8'd4 : 8'd6;
      DM_LDT: xpad <= busy_i ? 8'd5 : 8'd7;
      DM_TR:  xpad <= busy_i ? 8'd4 : 8'd6;
      DM_VER: xpad <= busy_i ? 8'd2 : 8'd4;
      default: ;
    endcase
    s_cls <= CL_DLD; u_x = U_DLD; k_x = 7'd2; kend <= 7'd99; rsp <= 3'd0;
  endtask

  // the selector checks (clock 2), the descriptor checks and loads (clock 9)
  // and the end of the write of the access byte (clock 10). One fault exit:
  // a segment register load restarts its instruction, with SP as before for
  // POP; during an interrupt the fault takes the interrupted CS:IP (the
  // instruction for INT n), during an exception it is #8, during #8 shutdown.
  task automatic dld_step();
    logic [15:0] d2, sel, selc, fc;
    logic [7:0] ar, fv;
    logic [1:0] dpl, rpl;
    logic f, ext, dlv, nul, vis, ok, code, conf, inw, tsv;
    d2 = dval(3'd2); ar = d2[15:8]; dpl = ar[6:5];
    sel = dl_sel; rpl = sel[1:0]; ext = x_ext(); nul = sel[15:2] == 14'd0;
    code = ar[4] && ar[3]; conf = code && ar[2];
    dlv = fk == FK_INT;
    // the new stack of an inward change: its faults are #TS
    tsv = dl_m == DM_SS && (fk == FK_CALL || fk == FK_INT);
    // the error code of a gate: the vector, which its selector holds, with
    // bit 1 set
    selc = {sel[15:2], SHARE && dl_m == DM_GATE, dlv & ext};
    f = 1'b0; fv = 8'd13; fc = selc;
    if (k == 7'd2) begin
      case (dl_m)
        DM_GATE: if ({5'd0, vec, 3'b111} > (SHARE ? qx.l : idt_lim)) begin f = 1'b1; if (!SHARE) fc = {5'd0, vec, 3'b010} | {15'd0, ext}; end
        DM_SEG: if (nul) begin
          if (dl_sg == SS) begin f = 1'b1; fc = 16'd0; end
          else begin
            // a null selector in DS or ES: the descriptor is marked invalid
            if (COMPACT) sgw(dl_sg, SK_NULL, SV_DLSEL);
            else begin S[dl_sg] <= sel; A[dl_sg] <= 8'h00; end
            if (dl_post == 2'd2) wport(dreg, te, 2'b11, 1'b0, WV_TE);
            fin_now();
          end
        end else f = sel_bad(sel);
        DM_CODE, DM_FAR, DM_SS: begin
          f = nul || sel_bad(sel);
          if (nul) fc = {15'd0, dlv & ext};
          if (tsv) fv = 8'd10;
        end
        // the return CS: RPL >= CPL first, then the selector
        DM_RET: begin f = rpl < cpl || nul || sel_bad(sel); if (rpl >= cpl && nul) fc = 16'd0; end
        // LAR, LSL, VERR, VERW: a selector that names no descriptor clears ZF
        DM_VER: if (nul || sel_bad(sel)) begin F[FZ] <= 1'b0; fin_now(); end
        // a TSS is in the GDT, within its limit (the back link of IRET: #TS)
        DM_TSS: begin f = sel[2] || {sel[15:3], 3'b111} > (SHARE ? qx.l : gdt_lim); if (fk == FK_IRET) fv = 8'd10; end
        // the LDT of the new task: in the GDT; null leaves the LDT invalid
        DM_TLDT: begin
          fv = 8'd10;
          if (nul) begin ldt_sel <= sel; ldt_lim <= 16'd0; sysw(E_LDT, SK_NULL, SV_DLSEL); ts_next(); end
          else f = sel[2] || {sel[15:3], 3'b111} > (SHARE ? qx.l : gdt_lim);
        end
        // SS, CS, DS, ES of the new task: a null DS or ES stays invalid
        DM_TSEG: begin
          fv = 8'd10;
          if (nul && (dl_sg == DS || dl_sg == ES)) ts_next();
          else f = nul || sel_bad(sel);
        end
        default: begin   // LLDT, LTR
          if (cpl != 2'd0) begin f = 1'b1; fc = 16'd0; end
          else if (nul && dl_m == DM_LDT) begin ldt_sel <= sel; ldt_lim <= 16'd0; sysw(E_LDT, SK_NULL, SV_DLSEL); fin_now(); end
          else f = sel[2] || {sel[15:3], 3'b111} > (SHARE ? qx.l : gdt_lim);
        end
      endcase
    end else if (k == 7'd9 && rdy(3'd2)) begin
      case (dl_m)
        DM_SEG: begin
          if (dl_sg == SS) f = dl_sel[1:0] != cpl || !(ar[4] && !ar[3] && ar[1]) || dpl != cpl;
          else f = !(ar[4] && (!ar[3] || ar[1])) || (!(ar[3] && ar[2]) && (dl_sel[1:0] > dpl || cpl > dpl));
          if (!f && !ar[7]) begin f = 1'b1; fv = (dl_sg == SS) ? 8'd12 : 8'd11; end
          if (!f) begin
            ld_c = 1'b1; ld_sg = dl_sg;
            if (dl_post == 2'd2) wport(dreg, te, 2'b11, 1'b0, WV_TE);
            if (dl_sg == SS) inh <= 1'b1;
            if (!ar[0]) begin k_x = 7'd10; xf = 1'b1; end else fin_now();
          end
        end
        // an interrupt, trap or task gate
        DM_GATE: begin
          if (!SHARE) fc = {5'd0, vec, 3'b010} | {15'd0, ext};
          f = ar[4] || !(ar[3:1] == 3'b011 || ar[3:0] == 4'd5) || (x_sw && dpl < cpl);
          if (!f && !ar[7]) begin f = 1'b1; fv = 8'd11; end
          if (!f && ar[2:0] == 3'd5) dl_go(din[1], QS_DIN1, DM_TSS, 2'd0, 2'd0, 16'd0, QP_ZERO);
          else if (!f) begin
            xpad <= x_sw ? 8'd4 : 8'd0;     // INT n, same level
            f_ip <= din[0]; g_trap <= ar[0];
            dl_go(din[1], QS_DIN1, DM_CODE, 2'd0, 2'd0, 16'd0, QP_ZERO);
          end
        end
        DM_LDT: begin
          f = ar[4] || ar[3:0] != 4'd2;
          if (!f && !ar[7]) begin f = 1'b1; fv = 8'd11; end
          if (!f) begin dw_q = 1'b1; dw_e = E_LDT; ldt_sel <= dl_sel; ldt_base <= {d2[7:0], din[1]}; ldt_lim <= din[0]; fin_now(); end
        end
        DM_VER: begin
          // visible: DPL >= CPL and DPL >= RPL, any level for conforming code;
          // LAR also takes the TSS, LDT and gate types, LSL the TSS and LDT
          // types; VERR a readable segment, VERW a writable data segment
          vis = conf || (dpl >= cpl && dpl >= rpl);
          if (I_op == 8'h02) ok = vis && (ar[4] || (!ar[3] && ar[2:0] != 3'd0));
          else if (I_op == 8'h03) ok = vis && (ar[4] || (ar[3:2] == 2'b00 && ar[1:0] != 2'd0));
          else if (!I_mrm[3]) ok = vis && ar[4] && (!ar[3] || ar[1]);
          else ok = vis && ar[4] && !ar[3] && ar[1];
          F[FZ] <= ok;
          if (ok && I_op == 8'h02) wport(dreg, {ar, 8'h00}, 2'b11, 1'b0, WV_X);
          if (ok && I_op == 8'h03) wport(dreg, din[0], 2'b11, 1'b0, WV_DIN0);
          fin_now();
        end
        DM_TR: begin
          // an available TSS, marked busy (type 3) in its descriptor
          f = ar[4] || ar[3:0] != 4'd1;
          if (!f && !ar[7]) begin f = 1'b1; fv = 8'd11; end
          if (!f) begin
            dw_q = 1'b1; dw_e = E_TR; tr_sel <= dl_sel; tr_base <= {d2[7:0], din[1]}; tr_lim <= din[0];
            k_x = 7'd10; xf = 1'b1;
          end
        end
        // the target of a far JMP or CALL: a code segment or a call gate
        DM_FAR: begin
          if (code) begin
            f = conf ? dpl > cpl : (rpl > cpl || dpl != cpl);
            if (!f && !ar[7]) begin f = 1'b1; fv = 8'd11; end
            if (!f) c_load(d2, 1'b0, cpl);
          end else if (ar[4:0] == 5'h04) begin
            f = dpl < cpl || dpl < rpl;
            if (!f && !ar[7]) begin f = 1'b1; fv = 8'd11; end
            // the gate gives the offset, the code selector and the word count
            if (!f) begin
              f_ip <= din[0]; cnt <= {1'b0, d2[4:0]}; dl_go(din[1], QS_DIN1, DM_CODE, 2'd0, 2'd0, 16'd0, QP_ZERO);
              xpad <= (fk == FK_JMP) ? ((I_op == 8'hFF) ? 8'd10 : 8'd13) : ((I_op == 8'hFF) ? 8'd11 : 8'd14);
            end
          // a TSS or a task gate: DPL >= CPL and DPL >= RPL; the gate gives
          // the TSS selector (its RPL is ignored), a TSS is in the GDT
          end else if (ar[4:0] == 5'h01 || ar[4:0] == 5'h03 || ar[4:0] == 5'h05) begin
            f = dpl < cpl || dpl < rpl;
            if (!f && ar[2]) begin
              if (!ar[7]) begin f = 1'b1; fv = 8'd11; end
              else dl_go(din[1], QS_DIN1, DM_TSS, 2'd0, 2'd0, 16'd0, QP_ZERO);
            end else if (!f) begin
              f = sel[2];
              if (!f) ts_desc(f, fv);
            end
          end else f = 1'b1;
        end
        DM_TSS: ts_desc(f, fv);
        // the LDT of the new task: an LDT descriptor, present, else #TS(LDT)
        DM_TLDT: begin
          fv = 8'd10;
          f = ar[4] || ar[3:0] != 4'd2 || !ar[7];
          if (!f) begin dw_q = 1'b1; dw_e = E_LDT; ldt_sel <= dl_sel; ldt_base <= {d2[7:0], din[1]}; ldt_lim <= din[0]; ts_next(); end
        end
        // SS, CS, DS, ES of the new task (SWITCH_TASKS, B-12, B-13): #TS, but
        // not present #SS (SS) or #NP; CS goes to the CS temporaries
        DM_TSEG: begin
          fv = 8'd10;
          if (dl_sg == SS) f = rpl != cpl || dpl != cpl || !(ar[4] && !ar[3] && ar[1]);
          else if (dl_sg == CS) f = !code || (conf ? dpl > cpl : dpl != cpl);
          else f = !(ar[4] && (!ar[3] || ar[1])) || (!conf && (dpl < cpl || dpl < rpl));
          if (!f && !ar[7]) begin f = 1'b1; fv = (dl_sg == SS) ? 8'd12 : 8'd11; end
          if (!f) begin
            if (dl_sg == CS) begin
              c_base <= {d2[7:0], din[1]}; c_lim <= din[0]; c_ar <= ar | 8'h01; f_cs <= dl_sel; f_cpl <= cpl;
            end else begin ld_c = 1'b1; ld_sg = dl_sg; end
            if (!ar[0]) begin k_x = 7'd10; xf = 1'b1; end else ts_next();
          end
        end
        // the code segment of an interrupt, trap or call gate: CALL and
        // interrupts go inward to non-conforming code of a lower DPL; JMP
        // stays at CPL
        DM_CODE: begin
          if (fk == FK_JMP) f = !code || (conf ? dpl > cpl : dpl != cpl);
          else f = !code || dpl > cpl;
          if (!f && !ar[7]) begin f = 1'b1; fv = 8'd11; end
          inw = fk != FK_JMP && !conf && dpl < cpl;
          if (!f) c_load(d2, inw, inw ? dpl : cpl);
        end
        // the return CS of RET or IRET: RPL above CPL returns outward
        DM_RET: begin
          f = !code || (conf ? dpl > rpl : dpl != rpl);
          if (!f && !ar[7]) begin f = 1'b1; fv = 8'd11; end
          if (!f) c_load(d2, rpl != cpl, rpl);
        end
        // the stack pointer of the new level in the TSS: SP, then SS
        DM_TSP: begin tc <= din[0] - 16'd2; dl_go(din[1], QS_DIN1, DM_SS, SS, 2'd0, te, QP_TE); end
        // the new stack: RPL and DPL at the new CPL, writable data, present;
        // inward, room for the whole frame; then the target offset. The old
        // SS, SP and stack base are kept for the pushes and the parameters.
        DM_SS: begin
          f = rpl != f_cpl || !(ar[4] && !ar[3] && ar[1]) || dpl != f_cpl;
          if (tsv) fv = 8'd10;
          if (!f && !ar[7]) begin f = 1'b1; fv = 8'd12; end
          if (!f && room_bad) begin f = 1'b1; fv = 8'd12; fc = 16'd0; end
          if (!f && f_ip > c_lim) begin f = 1'b1; fv = 8'd13; fc = 16'd0; end
          if (!f) begin
            if (tsv) begin
              tb <= SHARE ? qx.s : S[SS]; tc <= R[4]; n_base <= SHARE ? qx.b : B[SS];
              td <= R[4] + {10'd0, cnt[4:0], 1'b0} - 16'd2;
              wport(3'd4, tc + 16'd2, 2'b11, 1'b0, WV_X);
            end else wport(3'd4, tc, 2'b11, 1'b0, WV_X);
            ld_c = 1'b1; ld_sg = dl_sg;
            if (!ar[0]) begin k_x = 7'd10; xf = 1'b1; end else far_cont(f_in, f_cpl);
          end
        end
        default: ;
      endcase
    end else if (k == 7'd10 && eu_ack) begin
      if (dl_m == DM_SEG || dl_m == DM_LDT || dl_m == DM_TR) fin_now();
      else if (dl_m == DM_TSS) ts_go();
      else if (dl_m == DM_TSEG) ts_next();
      else far_cont(f_in, f_cpl);
    end
    if (f) begin
      if (dl_m == DM_SEG && dl_post == 2'd1) wport(3'd4, R[4] - 16'd2, 2'b11, 1'b0, WV_SPM2);
      pm_fault(fv, fc);
    end
  endtask

  // the target code descriptor is loaded into the CS temporaries; the
  // accessed bit is written first when it was clear
  task automatic c_load(input logic [15:0] d2, input logic inw, input logic [1:0] lv);
    if (COMPACT) begin clq = 1'b1; clq_in = inw; clq_lv = lv; xf = 1'b1; end
    else c_load_do(d2, inw, lv);
  endtask

  task automatic c_load_do(input logic [15:0] d2, input logic inw, input logic [1:0] lv);
    c_base <= {d2[7:0], din[1]}; c_lim <= din[0]; c_ar <= d2[15:8] | 8'h01; f_cs <= dl_sel;
    f_in <= inw; f_cpl <= lv;
    if (!d2[8]) begin k_x = 7'd10; xf = 1'b1; end else far_cont(inw, lv);
  endtask

  // after the code descriptor: inward, the stack of the new level from the
  // TSS; outward, SS:SP from the stack; else the pushes or the jump. After
  // the new stack: the pushes of the inward change or the outward jump.
  task automatic far_cont(input logic inw, input logic [1:0] lv);
    if (COMPACT) begin fq = 1'b1; fq_in = inw; fq_lv = lv; xf = 1'b1; end
    else far_cont_do(inw, lv);
  endtask

  task automatic far_cont_do(input logic inw, input logic [1:0] lv);
    if (dl_m == DM_SS) begin
      if (fk == FK_INT) int_resume(1'b1);
      else pfar(fk == FK_CALL ? 7'd10 : 7'd2);
    end else if (inw && (fk == FK_CALL || fk == FK_INT)) begin
      dl_m <= DM_TSP; td <= {12'd0, lv, 2'b10};
      if (fk == FK_INT) xpad <= x_sw ? 8'd19 : 8'd0;
      else xpad <= (I_op != 8'hFF) ? 8'd32 : (cnt[4:0] == 5'd0) ? 8'd27 : 8'd30;
      if (COMPACT) go(GQ_DLD, 7'd3);
      else begin s_cls <= CL_DLD; u_x = U_DLD; k_x = 7'd3; rsp <= 3'd0; kend <= 7'd99; end
      xf = 1'b1;
    end else if (inw) begin pfar(7'd20); xpad <= (fk == FK_IRET) ? 8'd15 : 8'd17; end
    else if (fk == FK_INT) int_resume(1'b0);
    else pfar(fk == FK_CALL ? 7'd4 : 7'd2);
  endtask

  task automatic pfar(input logic [6:0] kk);
    if (COMPACT) go(GQ_PFAR, kk);
    else begin s_cls <= CL_PFAR; u_x = U_PFAR; k_x = kk; rsp <= 3'd0; kend <= 7'd99; end
    xf = 1'b1;
  endtask

  // a far pointer: the offset is kept, the selector's descriptor is read
  task automatic far_go(input logic [15:0] sel, input logic [3:0] ss, input logic [15:0] off,
                        input logic [3:0] m, input logic [15:0] pv, input logic [1:0] ps);
    f_ip <= off; dl_go(sel, ss, m, 2'd0, 2'd0, pv, ps);
    // JMP, CALL immediate (from the first clock), through memory, RET, IRET
    if (!busy_i) xpad <= (h_op == 8'hEA) ? 8'd7 : 8'd8;
    else case (s_cls)
      CL_JMPFM: xpad <= 8'd4;
      CL_CALLFM: xpad <= 8'd5;
      CL_RETF: xpad <= 8'd3;
      default: xpad <= 8'd7;
    endcase
  endtask

  // a data segment register usable at level lv (PRM RET, IRET)
  function automatic logic dvalid(input logic [7:0] a, input logic [1:0] lv);
    return a[7] && a[4] && (!a[3] || a[1]) && ((a[3] && a[2]) || a[6:5] >= lv);
  endfunction

  // script PFAR: pushes move SP; the jump ends JMP, RET and IRET (IRET loads
  // FLAGS, an outward return nulls ES and DS when they are not usable at the
  // new level); CALL ends with its IP push; the parameter loop; SS:SP of an
  // outward return
  task automatic far_step(output logic fin, output logic jk, output logic [6:0] kj);
    fin = 1'b0; jk = 1'b0; kj = 7'd0;
    if (a_req && eu_ack && a_kind == K_MW) wport(3'd4, sp_m2, 2'b11, 1'b0, WV_SPM2);
    if (a_jmp) begin
      if (fk == FK_IRET) F <= pflags(te);
      if (f_in) begin
        if (!dvalid(SHARE ? es_a : A[ES], f_cpl)) begin nes_p <= SHARE; S[ES] <= 16'd0; A[ES] <= 8'h00; end
        if (!dvalid(SHARE ? ds_a : A[DS], f_cpl)) begin nds_p <= SHARE; S[DS] <= 16'd0; A[DS] <= 8'h00; end
      end
      if (fk != FK_CALL) fin = 1'b1;
    end
    if (k == 7'd8 && eu_ack) fin = 1'b1;
    if (k == 7'd12 && !hold) begin jk = 1'b1; kj = (cnt[4:0] == 5'd0) ? 7'd4 : 7'd14; end
    if (k == 7'd18 && !hold) begin
      td <= td - 16'd2; cnt <= cnt - 6'd1; rsp <= 3'd0;
      jk = 1'b1; kj = (cnt[4:0] == 5'd1) ? 7'd4 : 7'd14;
    end
    if (k == 7'd25 && rdy(3'd1)) begin tc <= din[0]; dl_go(dval(3'd1), QS_DV1, DM_SS, SS, 2'd0, te, QP_TE); end
  endtask

  // A protection fault. During the delivery of an interrupt it takes the
  // interrupted CS:IP (the instruction for INT n) and EXT; during #0, #8 or
  // #10-#13 it is the double fault (error code 0), during #8 shutdown. A
  // fault of RET or IRET leaves SP as before the instruction.
  task automatic pm_fault(input logic [7:0] fv, input logic [15:0] fc);
    if (COMPACT) begin pq = 1'b1; pq_v = fv; pq_c = fc; xf = 1'b1; end
    else pm_fault_do(fv, fc);
  endtask

  task automatic pm_fault_do(input logic [7:0] fv, input logic [15:0] fc);
    logic dlv;
    dlv = fk == FK_INT;
    // after TR is loaded by a task switch the fault is the new task's: its
    // CS:IP, never a double fault (PRM 9.6.4)
    if (ts_new) begin
      exc(fv, IP, XR_IP, 7'd4);
      if (COMPACT) xq_ec = {fc[15:1], fc[0] | (dlv && x_ext())};
      else errc <= {fc[15:1], fc[0] | (dlv && x_ext())};
    end else begin
    if (fk == FK_RET || fk == FK_IRET) wport(3'd4, tb, 2'b11, 1'b1, WV_TB);
    if (dlv && x_dr) begin
      exc(8'd8, ret_ip, XR_RET, 7'd4);
      if (COMPACT) xq_sh = vec == 8'd8; else x_shut <= vec == 8'd8;
    end else begin
      exc(fv, (dlv && !x_sw) ? ret_ip : I_ip0, (dlv && !x_sw) ? XR_RET : XR_I0, 7'd4);
      if (COMPACT) xq_ec = {fc[15:1], fc[0] | (dlv && x_ext())};
      else errc <= {fc[15:1], fc[0] | (dlv && x_ext())};
    end
    end
    xf = 1'b1;
  endtask

  // the end of a descriptor load; with clocks still to add, PTSK 29 waits
  task automatic fin_now();
    if (COMPACT) go(GQ_FIN, 7'd0);
    else if (xpad != 8'd0) begin s_cls <= CL_PTSK; u_x = U_PTSK; k_x = 7'd29; kend <= 7'd99; end
    else begin busy_i <= 1'b0; retired_o <= 1'b1; k_x = 7'd0; end
    xf = 1'b1;
  endtask

  // COMPACT: a sequencer move is recorded, and takes effect
  task automatic go(input logic [2:0] c, input logic [6:0] kk);
    gq = 1'b1; gq_c = c; gq_k = kk;
  endtask

  task automatic go_apply();
    case (gq_c)
      GQ_FIN: begin
        if (xpad != 8'd0) begin s_cls <= CL_PTSK; u_x = U_PTSK; k_x = 7'd29; kend <= 7'd99; end
        else begin busy_i <= 1'b0; retired_o <= 1'b1; k_x = 7'd0; end
      end
      GQ_INT: begin s_cls <= CL_INT; u_x = U_PINT; k_x = gq_k; g_done <= 1'b1; end
      default: begin
        k_x = gq_k; rsp <= 3'd0; kend <= 7'd99;
        case (gq_c)
          GQ_PFAR: begin s_cls <= CL_PFAR; u_x = U_PFAR; end
          GQ_DLD:  begin s_cls <= CL_DLD; u_x = U_DLD; end
          default: begin s_cls <= CL_PTSK; u_x = U_PTSK; end
        endcase
      end
    endcase
  endtask

  // the pushes of the interrupt sequence follow the gate (and the new stack
  // of an inward change, whose SS and SP pushes are clocks 32 and 34)
  task automatic int_resume(input logic inw);
    if (COMPACT) go(GQ_INT, inw ? 7'd32 : 7'd21);
    else begin s_cls <= CL_INT; u_x = U_PINT; k_x = inw ? 7'd32 : 7'd21; g_done <= 1'b1; end
    xf = 1'b1;
  endtask

  // ------------------------------------------------------------ task switch
  // (PRM 8.3-8.5, tables 8-1, 8-2; SWITCH_TASKS on B-12, B-13)

  // the new TSS descriptor: an available TSS (busy for IRET, which does not
  // write it), present. Its selector, limit and base wait in f_cs, c_lim and
  // n_base until TR is loaded; JMP, CALL and interrupts first mark it busy
  // (DLD clock 10, then ts_go).
  task automatic ts_desc(output logic tf, output logic [7:0] tv);
    logic [15:0] d2;
    d2 = dval(3'd2);
    tv = (fk == FK_IRET) ? 8'd10 : 8'd13;
    tf = d2[12:8] != ((fk == FK_IRET) ? 5'h03 : 5'h01);
    if (!tf && !d2[15]) begin tf = 1'b1; tv = 8'd11; end
    if (COMPACT) begin
      if (!tf) begin tdq = 1'b1; xf = 1'b1; end
    end else if (!tf) ts_take();
  endtask

  // the new TSS descriptor is accepted
  task automatic ts_take();
    logic [15:0] d2;
    d2 = dval(3'd2);
    begin
      f_cs <= dl_sel; c_lim <= din[0]; n_base <= {d2[7:0], din[1]}; dl_m <= DM_TSS;
      // the clocks of the switch by kind, TSS (DM_FAR) or task gate
      case (fk)
        FK_JMP:  xpad <= ((dl_m == DM_FAR) ? 8'd61 : 8'd57) - ((I_op == 8'hFF) ? 8'd3 : 8'd0);
        FK_CALL: xpad <= ((dl_m == DM_FAR) ? 8'd67 : 8'd63) - ((I_op == 8'hFF) ? 8'd3 : 8'd0);
        FK_INT:  xpad <= x_sw ? 8'd45 : 8'd0;
        default: xpad <= 8'd53;
      endcase
      if (fk == FK_IRET) ts_go(); else begin k_x = 7'd10; xf = 1'b1; end
    end
  endtask

  // the old TSS must hold the state (limit >= 41), else #TS(new TSS) in the
  // old task; then the old state is saved (script PTSK from clock 4)
  task automatic ts_go();
    if (COMPACT) begin tgq = 1'b1; xf = 1'b1; end
    else ts_go_do();
  endtask

  task automatic ts_go_do();
    if ((SHARE ? qx.l : tr_lim) < 16'd41) pm_fault(8'd10, {dl_sel[15:2], 2'b00});
    else begin
      if (fk != FK_INT) ret_ip <= IP;
      if (COMPACT) go(GQ_PTSK, 7'd4);
      else begin s_cls <= CL_PTSK; u_x = U_PTSK; k_x = 7'd4; kend <= 7'd99; rsp <= 3'd0; end
      dl_m <= DM_TSP; td <= 16'd14; cnt <= 6'd0; xf = 1'b1;
    end
  endtask

  // the descriptors of the new task in order: LDT, SS, CS, DS, ES; then the
  // error code of an exception that has one, and the jump
  task automatic ts_next();
    if (COMPACT) begin tnq = 1'b1; xf = 1'b1; end
    else ts_next_do();
  endtask

  task automatic ts_next_do();
    if (dl_m == DM_TLDT) dl_go(S[SS], QS_SS, DM_TSEG, SS, 2'd0, 16'd0, QP_ZERO);
    else if (dl_sg == SS) dl_go(S[CS], QS_CS, DM_TSEG, CS, 2'd0, 16'd0, QP_ZERO);
    else if (dl_sg == CS) dl_go(S[DS], QS_DS, DM_TSEG, DS, 2'd0, 16'd0, QP_ZERO);
    else if (dl_sg == DS) dl_go(S[ES], QS_ES, DM_TSEG, ES, 2'd0, 16'd0, QP_ZERO);
    else begin
      if (COMPACT) go(GQ_PTSK, (fk == FK_INT && x_er) ? 7'd20 : 7'd22);
      else begin
        s_cls <= CL_PTSK; u_x = U_PTSK; k_x = (fk == FK_INT && x_err) ? 7'd20 : 7'd22;
        rsp <= 3'd0; kend <= 7'd99;
      end
      xf = 1'b1;
    end
  endtask

  // script PTSK: the save loop (4-5), the back link (6), the busy bit of the
  // old TSS (8-12), TR (14), the read loop of the new state (16-18), the
  // error code push (20), the jump (22), the back link read of IRET (24-27)
  task automatic ts_step(output logic fin, output logic jk, output logic [6:0] kj);
    logic [15:0] v, fl;
    fin = 1'b0; jk = 1'b0; kj = 7'd0;
    v = rd_data;
    if ((k == 7'd4 || k == 7'd16) && a_req && eu_ack) begin td <= td + 16'd2; cnt <= cnt + 6'd1; end
    if (k == 7'd5 && !hold) begin
      jk = 1'b1;
      if (cnt != 6'd14) kj = 7'd4;
      // CALL and interrupts link the new task to the old one (count 14:
      // the old TR); JMP and IRET leave the old TSS available
      else if (fk == FK_CALL || fk == FK_INT) begin kj = 7'd6; td <= 16'd0; end
      else begin
        kj = 7'd8; dl_m <= DM_FAR; dl_sel <= SHARE ? qx.s : tr_sel; td <= {SHARE ? qx.s[15:3] : tr_sel[15:3], 3'b000}; rsp <= 3'd0; cnt <= 6'd15;
      end
    end
    if ((k == 7'd6 || k == 7'd12) && eu_ack) begin jk = 1'b1; kj = 7'd14; end
    // TR takes the new TSS; from here a fault is the new task's
    if (k == 7'd14) begin
      trq = 1'b1; tr_sel <= f_cs; tr_base <= n_base; tr_lim <= c_lim; ts_new <= 1'b1;
      if (c_lim < 16'd43) begin
        exc(8'd10, IP, XR_IP, 7'd4); xf = 1'b1;
        if (COMPACT) xq_ec = {f_cs[15:2], 1'b0, fk == FK_INT && x_ext()};
        else errc <= {f_cs[15:2], 1'b0, fk == FK_INT && x_ext()};
      end else begin dl_m <= DM_TSP; td <= 16'd14; cnt <= 6'd0; te <= 16'd0; rsp <= 3'd0; end
    end
    if (k == 7'd17 && !hold) begin jk = 1'b1; kj = (cnt == 6'd15) ? 7'd18 : 7'd16; end
    // the new state as it arrives: IP, FLAGS (NT set by CALL and
    // interrupts, cleared by JMP), AX-DI, the selectors with their
    // descriptors invalid, the LDT selector; MSW.TS is set
    if (k >= 7'd16 && k <= 7'd18 && rd_done) begin
      te <= te + 16'd1;
      fl = fix(v);
      case (te[3:0])
        4'd0: begin IP <= v; f_ip <= v; end
        4'd1: F <= (fk == FK_CALL || fk == FK_INT) ? (fl | 16'h4000) : (fk == FK_JMP) ? (fl & 16'hBFFF) : fl;
        4'd10, 4'd11, 4'd12, 4'd13: begin
          if (COMPACT) sgw(te[1:0] - 2'd2, SK_NULL, SV_RD);
          else begin S[te[1:0] - 2'd2] <= v; A[te[1:0] - 2'd2] <= 8'h00; end
          if (te[1:0] == 2'd3) cpl <= v[1:0];
        end
        4'd14: begin MSW[3] <= 1'b1; dl_go(v, QS_RD, DM_TLDT, 2'd0, 2'd0, 16'd0, QP_ZERO); end
        default: wport(te[2:0] - 3'd2, v, 2'b11, 1'b0, WV_RD);
      endcase
    end
    if (k == 7'd18 && !(rd_done && te[3:0] == 4'd14)) begin jk = 1'b1; kj = 7'd18; end
    if (k == 7'd20 && a_req && eu_ack) begin wport(3'd4, sp_m2, 2'b11, 1'b0, WV_SPM2); jk = 1'b1; kj = 7'd22; end
    if (a_jmp) begin fin = 1'b1; ts_new <= 1'b0; end
    if (k == 7'd27 && rdy(3'd0)) dl_go(dval(3'd0), QS_DV0, DM_TSS, 2'd0, 2'd0, 16'd0, QP_ZERO);
    // the remaining clocks of an instruction that ends with a descriptor load
    if (k == 7'd29) begin
      xpad <= xpad - 8'd1;
      if (xpad == 8'd1) fin = 1'b1; else begin jk = 1'b1; kj = 7'd29; end
    end
  endtask

  // ------------------------------------------------------------ LOADALL
  // (spec/loadall.md) The image at physical 000800h: 27 words in address
  // order (requests in clock 2), then the eight 6-byte cache entries, each
  // read as a descriptor (clocks 4, 6, 8: limit, base 15-0, access byte and
  // base 23-16). Every word is stored as it arrives, counted in te; the
  // three words of an entry arrive in din order, so ES, SS and DS take the
  // cache load path. No checks on the loaded values. MSW.PE is never
  // cleared. CPL is the DPL of the CS cache. CS:IP and the CS cache are
  // loaded by the jump (clock 12) after the wait of clock 10.
  task automatic la_step(output logic fin, output logic jk, output logic [6:0] kj);
    logic [15:0] v;
    fin = 1'b0; jk = 1'b0; kj = 7'd0;
    v = rd_data;
    if (k == 7'd2 && a_req && eu_ack) begin td <= td + 16'd2; cnt <= cnt + 6'd1; end
    if (k == 7'd3) begin jk = 1'b1; kj = (cnt == 6'd27) ? 7'd4 : 7'd2; end
    if (k == 7'd9) begin td <= td + 16'd6; cnt <= cnt + 6'd1; jk = 1'b1; kj = (cnt == 6'd34) ? 7'd10 : 7'd4; end
    if (k == 7'd10) begin
      if (te[5:0] == 6'd51 && xpad != 8'd0) xpad <= xpad - 8'd1;
      if (te[5:0] != 6'd51 || xpad != 8'd0) begin jk = 1'b1; kj = 7'd10; end
    end
    if (a_jmp) fin = 1'b1;
    if (rd_done) begin
      te <= te + 16'd1;
      // a cache entry starts after word 26 and after each entry
      if (te[5:0] == 6'd26 || (te[5:0] > 6'd26 && rsp == 3'd2)) rsp <= 3'd0;
      case (te[5:0])
        6'd3:  MSW <= {MSW[15:4], v[3:1], MSW[0] | v[0]};
        6'd11: begin tr_sel <= v; sysw(E_TR, SK_SEL, SV_RD); end
        6'd12: F <= fix(v);
        6'd13: f_ip <= v;
        6'd14: begin ldt_sel <= v; sysw(E_LDT, SK_SEL, SV_RD); end
        6'd15, 6'd16, 6'd18:                              // DS, SS, ES
          if (COMPACT) sgw(2'd2 - te[1:0], SK_SEL, SV_RD); else S[2'd2 - te[1:0]] <= v;
        6'd17: f_cs <= v;
        6'd19, 6'd20, 6'd21, 6'd22, 6'd23, 6'd24, 6'd25, 6'd26:
          wport(3'd2 - te[2:0], v, 2'b11, 1'b0, WV_RD);   // DI, SI, BP, SP, BX, DX, CX, AX
        6'd29: begin ld_c = 1'b1; ld_sg = ES; end
        6'd32: begin c_base <= {v[7:0], din[1]}; c_lim <= din[0]; c_ar <= v[15:8]; f_cpl <= v[14:13]; end
        6'd35: begin ld_c = 1'b1; ld_sg = SS; end
        6'd38: begin ld_c = 1'b1; ld_sg = DS; end
        6'd41: begin dw_q = 1'b1; dw_e = E_GDT; gdt_base <= {v[7:0], din[1]}; gdt_lim <= din[0]; end
        6'd44: begin dw_q = 1'b1; dw_e = E_LDT; ldt_base <= {v[7:0], din[1]}; ldt_lim <= din[0]; end
        6'd47: begin dw_q = 1'b1; dw_e = E_IDT; idt_base <= {v[7:0], din[1]}; idt_lim <= din[0]; end
        6'd50: begin dw_q = 1'b1; dw_e = E_TR; tr_base <= {v[7:0], din[1]}; tr_lim <= din[0]; end
        default: ;
      endcase
    end
  endtask

endmodule

// The eight general registers, written by bytes, one read port.
module palim286_gpram (
  input  wire         clk,
  input  wire  [1:0]  wb,
  input  wire  [2:0]  wa,
  input  wire  [15:0] d,
  input  wire         rd,
  input  wire  [2:0]  ra,
  output logic [15:0] q
);
  (* ramstyle = "M9K, no_rw_check" *) logic [1:0][7:0] mem [0:7];
  always_ff @(posedge clk) begin
    // fabric clock (SHARE)
    if (wb[0]) mem[wa][0] <= d[7:0];
    if (wb[1]) mem[wa][1] <= d[15:8];
    if (rd) q <= mem[ra];
  end
endmodule

// Eight 64-bit entries, written by bytes, one read port.
module palim286_segram (
  input  wire         clk,
  input  wire  [7:0]  wb,
  input  wire  [2:0]  wa,
  input  wire  [63:0] d,
  input  wire         rd,
  input  wire  [2:0]  ra,
  output logic [63:0] q
);
  (* ramstyle = "M9K, no_rw_check" *) logic [7:0][7:0] mem [0:7];
  always_ff @(posedge clk) begin
    // fabric clock (SHARE)
    if (wb[0]) mem[wa][0] <= d[7:0];
    if (wb[1]) mem[wa][1] <= d[15:8];
    if (wb[2]) mem[wa][2] <= d[23:16];
    if (wb[3]) mem[wa][3] <= d[31:24];
    if (wb[4]) mem[wa][4] <= d[39:32];
    if (wb[5]) mem[wa][5] <= d[47:40];
    if (wb[6]) mem[wa][6] <= d[55:48];
    if (wb[7]) mem[wa][7] <= d[63:56];
    if (rd) q <= mem[ra];
  end
endmodule

`default_nettype wire
