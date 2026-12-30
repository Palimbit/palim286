// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (c) 2026 rtzor (Palimbit)
//
// Bench model of the 80287 port side, as the 80286 sees it: the I/O ports
// 00F8h (command), 00FAh (operand words), 00FCh (instruction and operand
// address) and the BUSY#, ERROR#, PEREQ and PEACK# pins (HWR 6-1..6-6;
// 287 data sheet 3-119..3-128 in the Intel 1990 Microprocessors handbook).
// No numerics: a load records the words it receives, a store sends the
// words 0A000h + n (FNSTCW sends the control word, FNSTSW the status word),
// a register instruction keeps BUSY for a set time.
//
// The order of the port writes is the one recorded from the 80286
// (spec/bus.md, ESC): {ModRM, opcode} to 00F8h, then IP and CS and, for a
// memory operand, the offset and segment to 00FCh. The model then starts
// the instruction: BUSY active until the last operand word has moved and
// the execution time has passed. PEREQ is one request per word: it drops
// at PEACK# and rises again a set time after the word moved. FNSTSW AX
// (DF E0) answers one read of 00FAh with the status word. FNINIT ends any
// instruction, its requests and the error. FNCLEX, FNSTSW, FNSTCW,
// FNSTENV, FNSAVE, FSETPM, FENI and FDISI do not set BUSY (287 DS 3-128).
// An unmasked error (+npx_err=N: the Nth instruction) sets ES and ERROR#
// before BUSY# goes inactive.
//
// Checks, each printed as "NPX_ERR": a command other than FNINIT while
// BUSY is active; a 00FCh word with no command; a 00FAh transfer that no
// request or FNSTSW AX asked for; PEACK# without PEREQ; a channel word
// whose first operation did not carry PEACK#.
//
// Plusargs: +npx (present), +npx_reqdly=N (clocks before PEREQ, default 2),
// +npx_exec=N (BUSY time after the operands, default 20), +npx_err=N,
// +npx_status=H (initial status word), +npx_cw=H (initial control word),
// +npx_early=N (N > 0: BUSY goes inactive N clocks after the Ts of the
// 00FAh read of the last store word, so it can lead the end of that cycle and
// the memory write that follows).

`timescale 1ns/1ps
`default_nettype none

