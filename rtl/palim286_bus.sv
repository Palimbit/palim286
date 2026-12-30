// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (c) 2026 rtzor (Palimbit)
//
// 80286 bus unit and 6-byte prefetch queue.
//
// Bus cycle: Ts then Tc, Tc repeated while READY is not active; the next
// cycle's Ts may follow Tc directly (HWR 3-24). A halt or shutdown cycle
// is Ts and one Tc: READY is not required to end it (HWR 3-23; DS 2-93).
// A word at an odd address is two byte cycles, low byte first. One write
// may be posted: the execution unit continues once the write is accepted.
// Data requests have priority over prefetch; a started prefetch is not
// aborted. Prefetch runs while at least two queue bytes are free, counting
// the bytes of a fetch in progress; a word per fetch, one byte when the
// fetch address is odd (HWR 3-37..3-39).
//
// Processor extension data channel (HWR 3-25, 3-26, 6-4..6-6; DS 3-64,
// 3-93): a memory ESC sets the operand base, offset, limit and direction.
// Each PEREQ then moves one word: a memory read and an I/O write to 00FAh
// (load), or an I/O read of 00FAh and a memory write (store); an odd memory
// word is two byte cycles. PEACK is active in the first bus operation. The
// transfer is indivisible and locked, every cycle but the last. A new
// transfer has priority over EU data and prefetch, below the cycle of a
// locked run and the second half of a split word. Each word is checked
// against the limit before it moves; a word past it ends the channel and
// signals the processor extension segment overrun (interrupt 9). BUSY may
// end when the processor extension has given its last word, before that word
// is in memory: the next memory ESC can then set up the channel while the
// second operation is still to start, so the address and the direction of a
// word are taken when its transfer starts.
//
// Hold (HWR 3-18, 3-24, 3-61..3-65; DS 3-91, 3-92): HOLD is sampled at each
// processor clock and granted where a cycle could start: above PEREQ, EU
// data and prefetch, below the next cycle of a locked run, the second half
// of a split word, the second operation of a data channel transfer and an
// interrupt acknowledge. The grant is one Ti, then Th with HLDA active; no
// cycle starts in either. The other units keep running. HLDA falls one
// clock after HOLD is sampled low and a cycle may start one clock later.
//
// Internal reset (HWR 3-67; DS 3-65): the first fetch starts at least 19
// processor clocks (38 CLK) after RESET falls. Whole clocks are counted,
// whatever the phase of ce when rst falls. A flush ends it.

`default_nettype none
`timescale 1ns/1ps

