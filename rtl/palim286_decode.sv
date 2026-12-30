// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (c) 2026 rtzor (Palimbit)
//
// 80286 instruction unit: takes bytes from the prefetch queue, one per
// processor clock, and places decoded instructions in a queue of DEPTH
// entries for the execution unit (HWR 3-37: up to three decoded
// instructions). Field timing: a prefix, the opcode, the ModRM byte and
// each immediate byte take one clock; a displacement takes two clocks and a
// third with base and index; a sign-extended 8-bit field takes two, and the
// next instruction starts a clock later. A
// decoded instruction is available to the execution unit LAT clocks after
// it is placed in the queue. An instruction longer than 10 bytes is marked
// for exception 13.

`default_nettype none
`timescale 1ns/1ps

module palim286_decode #(
  parameter int DEPTH = 3,
  parameter int LAT = 3,
  // 1: the area-reduced implementation; same behaviour clock by clock
  parameter bit COMPACT = 1'b0,
  // 1 (with COMPACT): the decoded queue in block RAM, written with ce and
  // read in the fabric clock after it; ce comes at least every 8 fabric
  // clocks
  parameter bit SHARE = 1'b0
) (
  input  wire         clk, ce, rst,
  input  wire         flush,
  input  wire  [15:0] flush_ip,
  input  wire  [47:0] q,
  input  wire  [2:0]  qcount,
  output logic        take,
  // head of the decoded queue
  output logic        head_valid, head_ready,
  output logic [88:0] head,
  output logic [11:0] head_nx,           // next head: 0F flag, opcode, ModRM REG
  output logic [8:0]  head_da,           // SHARE: dispatch ROM address of the head
  input  wire         eu_take,
  output logic        stop               // a control transfer or HLT is queued
);
  import palim286_pkg::*;

  localparam logic [3:0] S_OPC = 4'd0, S_OP2 = 4'd1, S_MRM = 4'd2, S_D0 = 4'd3,
                         S_D1 = 4'd4, S_BI = 4'd5, S_I0 = 4'd6, S_I1 = 4'd7,
                         S_J0 = 4'd9, S_J1 = 4'd10, S_FULL = 4'd11,
                         S_STOP = 4'd12, S_IX = 4'd13, S_GAP = 4'd14;

  logic [3:0]  st;
  logic [7:0]  e_op, e_mrm;
  logic        e_0f, e_lock;
  logic [15:0] e_disp, e_imm, e_ip0, ip;
  logic [2:0]  e_seg;
  logic [1:0]  e_rep;
  logic [3:0]  e_len;
  logic [4:0]  e_spec;
  logic        e_gap;                   // displacement without base and index

  // decoded queue
  logic [88:0] ent [0:DEPTH-1];
  logic        val [0:DEPTH-1];
  logic [1:0]  age [0:DEPTH-1];

  // SHARE: the entries in a ring of four, of which DEPTH hold instructions;
  // the mark of a control transfer (bit 88) also moves with val and age
  // with the address of its dispatch word in bits 97-89
  (* ramstyle = "M9K, no_rw_check" *) logic [97:0] qram [0:3];
  logic [97:0] hq;
  logic [1:0]  rp, wp;
  logic        ce_d;                   // the fabric clock after ce
  logic        sp [0:DEPTH-1];
  logic [88:0] h0;
  assign h0 = SHARE ? hq[88:0] : ent[0];
  assign head_da = SHARE ? hq[97:89] : 9'd0;

  logic [7:0] b;
  assign b = q[7:0];

  logic room;                          // the queue can take an entry this clock
  assign room = !val[DEPTH-1] || eu_take;

  // ------------------------------------------------------------ one step
  logic need, have, fin, step;
  logic [3:0] nst;
  logic [7:0] mrm_now;
  logic [4:0] spec_now;
  logic       op0f_now;
  logic [7:0] op_now;

  function automatic logic stop_op(input logic op0f, input logic [7:0] op, input logic [7:0] mrm);
    if (op0f) return 1'b0;
    case (op)
      8'hE8, 8'hE9, 8'hEA, 8'hEB, 8'h9A, 8'hC2, 8'hC3, 8'hCA, 8'hCB, 8'hCC,
      8'hCD, 8'hCE, 8'hCF, 8'hF4: return 1'b1;
      8'hFF: return mrm[5:4] == 2'b01 || mrm[5:4] == 2'b10;
      default: return 1'b0;
    endcase
  endfunction

  // field after the ModRM/displacement, or the end
  function automatic logic [3:0] after_ea(input logic [4:0] spec);
    return spec[1:0] != 2'd0 ? S_I0 : (spec[4:3] != 2'd0 ? S_J0 : S_FULL);
  endfunction

  always_comb begin
    need = 1'b0; fin = 1'b0; nst = st;
    op_now = e_op; op0f_now = e_0f; mrm_now = e_mrm; spec_now = e_spec;
    case (st)
      S_OPC: begin
        need = 1'b1;
        if (is_prefix(b)) nst = S_OPC;
        else if (b == 8'h0F) nst = S_OP2;
        else begin
          op_now = b; op0f_now = 1'b0;
          spec_now = imm_spec(1'b0, b, 8'h00);
          if (has_modrm(1'b0, b)) nst = S_MRM;
          else begin nst = after_ea(spec_now); fin = nst == S_FULL; end
        end
      end
      S_OP2: begin
        need = 1'b1; op_now = b; op0f_now = 1'b1; spec_now = 5'd0;
        if (has_modrm(1'b1, b)) nst = S_MRM;
        else begin nst = S_FULL; fin = 1'b1; end
      end
      S_MRM: begin
        need = 1'b1; mrm_now = b;
        spec_now = imm_spec(e_0f, e_op, b);
        if (b[7:6] == 2'b01 || b[7:6] == 2'b10 || (b[7:6] == 2'b00 && b[2:0] == 3'd6)) nst = S_D0;
        else begin nst = after_ea(spec_now); fin = nst == S_FULL; end
      end
      S_D0: begin need = 1'b1; nst = S_D1; end
      S_D1: begin
        need = e_mrm[7:6] != 2'b01;
        // a based displacement always takes the third clock; a direct
        // address only when nothing follows
        if (e_mrm[7:6] != 2'b00 || after_ea(e_spec) == S_FULL) nst = S_BI;
        else nst = after_ea(e_spec);
      end
      S_BI: begin nst = after_ea(e_spec); fin = nst == S_FULL; end
      S_I0: begin
        need = 1'b1;
        if (e_spec[1:0] == 2'd2) nst = S_I1;
        else if (e_spec[2]) nst = S_IX;
        else begin nst = e_spec[4:3] != 2'd0 ? S_J0 : S_FULL; fin = nst == S_FULL; end
      end
      S_IX: begin nst = S_FULL; fin = 1'b1; end
      S_GAP: nst = S_OPC;
      S_I1: begin need = 1'b1; nst = e_spec[4:3] != 2'd0 ? S_J0 : S_FULL; fin = nst == S_FULL; end
      S_J0: begin
        need = 1'b1;
        if (e_spec[4:3] == 2'd2) nst = S_J1;
        else begin nst = S_FULL; fin = 1'b1; end
      end
      S_J1: begin need = 1'b1; nst = S_FULL; fin = 1'b1; end
      S_STOP: nst = S_STOP;
      default: begin fin = 1'b1; nst = S_FULL; end   // S_FULL: waiting for room
    endcase
  end

  assign have = qcount != 3'd0;
  // a step that completes the instruction waits for room in the queue
  // length check: the 11th byte of one instruction raises #13
  logic over;
  assign over = need && e_len == 4'd10;

  assign step = (!need || have) && (!fin || room) && !flush && !over;
  assign take = step && need;

  // ------------------------------------------------------------ registers
  logic [88:0] new_ent;
  logic        push;
  always_comb begin
    new_ent = '0;
    new_ent[7:0]   = op_now;
    new_ent[8]     = op0f_now;
    new_ent[16:9]  = mrm_now;
    new_ent[32:17] = e_disp;
    new_ent[48:33] = e_imm;
    new_ent[51:49] = e_seg;
    new_ent[52]    = e_lock;
    new_ent[54:53] = e_rep;
    new_ent[70:55] = e_ip0;
    new_ent[86:71] = ip + {15'd0, take};
    new_ent[87]    = over;
    new_ent[88]    = stop_op(op0f_now, op_now, mrm_now) && !over;
    // bytes taken in the last step
    if (take && !over) begin
      case (st)
        S_D1: new_ent[32:25] = b;
        S_I0: new_ent[48:33] = {8'h00, b};
        S_I1: new_ent[48:41] = b;
        S_J0: new_ent[24:17] = b;
        S_J1: new_ent[32:25] = b;
        default: ;
      endcase
    end
  end
  assign push = (step && fin) || (over && room && !flush);
  always_ff @(posedge clk) begin
    // fabric clock (SHARE)
    ce_d <= ce || rst;
    if (ce && push) qram[wp] <= {palim286_drom_pkg::drom_addr(new_ent[8], new_ent[7:0], new_ent[14:12]), new_ent};
    if (ce_d) hq <= qram[rp];
    if (rst || (ce && flush)) begin rp <= 2'd0; wp <= 2'd0; end
    else if (ce) begin rp <= rp + {1'b0, eu_take}; wp <= wp + {1'b0, push}; end
  end
  // without base and index the address is ready a clock earlier
  logic early;
  assign early = e_gap && (st == S_BI || e_mrm[7:6] != 2'b00);

  always_ff @(posedge clk) begin
    if (rst || (ce && flush)) begin
      st <= S_OPC; e_seg <= 3'd0; e_lock <= 1'b0; e_rep <= 2'd0; e_len <= 4'd0;
      e_disp <= 16'd0; e_imm <= 16'd0; e_op <= 8'h00; e_0f <= 1'b0; e_mrm <= 8'h00;
      e_spec <= 5'd0; e_gap <= 1'b0;
      if (rst) ip <= 16'hFFF0; else ip <= flush_ip;
      e_ip0 <= rst ? 16'hFFF0 : flush_ip;
      for (int i = 0; i < DEPTH; i++) begin val[i] <= 1'b0; age[i] <= 2'd0; ent[i] <= '0; end
    end else if (ce) begin
      // queue shift, ageing, push
      begin
        logic [88:0] te [0:DEPTH-1];
        logic        tv [0:DEPTH-1];
        logic [1:0]  ta [0:DEPTH-1];
        for (int i = 0; i < DEPTH; i++) begin
          te[i] = ent[i]; tv[i] = val[i];
          ta[i] = (val[i] && age[i] != 2'd3) ? age[i] + 2'd1 : age[i];
        end
        if (eu_take) begin
          for (int i = 0; i < DEPTH - 1; i++) begin te[i] = te[i + 1]; tv[i] = tv[i + 1]; ta[i] = ta[i + 1]; end
          tv[DEPTH-1] = 1'b0;
        end
        if (push) begin
          // the first free entry (entries are kept packed)
          logic done;
          done = 1'b0;
          for (int i = 0; i < DEPTH; i++)
            if (!tv[i] && !done) begin te[i] = new_ent; tv[i] = 1'b1; ta[i] = early ? 2'd1 : 2'd0; done = 1'b1; end
        end
        for (int i = 0; i < DEPTH; i++) begin
          if (!COMPACT) ent[i] <= te[i];
          val[i] <= tv[i]; age[i] <= ta[i];
        end
        // COMPACT: the same entries, each written as one load with a
        // two-way select: the new entry when it lands here (the first free
        // place once the head has left), else the next entry on a take
        if (COMPACT) begin
          logic [1:0] nh;
          nh = 2'd0;
          for (int i = 0; i < DEPTH; i++) nh = nh + {1'b0, val[i]};
          if (eu_take) nh = nh - 2'd1;
          for (int i = 0; i < DEPTH; i++) begin
            if (push && nh == i[1:0]) sp[i] <= new_ent[88];
            else if (eu_take && i < DEPTH - 1) sp[i] <= sp[(i < DEPTH - 1) ? i + 1 : i];
            if (push && nh == i[1:0]) ent[i] <= new_ent;
            else if (eu_take && i < DEPTH - 1) ent[i] <= ent[(i < DEPTH - 1) ? i + 1 : i];
          end
        end
      end

      if (push) begin
        // after a control transfer or HLT nothing more is decoded; after a
        // displacement the next instruction starts one clock later
        // INTO stops prefetch but not decoding
        st <= (new_ent[88] && !(op_now == 8'hCE && !op0f_now)) ? S_STOP : ((st == S_IX && !(e_mrm[7:6] == 2'b01 || e_mrm[7:6] == 2'b10)) ? S_GAP : S_OPC);
        e_gap <= 1'b0; e_seg <= 3'd0; e_lock <= 1'b0; e_rep <= 2'd0; e_len <= 4'd0; e_mrm <= 8'h00;
        e_disp <= 16'd0; e_imm <= 16'd0;
        ip <= ip + {15'd0, take};
        e_ip0 <= ip + {15'd0, take};
      end else if (step) begin
        st <= nst;
        // the address addition of a displacement overlaps the immediate
        if (st == S_D1) e_gap <= !(e_mrm[7:6] != 2'b00 && !e_mrm[2]);
        e_op <= op_now; e_0f <= op0f_now; e_mrm <= mrm_now; e_spec <= spec_now;
        if (take) begin
          ip <= ip + 16'd1;
          e_len <= e_len + 4'd1;
          case (st)
            S_OPC: begin
              if (b[7:5] == 3'b001 && b[2:0] == 3'b110) e_seg <= {1'b1, b[4:3]};
              if (b == 8'hF0) e_lock <= 1'b1;
              if (b == 8'hF2 || b == 8'hF3) e_rep <= {1'b1, b[0]};
            end
            S_D0: e_disp <= {{8{b[7]}}, b};
            S_D1: e_disp[15:8] <= b;
            S_I0: e_imm <= e_spec[2] ? {{8{b[7]}}, b} : {8'h00, b};
            S_I1: e_imm[15:8] <= b;
            S_J0: e_disp <= {8'h00, b};
            S_J1: e_disp[15:8] <= b;
            default: ;
          endcase
        end
      end
    end
  end

  // the head entry after this clock, as the queue update below makes it:
  // the execution unit's dispatch ROM loads its address from it
  always_comb begin
    logic [88:0] e;
    logic        v;
    e = ent[0]; v = val[0];
    if (eu_take) begin
      v = 1'b0;
      for (int i = 1; i < DEPTH; i++) if (i == 1) begin e = ent[i]; v = val[i]; end
    end
    if (push && !v) e = new_ent;
    if (flush) e = '0;
    head_nx = {e[8], e[7:0], e[14:12]};
  end

  assign head_valid = val[0];
  // POP to memory reads the stack first and does not wait for the base and
  // index addition of its address
  assign head_ready = val[0] && (age[0] >= LAT[1:0] ||
                      (age[0] >= LAT[1:0] - 2'd1 && !h0[8] && h0[7:0] == 8'h8F &&
                       (h0[16:15] == 2'b01 || h0[16:15] == 2'b10) && !h0[11]));
  assign head = h0;
  // prefetch stays stopped once a transfer is seen, until the queue is
  // flushed or the execution unit takes an instruction that is not one
  logic stk, stop_now;
  always_comb begin
    stop_now = 1'b0;
    for (int i = 0; i < DEPTH; i++) if (val[i] && (SHARE ? sp[i] : ent[i][88]) && age[i] >= 2'd2) stop_now = 1'b1;
  end
  always_ff @(posedge clk) begin
    if (rst || (ce && flush)) stk <= 1'b0;
    else if (ce) begin
      if (stop_now) stk <= 1'b1;
      else if (eu_take && !(SHARE ? sp[0] : ent[0][88])) stk <= 1'b0;
    end
  end
  assign stop = stop_now || stk;
endmodule

`default_nettype wire