module npx287_model (
  input  wire         clk, ce, rst,
  input  wire  [31:0] cnum,           // processor clock number, for the log
  input  wire         bus_valid,
  input  wire  [1:0]  bus_phase,
  input  wire  [2:0]  bus_kind,
  input  wire  [23:0] bus_addr,
  input  wire  [15:0] bus_wdata,
  input  wire         ready,
  output logic        rsel,           // the model answers the read in Tc
  output logic [15:0] rdata,
  input  wire         peack_n,
  output logic        busy_n, error_n, pereq
);
  int present, reqdly, exec_t, err_at, early, early_left;
  logic [15:0] status, cw;
  initial begin
    present = $test$plusargs("npx");
    if (!$value$plusargs("npx_reqdly=%d", reqdly)) reqdly = 2;
    if (!$value$plusargs("npx_exec=%d", exec_t)) exec_t = 20;
    if (!$value$plusargs("npx_err=%d", err_at)) err_at = 0;
    if (!$value$plusargs("npx_early=%d", early)) early = 0;
  end

  logic        busy, err, cmd_pend, sw_ax, st_dir, acked;
  logic [7:0]  op, mrm;
  int          ptr_left, words, wleft, req_t, exec_left, ncmd, nerr, widx;
  logic [15:0] ptrs [0:3];
  int          nptr;

  // operand words of a memory form (8087/80287 opcode table)
  function automatic int nwords(input logic [7:0] o, input logic [7:0] m);
    logic [2:0] r;
    r = m[5:3];
    case (o)
      8'hD8: return 2;
      8'hDA: return 2;
      8'hDC: return 4;
      8'hDE: return 1;
      8'hD9: case (r) 3'd0, 3'd2, 3'd3: return 2; 3'd4, 3'd6: return 7; default: return 1; endcase
      8'hDB: case (r) 3'd5, 3'd7: return 5; default: return 2; endcase
      8'hDD: case (r) 3'd4, 3'd6: return 47; 3'd7: return 1; default: return 4; endcase
      default: case (r) 3'd0, 3'd2, 3'd3: return 1; 3'd4, 3'd6: return 5; default: return 4; endcase  // DF
    endcase
  endfunction
  // the processor extension writes memory: odd opcode, REG 2, 3, 6, 7
  function automatic logic is_store(input logic [7:0] o, input logic [7:0] m);
    return o[0] && m[4];
  endfunction
  // control instructions the bus interface runs without setting BUSY
  function automatic logic no_busy(input logic [7:0] o, input logic [7:0] m);
    return (o == 8'hDB && (m == 8'hE0 || m == 8'hE1 || m == 8'hE2 || m == 8'hE4)) ||
           (o == 8'hDF && m == 8'hE0) ||
           ((o == 8'hD9 || o == 8'hDD) && m[7:6] != 2'b11 && m[5:4] == 2'b11);
  endfunction

  logic done_now;
  assign done_now = bus_valid && bus_phase == 2'd2 && ready;
  logic io_npx;
  assign io_npx = bus_addr[23:16] == 8'h00 && bus_addr[15:3] == 13'h001F;   // 00F8h-00FFh

  always_comb begin
    rsel = present != 0 && bus_valid && bus_phase == 2'd2 && bus_kind == 3'd3 && io_npx;
    rdata = 16'hFFFF;
    if (rsel && bus_addr[2:0] == 3'd2) begin
      if (sw_ax) rdata = status;
      else if (op == 8'hD9 && mrm[5:3] == 3'd7) rdata = cw;
      else if (op == 8'hDD && mrm[5:3] == 3'd7) rdata = status;
      else rdata = 16'hA000 + widx[15:0];
    end else if (rsel && bus_addr[2:0] == 3'd0) rdata = status;
  end

  assign busy_n  = !(present != 0 && busy);
  assign error_n = !(present != 0 && err);

  task automatic fail(input string s);
    nerr++;
    $display("NPX_ERR %0d %s", cnum, s);
  endtask

  always_ff @(posedge clk) begin
    if (rst) begin
      busy <= 1'b0; err <= 1'b0; pereq <= 1'b0; cmd_pend <= 1'b0; sw_ax <= 1'b0; acked <= 1'b0;
      wleft = 0; req_t = 0; exec_left = 0; ncmd = 0; nerr = 0; ptr_left = 0; widx = 0; nptr = 0; early_left = 0;
      if (!$value$plusargs("npx_status=%h", status)) status = 16'h0000;
      if (!$value$plusargs("npx_cw=%h", cw)) cw = 16'h037F;
      op <= 8'h00; mrm <= 8'h00; st_dir <= 1'b0;
    end else if (ce && present != 0) begin
      // PEACK# drops the request of one word
      if (!peack_n) begin
        if (!pereq && !acked) fail("PEACK# without PEREQ");
        pereq <= 1'b0; acked <= 1'b1;
      end
      if (done_now && io_npx && bus_kind == 3'd4) begin
        case (bus_addr[2:0])
          3'd0: begin
            if (busy && !(bus_wdata == 16'hE3DB)) fail($sformatf("command %04h while BUSY", bus_wdata));
            if (cmd_pend) fail("command before the address words of the previous one");
            op <= bus_wdata[7:0]; mrm <= bus_wdata[15:8]; cmd_pend <= 1'b1; nptr = 0;
            ptr_left = (bus_wdata[15:14] == 2'b11) ? 2 : 4;
            if (bus_wdata == 16'hE3DB) begin
              // FNINIT: ends the instruction, its requests and the error
              busy <= 1'b0; err <= 1'b0; pereq <= 1'b0; wleft = 0; exec_left = 0; req_t = 0;
              status = 16'h0000; cw = 16'h037F;
            end
            $display("NPX CMD %0d %02h %02h", cnum, bus_wdata[7:0], bus_wdata[15:8]);
          end
          3'd4: begin
            if (!cmd_pend) fail("00FCh word without a command");
            else begin
              ptrs[nptr] = bus_wdata; nptr++;
              ptr_left--;
              if (ptr_left == 0) begin
                // the instruction starts
                cmd_pend <= 1'b0; ncmd++;
                $display("NPX PTR %0d %04h %04h %04h %04h", cnum, ptrs[0], ptrs[1], nptr > 2 ? ptrs[2] : 16'h0, nptr > 3 ? ptrs[3] : 16'h0);
                widx = 0;
                if (op == 8'hDB && mrm == 8'hE2) begin err <= 1'b0; status = status & 16'h7F00; end   // FNCLEX
                else if (op == 8'hDF && mrm == 8'hE0) sw_ax <= 1'b1;                             // FNSTSW AX
                else if (op == 8'hDB && mrm == 8'hE3) ;                                          // FNINIT
                else begin
                  if (!no_busy(op, mrm)) busy <= 1'b1;
                  if (mrm[7:6] != 2'b11) begin
                    wleft = nwords(op, mrm); st_dir <= is_store(op, mrm); req_t = reqdly + 1;
                    if (no_busy(op, mrm)) busy <= 1'b1;      // busy while its words move
                  end else exec_left = exec_t + 1;
                end
              end
            end
          end
          3'd2: begin
            if (wleft == 0 || st_dir) fail("00FAh write not asked for");
            else begin
              if (!acked) fail("operand word without PEACK#");
              $display("NPX RX %0d %04h", cnum, bus_wdata);
              if (op == 8'hD9 && mrm[5:3] == 3'd5) cw = bus_wdata;     // FLDCW
              acked <= 1'b0; widx++; wleft--;
              if (wleft == 0) exec_left = no_busy(op, mrm) ? 1 : exec_t + 1;
              else req_t = reqdly + 1;
            end
          end
          default: fail("write to a reserved port");
        endcase
      end
      if (done_now && io_npx && bus_kind == 3'd3 && bus_addr[2:0] == 3'd2) begin
        if (sw_ax) begin sw_ax <= 1'b0; $display("NPX SWAX %0d %04h", cnum, status); end
        else if (wleft == 0 || !st_dir) fail("00FAh read not asked for");
        else begin
          if (!acked) fail("operand word without PEACK#");
          $display("NPX TX %0d %04h", cnum, rdata);
          acked <= 1'b0; widx++; wleft--;
          // BUSY stays active until the last store word has been read
          if (wleft == 0) begin if (early == 0) exec_left = 1; end
          else req_t = reqdly + 1;
        end
      end
      if (early != 0 && wleft == 1 && st_dir && bus_valid && bus_phase == 2'd1 && bus_kind == 3'd3 &&
          io_npx && bus_addr[2:0] == 3'd2) early_left = early;
      else if (early_left > 0) begin
        early_left--;
        if (early_left == 0) begin busy <= 1'b0; $display("NPX BUSYOFF %0d", cnum); end
      end
      if (req_t > 0) begin
        req_t--;
        if (req_t == 0) pereq <= 1'b1;
      end
      // an unmasked error: ERROR# a clock before BUSY# goes inactive (HWR 6-3)
      if (exec_left > 0) begin
        exec_left--;
        if (exec_left == 1 && err_at != 0 && ncmd == err_at && !err) begin
          err <= 1'b1; status = status | 16'h0081;
          $display("NPX ERROR %0d", cnum);
        end
        if (exec_left == 0) begin
          busy <= 1'b0;
          $display("NPX BUSYOFF %0d", cnum);
        end
      end
    end
  end

  final begin
    if (present != 0)
      $display("NPXST busy %0d err %0d pereq %0d cmds %0d errors %0d cw %04h sw %04h", busy, err, pereq, ncmd, nerr, cw, status);
  end
endmodule

`default_nettype wire
