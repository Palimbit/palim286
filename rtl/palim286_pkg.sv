// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (c) 2026 rtzor (Palimbit)
//
// 80286 arithmetic, logic, shift and instruction-format functions.
// Flag results follow PRM Appendix B "Flags Modified"; flags the manual
// leaves undefined get the value these functions produce.

`default_nettype none
`timescale 1ns/1ps

package palim286_pkg;

  // FLAGS bit positions
  localparam int FC = 0, FP = 2, FA = 4, FZ = 6, FS = 7, FT = 8, FI = 9, FD = 10, FO = 11;

  // ALU operations (the REG field of 80-83 and the 00-3F rows)
  localparam logic [3:0] A_ADD = 4'd0, A_OR = 4'd1, A_ADC = 4'd2, A_SBB = 4'd3,
                         A_AND = 4'd4, A_SUB = 4'd5, A_XOR = 4'd6, A_CMP = 4'd7,
                         A_INC = 4'd8, A_DEC = 4'd9, A_NEG = 4'd10, A_NOT = 4'd11,
                         A_PASS = 4'd12, A_TEST = 4'd13, A_ARPL = 4'd14;

  function automatic logic parity8(input logic [7:0] v);
    return ~^v;
  endfunction

  // result in [15:0], new flags in [31:16]
  function automatic logic [31:0] alu(input logic [3:0] op, input logic w,
                                      input logic [15:0] a, b, input logic [15:0] f);
    logic [16:0] r, x, y, s;
    logic [15:0] nf;
    logic c, cin, sub, msb_a, msb_b, msb_r, logic_op, keep_c;
    nf = f;
    cin = 1'b0; sub = 1'b0; logic_op = 1'b0; keep_c = 1'b0;
    // one adder: x + (y or its complement) + carry
    x = {1'b0, a}; y = {1'b0, b}; c = 1'b0;
    case (op)
      A_ADC:  begin cin = f[FC]; c = cin; end
      A_SUB, A_CMP: begin sub = 1'b1; c = 1'b1; end
      A_SBB:  begin sub = 1'b1; cin = f[FC]; c = ~cin; end
      A_INC:  begin keep_c = 1'b1; y = 17'd1; end
      A_DEC:  begin keep_c = 1'b1; sub = 1'b1; y = 17'd1; c = 1'b1; end
      A_NEG:  begin sub = 1'b1; x = 17'd0; y = {1'b0, a}; c = 1'b1; end
      default: ;
    endcase
    s = x + (sub ? ~y : y) + {16'd0, c};
    case (op)
      A_OR:   begin logic_op = 1'b1; r = {1'b0, a | b}; end
      A_AND, A_TEST: begin logic_op = 1'b1; r = {1'b0, a & b}; end
      A_XOR:  begin logic_op = 1'b1; r = {1'b0, a ^ b}; end
      A_NOT:  r = {1'b0, ~a};
      A_PASS: r = {1'b0, b};
      default: r = s;
    endcase
    if (op == A_NOT || op == A_PASS) return {f, r[15:0]};
    // ARPL: the RPL of a raised to the RPL of b, ZF when it changes
    if (op == A_ARPL) begin
      nf[FZ] = a[1:0] < b[1:0];
      return {nf, a[15:2], nf[FZ] ? b[1:0] : a[1:0]};
    end
    // operand of the subtraction as seen by the adder
    if (op == A_NEG) begin
      msb_a = 1'b0; msb_b = w ? a[15] : a[7];
    end else begin
      msb_a = w ? a[15] : a[7];
      msb_b = (op == A_INC || op == A_DEC) ? 1'b0 : (w ? b[15] : b[7]);
    end
    msb_r = w ? r[15] : r[7];
    nf[FZ] = w ? (r[15:0] == 16'd0) : (r[7:0] == 8'd0);
    nf[FS] = msb_r;
    nf[FP] = parity8(r[7:0]);
    if (logic_op) begin
      nf[FC] = 1'b0; nf[FO] = 1'b0; nf[FA] = 1'b0;
    end else begin
      if (op == A_NEG) nf[FA] = a[3:0] != 4'd0;
      else if (op == A_INC || op == A_DEC) nf[FA] = (a[4] ^ r[4]) ;
      else nf[FA] = a[4] ^ b[4] ^ r[4];
      if (!keep_c) begin
        if (op == A_NEG) nf[FC] = w ? (a != 16'd0) : (a[7:0] != 8'd0);
        else nf[FC] = w ? r[16] : (a[8] ^ b[8] ^ r[8]);
      end
      if (sub) nf[FO] = (msb_a ^ msb_b) & (msb_a ^ msb_r);
      else nf[FO] = ~(msb_a ^ msb_b) & (msb_a ^ msb_r);
    end
    return {nf, r[15:0]};
  endfunction

  // One step of a shift or rotate, REG field: 0 ROL 1 ROR 2 RCL 3 RCR
  // 4 SHL 5 SHR 6 SAL 7 SAR. Returns {carry, value}; the upper byte of a
  // byte operand is kept.
  function automatic logic [16:0] shift1(input logic [2:0] op, input logic w,
                                         input logic [15:0] v, input logic c);
    logic [15:0] r;
    logic msb, co;
    msb = w ? v[15] : v[7];
    r = v; co = c;
    case (op)
      3'd0: begin co = msb; r = w ? {v[14:0], v[15]} : {v[15:8], v[6:0], v[7]}; end
      3'd1: begin co = v[0]; r = w ? {v[0], v[15:1]} : {v[15:8], v[0], v[7:1]}; end
      3'd2: begin co = msb; r = w ? {v[14:0], c} : {v[15:8], v[6:0], c}; end
      3'd3: begin co = v[0]; r = w ? {c, v[15:1]} : {v[15:8], c, v[7:1]}; end
      3'd4, 3'd6: begin co = msb; r = w ? {v[14:0], 1'b0} : {v[15:8], v[6:0], 1'b0}; end
      3'd5: begin co = v[0]; r = w ? {1'b0, v[15:1]} : {v[15:8], 1'b0, v[7:1]}; end
      default: begin co = v[0]; r = w ? {v[15], v[15:1]} : {v[15:8], v[7], v[7:1]}; end
    endcase
    return {co, r};
  endfunction

  // Flags after the last step: prev is the operand before that step.
  function automatic logic [15:0] shift_flags(input logic [2:0] op, input logic w,
                                              input logic [15:0] prev, r, input logic c,
                                              input logic [15:0] f);
    logic [15:0] nf;
    logic msb;
    nf = f;
    msb = w ? r[15] : r[7];
    nf[FC] = c;
    case (op)
      3'd0, 3'd2, 3'd4, 3'd6: nf[FO] = msb ^ c;
      3'd1, 3'd3: nf[FO] = msb ^ (w ? r[14] : r[6]);
      3'd5: nf[FO] = w ? prev[15] : prev[7];
      default: nf[FO] = 1'b0;
    endcase
    if (op[2]) begin
      nf[FZ] = w ? (r == 16'd0) : (r[7:0] == 8'd0);
      nf[FS] = msb;
      nf[FP] = parity8(r[7:0]);
      nf[FA] = 1'b0;
    end
    return nf;
  endfunction

  // DAA DAS AAA AAS: op 0 1 2 3; result AX in [15:0]
  function automatic logic [31:0] adjust(input logic [1:0] op, input logic [15:0] ax,
                                         input logic [15:0] f);
    logic [7:0] al, ah, old_al;
    logic [15:0] nf;
    logic c;
    nf = f; al = ax[7:0]; ah = ax[15:8]; old_al = al; c = f[FC];
    case (op)
      2'd0: begin
        if (al[3:0] > 4'd9 || f[FA]) begin al = al + 8'd6; nf[FA] = 1'b1; end else nf[FA] = 1'b0;
        if (old_al > 8'h99 || c) begin al = al + 8'h60; nf[FC] = 1'b1; end else nf[FC] = 1'b0;
      end
      2'd1: begin
        // the borrow of the low adjustment also sets CF
        nf[FC] = 1'b0;
        if (al[3:0] > 4'd9 || f[FA]) begin nf[FC] = al < 8'd6; al = al - 8'd6; nf[FA] = 1'b1; end else nf[FA] = 1'b0;
        if (old_al > 8'h99 || c) begin al = al - 8'h60; nf[FC] = 1'b1; end
      end
      2'd2: begin
        // the 80286 adds 0106h to AX: a carry out of AL reaches AH
        if (al[3:0] > 4'd9 || f[FA]) begin {ah, al} = {ah, al} + 16'h0106; nf[FA] = 1'b1; nf[FC] = 1'b1; end
        else begin nf[FA] = 1'b0; nf[FC] = 1'b0; end
        al = {4'h0, al[3:0]};
      end
      default: begin
        if (al[3:0] > 4'd9 || f[FA]) begin {ah, al} = {ah, al} - 16'h0106; nf[FA] = 1'b1; nf[FC] = 1'b1; end
        else begin nf[FA] = 1'b0; nf[FC] = 1'b0; end
        al = {4'h0, al[3:0]};
      end
    endcase
    nf[FZ] = (al == 8'd0); nf[FS] = al[7]; nf[FP] = parity8(al);
    if (op[1] == 1'b0) nf[FO] = op[0] ? (old_al[7] & ~al[7]) : (~old_al[7] & al[7]);
    return {nf, ah, al};
  endfunction

  function automatic logic cond(input logic [3:0] cc, input logic [15:0] f);
    logic r;
    case (cc[3:1])
      3'd0: r = f[FO];
      3'd1: r = f[FC];
      3'd2: r = f[FZ];
      3'd3: r = f[FC] | f[FZ];
      3'd4: r = f[FS];
      3'd5: r = f[FP];
      3'd6: r = f[FS] ^ f[FO];
      default: r = (f[FS] ^ f[FO]) | f[FZ];
    endcase
    return r ^ cc[0];
  endfunction

  // ---------------------------------------------------- instruction format
  function automatic logic is_prefix(input logic [7:0] b);
    return b == 8'h26 || b == 8'h2E || b == 8'h36 || b == 8'h3E ||
           b == 8'hF0 || b == 8'hF2 || b == 8'hF3;
  endfunction

  function automatic logic has_modrm(input logic op0f, input logic [7:0] op);
    if (op0f) return op <= 8'h03;
    if (op < 8'h40) return op[2] == 1'b0 && op[7:6] == 2'b00;
    case (op)
      8'h62, 8'h63, 8'h69, 8'h6B, 8'hC0, 8'hC1, 8'hC4, 8'hC5, 8'hC6, 8'hC7,
      8'hF6, 8'hF7, 8'hFE, 8'hFF: return 1'b1;
      default: return (op[7:4] == 4'h8) || (op[7:2] == 6'b110100) || (op[7:3] == 5'b11011);
    endcase
  endfunction

  // Immediate fields after the ModRM/displacement:
  // [1:0] bytes of field 1, [2] field 1 is sign-extended (one more clock),
  // [4:3] bytes of field 2.
  function automatic logic [4:0] imm_spec(input logic op0f, input logic [7:0] op,
                                          input logic [7:0] mrm);
    if (op0f) return 5'd0;
    if (op < 8'h40 && op[7:6] == 2'b00 && op[2:0] == 3'd4) return 5'b00_0_01;
    if (op < 8'h40 && op[7:6] == 2'b00 && op[2:0] == 3'd5) return 5'b00_0_10;
    case (op)
      8'h68, 8'h69, 8'h81, 8'hA0, 8'hA1, 8'hA2, 8'hA3, 8'hA9, 8'hC2, 8'hC7,
      8'hCA, 8'hE8, 8'hE9: return 5'b00_0_10;
      8'h6A, 8'h6B, 8'h83: return 5'b00_1_01;
      8'hEB: return 5'b00_1_01;
      8'h80, 8'h82, 8'hA8, 8'hC0, 8'hC1, 8'hC6, 8'hCD, 8'hD4, 8'hD5,
      8'hE4, 8'hE5, 8'hE6, 8'hE7: return 5'b00_0_01;
      8'h9A, 8'hEA: return 5'b10_0_10;
      8'hC8: return 5'b01_0_10;
      8'hF6: return mrm[5:4] == 2'b00 ? 5'b00_0_01 : 5'd0;
      8'hF7: return mrm[5:4] == 2'b00 ? 5'b00_0_10 : 5'd0;
      default: begin
        if (op[7:4] == 4'h7) return 5'b00_1_01;
        if (op[7:2] == 6'b111000) return 5'b00_1_01;
        if (op[7:3] == 5'b10110) return 5'b00_0_01;
        if (op[7:3] == 5'b10111) return 5'b00_0_10;
        return 5'd0;
      end
    endcase
  endfunction

endpackage

`default_nettype wire