module palim286_bus #(
  // 1: the area-reduced implementation; same behaviour clock by clock
  parameter bit COMPACT = 1'b0
) (
  input  wire         clk, ce, rst,
  // execution unit requests: 1 memory read, 2 memory write, 3 I/O read,
  // 4 I/O write, 5 halt, 6 shutdown
  input  wire         eu_req,
  input  wire  [2:0]  eu_kind,
  input  wire  [23:0] eu_addr,
  input  wire         eu_word, eu_lock, eu_lockx,
  input  wire         eu_fwd,         // write the data of the read now ending
  input  wire  [15:0] eu_wdata,
  output logic        eu_ack,
  output logic        rd_done,
  output logic [15:0] rd_data,
  output logic        busy,          // a cycle is running or a request is held
  output logic        split_first,   // the first half of a split word is running
  // control transfer: flush the queue and fetch from base + ip
  input  wire         jmp,
  input  wire  [15:0] jmp_ip,
  input  wire  [23:0] jmp_base,
  input  wire         pf_inhibit, pf_stop,
  // queue to the instruction unit
  output logic [47:0] q,
  output logic [2:0]  qcount,
  input  wire         take,
  // data channel: set by a memory ESC; base, offset, limit, expand-down,
  // direction (1: processor extension to memory)
  input  wire         dc_init,
  input  wire  [23:0] dc_base_i,
  input  wire  [15:0] dc_off_i, dc_lim_i,
  input  wire         dc_ed_i, dc_wr_i,
  input  wire         dc_hold,       // interrupt acknowledge: no transfer starts
  input  wire         eu_run,        // an instruction is running (its locked run)
  output logic        dc_ovr,        // a word past the limit: interrupt 9
  input  wire         pereq,
  output logic        peack,
  // bus hold
  input  wire         hold,
  output logic        hlda,
  output logic        hold_own,      // the bus is held or the Ti of a grant runs
  output logic        rs_busy,       // the internal reset runs
  // pins
  output logic        bus_valid,
  output logic [1:0]  bus_phase,
  output logic [23:0] bus_addr,
  output logic [15:0] bus_wdata,
  output logic [1:0]  bus_be,
  output logic [2:0]  bus_kind,
  output logic        bus_lock,
  input  wire         ready,
  input  wire  [15:0] rdata
);
  localparam logic [1:0] TI = 2'd0, TS = 2'd1, TC = 2'd2, TH = 2'd3;
  localparam logic [2:0] K_CODE = 3'd0;

  logic [1:0]  ph;
  logic [2:0]  c_kind;
  logic [23:0] c_addr;
  logic [1:0]  c_be;
  logic [15:0] c_wdata;
  logic        c_lock, c_lockb, c_split, c_second, c_epoch;
  logic        c_dc;                 // the cycle belongs to the data channel
  logic [7:0]  lo_byte;

  // data channel
  logic        dc_on, dc_wr, dc_ed, dc_wrap;
  logic [23:0] dc_base;
  logic [15:0] dc_off, dc_lim;
  logic [1:0]  dc_ph;                // 1: first operation running, 2: second
  logic [23:0] dc_waddr;             // the word being moved: memory address
  logic        dc_wwr;               // and direction

  // hold
  logic        hold_q;               // HOLD as sampled at the last clock
  logic        h_ti;                 // this Ti is the one before Th
  logic        lk_run;               // the last data cycle is locked to the next one

  logic [4:0]  rs_cnt;               // clocks left of the internal reset
  assign rs_busy = rs_cnt != 5'd0;

  logic [15:0] f_ip;                 // next code byte to fetch
  logic        f_end;                // the last fetch reached offset FFFFh
  logic [23:0] f_base;
  logic        epoch;

  logic [7:0]  qb [0:5];

  // ------------------------------------------------------------ decisions
  logic done_now, at_free, free_next, second_next, cyc, h_stop;
  assign cyc         = ph == TS || ph == TC;
  assign done_now    = (ph == TC) && (ready || c_kind >= 3'd5);
  assign second_next = done_now && c_split && !c_second;
  assign at_free     = (ph == TI) || (done_now && !second_next);
  // HOLD is granted here: no cycle starts. Once in the Ti of the grant only
  // the end of HOLD stops it.
  assign h_stop      = hold_q && at_free &&
                       (h_ti || !((lk_run && eu_run) || dc_ph == 2'd1 || dc_hold));
  assign free_next   = at_free && !h_stop;
  assign hlda        = ph == TH;
  assign hold_own    = ph == TH || (h_ti && hold_q);

  logic [2:0] inflight;
  assign inflight = (cyc && c_kind == K_CODE && c_epoch == epoch) ? (c_be == 2'd3 ? 3'd2 : 3'd1) : 3'd0;

  logic        r_valid;              // request to start: held one first
  logic [2:0]  r_kind;
  logic [23:0] r_addr;
  logic        r_word, r_lock, r_lockx, r_fwd;
  logic [15:0] r_wdata, rd_now, fwd_val;
  // read data of the cycle ending now, or the last one
  always_comb begin
    if (c_split) rd_now = {rdata[7:0], lo_byte};
    else if (c_be == 2'd3) rd_now = rdata;
    else if (c_be == 2'd2) rd_now = {8'h00, rdata[15:8]};
    else rd_now = {8'h00, rdata[7:0]};
    fwd_val = (done_now && !c_dc && (c_kind == 3'd1 || c_kind == 3'd3) && (!c_split || c_second)) ? rd_now : rd_data;
  end

  // the data channel at the point where the bus can start a cycle: the
  // second operation of a transfer follows the first at once; a new
  // transfer waits for the next cycle of a locked run and for an interrupt
  // acknowledge. The word at the offset must lie within the limit (above it
  // for expand-down), and the offset must not have passed FFFFh.
  logic dc_bad, dc_req, dc_go, dc_next, dc_take, dc_at;
  assign dc_at   = free_next && !second_next;
  assign dc_bad  = dc_wrap || (dc_ed ? (dc_off <= dc_lim || dc_off == 16'hFFFF) : dc_off >= dc_lim);
  assign dc_req  = dc_on && pereq && dc_ph != 2'd1 && !dc_hold && !(c_lock && eu_run);
  assign dc_next = dc_at && dc_ph == 2'd1;
  assign dc_go   = dc_at && dc_req && !dc_bad;
  assign dc_take = dc_next || dc_go;
  assign dc_ovr  = ce && dc_at && dc_req && dc_bad;
  assign peack   = cyc && c_dc && dc_ph == 2'd1 && !c_second;
  logic [23:0] dc_addr;
  assign dc_addr = dc_base + {8'd0, dc_off};
  always_comb begin
    r_valid = eu_req; r_kind = eu_kind; r_addr = eu_addr; r_word = eu_word;
    r_lock = eu_lock; r_lockx = eu_lockx; r_wdata = eu_fwd ? fwd_val : eu_wdata; r_fwd = eu_fwd;
  end

  logic [15:0] nf_ip;
  logic [23:0] nf_base;
  assign nf_ip   = jmp ? jmp_ip : f_ip;
  assign nf_base = jmp ? jmp_base : f_base;

  logic start_eu, start_pf;
  assign start_eu = free_next && r_valid && !dc_take;
  assign start_pf = free_next && !r_valid && !dc_take &&
                    (jmp || (!rs_busy && !pf_stop && !pf_inhibit && !f_end && ({1'b0, qcount} + {1'b0, inflight} <= 4'd4)));

  assign eu_ack = eu_req && free_next && !second_next && !dc_take;
  assign busy = cyc;
  assign split_first = cyc && c_split && !c_second && !c_dc;

  // ------------------------------------------------------------ registers
  always_ff @(posedge clk) begin
    if (rst) begin
      ph <= TI; rd_done <= 1'b0; qcount <= 3'd0;
      f_ip <= 16'hFFF0; f_base <= 24'hFF0000; epoch <= 1'b0; f_end <= 1'b0;
      c_kind <= 3'd7; c_split <= 1'b0; c_second <= 1'b0; c_lock <= 1'b0; c_lockb <= 1'b0;
      c_epoch <= 1'b0; c_be <= 2'd0; c_addr <= 24'd0; c_wdata <= 16'd0;
      rd_data <= 16'd0; lo_byte <= 8'd0;
      for (int i = 0; i < 6; i++) qb[i] <= 8'h00;
      c_dc <= 1'b0; dc_on <= 1'b0; dc_ph <= 2'd0; dc_wr <= 1'b0; dc_ed <= 1'b0; dc_wrap <= 1'b0;
      dc_base <= 24'd0; dc_off <= 16'd0; dc_lim <= 16'd0; dc_waddr <= 24'd0; dc_wwr <= 1'b0;
      hold_q <= 1'b0; h_ti <= 1'b0; lk_run <= 1'b0; rs_cnt <= 5'd19;
    end else if (ce) begin
      rd_done <= 1'b0;
      if (jmp) rs_cnt <= 5'd0;
      else if (rs_busy) rs_cnt <= rs_cnt - 5'd1;

      // hold; the locked run ends with its last cycle, a jump or the
      // instruction
      hold_q <= hold;
      h_ti <= h_stop && !h_ti;
      if (start_eu) lk_run <= r_lock;
      else if (jmp || !eu_run) lk_run <= 1'b0;

      // the offset steps when the transfer of a word starts
      if (dc_go) begin
        dc_waddr <= dc_addr; dc_wwr <= dc_wr;
        dc_off <= dc_off + 16'd2;
        if (dc_off[15:1] == 15'h7FFF) dc_wrap <= 1'b1;
      end
      // data channel: set up by a memory ESC; ended by a word past the limit
      if (dc_init) begin
        dc_on <= 1'b1; dc_base <= dc_base_i; dc_off <= dc_off_i; dc_lim <= dc_lim_i;
        dc_ed <= dc_ed_i; dc_wr <= dc_wr_i; dc_wrap <= 1'b0;
      end else if (dc_ovr) dc_on <= 1'b0;
      if (dc_go) dc_ph <= 2'd1;
      else if (dc_next) dc_ph <= 2'd2;
      else if (dc_ph == 2'd2 && dc_at) dc_ph <= 2'd0;

      // queue: take, then append, then flush
      begin
        logic [7:0] t [0:5];
        logic [3:0] n;
        for (int i = 0; i < 6; i++) t[i] = qb[i];
        n = {1'b0, qcount};
        if (take) begin
          for (int i = 0; i < 5; i++) t[i] = t[i + 1];
          n = n - 4'd1;
        end
        if (done_now && c_kind == K_CODE && c_epoch == epoch && !jmp) begin
          if (c_be == 2'd3) begin
            t[n[2:0]] = rdata[7:0];
            t[n[2:0] + 3'd1] = rdata[15:8];
            n = n + 4'd2;
          end else begin
            t[n[2:0]] = c_addr[0] ? rdata[15:8] : rdata[7:0];
            n = n + 4'd1;
          end
        end
        if (jmp) n = 4'd0;
        for (int i = 0; i < 6; i++) qb[i] <= t[i];
        qcount <= n[2:0];
      end
      if (jmp) begin
        epoch <= ~epoch;
        f_ip <= jmp_ip;
        f_base <= jmp_base;
        f_end <= 1'b0;
      end

      // data of a finished cycle
      if (done_now && c_kind != K_CODE) begin
        if (c_split && !c_second) lo_byte <= rdata[15:8];
        else if (!c_dc && (c_kind == 3'd1 || c_kind == 3'd3)) begin
          rd_done <= 1'b1;
          rd_data <= rd_now;
        end
      end

      // bus state
      case (ph)
        TS: ph <= TC;
        TC: if (done_now) ph <= TI;
        TI: if (h_stop && h_ti) ph <= TH;
        TH: if (!hold_q) ph <= TI;
        default: ;
      endcase
      if (second_next) begin
        ph <= TS;
        c_second <= 1'b1;
        c_addr <= c_addr + 24'd1;
        c_be <= 2'd1;
        c_lock <= c_lockb;
        c_wdata <= {c_wdata[7:0], c_wdata[7:0]};
      end else if (dc_take) begin
        // the memory word, or the word through port 00FAh
        logic mem_op, wr;
        logic [23:0] ma;
        wr = dc_go ? dc_wr : dc_wwr;
        ma = dc_go ? dc_addr : dc_waddr;
        mem_op = dc_go ^ wr;
        ph <= TS;
        c_dc <= 1'b1;
        c_second <= 1'b0;
        c_kind <= dc_go ? (wr ? 3'd3 : 3'd1) : (wr ? 3'd2 : 3'd4);
        c_addr <= mem_op ? ma : 24'h0000FA;
        c_split <= mem_op && ma[0];
        c_be <= (mem_op && ma[0]) ? 2'd2 : 2'd3;
        // the second operation writes the word the first one has just read
        c_wdata <= (mem_op && ma[0]) ? {rd_now[7:0], rd_now[15:8]} : rd_now;
        // locked to the next cycle, all but the last of the transfer
        c_lock <= dc_go || (mem_op && ma[0]);
        c_lockb <= dc_go;
      end else if (start_eu) begin
        ph <= TS;
        c_dc <= 1'b0;
        c_kind <= r_kind;
        c_addr <= (r_kind >= 3'd5) ? {22'd0, r_kind == 3'd5, 1'b0} : r_addr;
        c_split <= r_word && r_addr[0] && r_kind <= 3'd4;
        c_second <= 1'b0;
        // LOCK of the first half; the second half of a split word keeps it
        // only for a request that is not the last one
        c_lock <= r_lock || (r_lockx && r_word && r_addr[0] && r_kind <= 3'd4);
        c_lockb <= r_lock;
        c_be <= (r_kind >= 3'd5) ? 2'd3 : (r_word ? (r_addr[0] ? 2'd2 : 2'd3) : (r_addr[0] ? 2'd2 : 2'd1));
        c_wdata <= r_word ? (r_addr[0] ? {r_wdata[7:0], r_wdata[15:8]} : r_wdata)
                          : {r_wdata[7:0], r_wdata[7:0]};
      end else if (start_pf) begin
        ph <= TS;
        c_dc <= 1'b0;
        c_kind <= K_CODE;
        c_addr <= nf_base + {8'd0, nf_ip};
        c_split <= 1'b0;
        c_second <= 1'b0;
        c_lock <= 1'b0;
        c_epoch <= jmp ? ~epoch : epoch;
        c_be <= nf_ip[0] ? 2'd2 : 2'd3;
        f_ip <= nf_ip + (nf_ip[0] ? 16'd1 : 16'd2);
        f_base <= nf_base;
        f_end <= nf_ip >= 16'hFFFE;         // no fetch past the segment end
      end
    end
  end

  always_comb begin
    for (int i = 0; i < 6; i++) q[i * 8 +: 8] = qb[i];
  end

  assign bus_valid = cyc;
  assign bus_phase = ph;
  assign bus_addr  = c_addr;
  assign bus_wdata = c_wdata;
  assign bus_be    = c_be;
  assign bus_kind  = c_kind;
  assign bus_lock  = c_lock && ph == TS;
endmodule

`default_nettype wire
