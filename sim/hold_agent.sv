// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (c) 2026 rtzor (Palimbit)
//
// HOLD source and bus hold checker for the benches (spec/bus.md, "Hold").
//
// Source: HOLD from hold_x (EXT = 1), or at random with +hold_seed=N: a gap
// of up to +hold_gap clocks (default 12), HOLD until HLDA and up to
// +hold_len clocks more (default 6), then HOLD low until HLDA has fallen.
// Without +hold_seed HOLD stays low. +hold_waits=N adds up to N random wait
// states to each bus cycle through ready_o.
//
// Checker, once per processor clock, from the pins and three internal
// levels (split: the first half of a split word runs; ia_pend: an interrupt
// acknowledge is requested or runs; flush: a jump):
// - HLDA with no bus cycle, no INTA cycle and no LOCK (invariant 1);
// - no Th between a cycle with LOCK and the next data cycle of the
//   instruction, from the first INTA cycle to the first cycle of the
//   interrupt, or between the halves of a split word, which follow each other
//   directly (invariant 2);
// - a sampled HOLD is granted at the first free point: one Ti, then Th, and
//   HLDA falls at the clock after HOLD is sampled low (H2-H4, H6);
// - HLDA within +hold_bound clocks (default 400; invariant 3).
// It counts the clocks from the sample of HOLD to HLDA and, with
// +hold_log=FILE, writes every data cycle (kind, address, byte enables,
// write data, LOCK, PEACK) for the comparison with a run without HOLD
// (invariant 5). fails counts the violations.

`timescale 1ns/1ps
`default_nettype none

module hold_agent #(parameter bit EXT = 1'b0) (
  input  wire         clk, ce, rst, run,
  input  wire         hold_x,
  output logic        hold,
  output logic        ready_o,
  input  wire         hlda, bus_valid,
  input  wire  [1:0]  bus_phase, bus_be,
  input  wire  [2:0]  bus_kind,
  input  wire  [23:0] bus_addr,
  input  wire  [15:0] bus_wdata,
  input  wire         lock, peack, ready, retired,
  input  wire         inta_valid, inta_ready, inta_cycle,
  input  wire         split, ia_pend, flush
);
  int seed, gap, len, bound, waits, logf;
  bit on;
  string path;
  initial begin
    on = $value$plusargs("hold_seed=%d", seed);
    if (!on) seed = 1;
    if (!$value$plusargs("hold_gap=%d", gap)) gap = 12;
    if (!$value$plusargs("hold_len=%d", len)) len = 6;
    if (!$value$plusargs("hold_bound=%d", bound)) bound = 400;
    if (!$value$plusargs("hold_waits=%d", waits)) waits = 0;
    logf = 0;
    if ($value$plusargs("hold_log=%s", path)) logf = $fopen(path, "w");
  end

  function automatic int rnd(input int n);       // 0..n
    return $unsigned($random(seed)) % (n + 1);
  endfunction

  // ---------------------------------------------------------------- source
  logic hr;
  int   cnt, wcnt;
  assign hold = EXT ? hold_x : hr;
  assign ready_o = wcnt == 0;
  always_ff @(posedge clk) begin
    if (rst || !run) begin hr <= 1'b0; cnt <= 0; wcnt <= 0; end
    else if (ce) begin
      if (on && !EXT) begin
        if (!hr && !hlda) begin
          if (cnt == 0) begin hr <= 1'b1; cnt <= rnd(len); end else cnt <= cnt - 1;
        end else if (hr && hlda) begin
          if (cnt == 0) begin hr <= 1'b0; cnt <= rnd(gap); end else cnt <= cnt - 1;
        end
      end
      if (bus_valid && bus_phase == 2'd1) wcnt <= waits == 0 ? 0 : rnd(waits);
      else if (wcnt != 0) wcnt <= wcnt - 1;
    end
  end

  // --------------------------------------------------------------- checker
  int fails = 0, grants = 0, lat_min = 1 << 30, lat_max = 0, free_max = 0, th_clocks = 0, th_retired = 0;
  int late;                  // clocks since HOLD was sampled, -1: none waiting
  bit chan;                  // the locked run is a data channel transfer
  bit hq, lk, mg, was_split, was_blk, was_hlda;
  bit x_th, x_ti, x_noth, x_ts;
  logic [23:0] pf_next;
  logic [2:0]  l_kind;
  logic [23:0] l_addr;
  logic [1:0]  l_be;
  logic        l_lock, l_peack;

  task automatic bad(input string s);
    fails++;
    if (fails <= 10) $display("HOLD_ERR %0t %s", $time, s);
  endtask

  wire ts  = bus_valid && bus_phase == 2'd1;
  wire fin = bus_valid && bus_phase == 2'd2 && (ready || bus_kind >= 3'd5);
  always @(posedge clk) begin
    if (rst || !run) begin
      hq = 0; lk = 0; chan = 0; mg = 0; late = -1; was_split = 0; was_blk = 0; was_hlda = 0;
      x_th = 0; x_ti = 0; x_noth = 0; x_ts = 0; pf_next = 24'hFFFFFF;
    end else if (ce) begin
      bit can, blk;
      // the state that ends now, against what the last one allowed
      if (hlda && (bus_valid || inta_valid || lock)) bad("a cycle while HLDA is active");
      if (x_th && !hlda) bad("no Th where a grant is due");
      if (x_ti && (bus_valid || hlda || inta_valid || lock)) bad("no Ti before Th");
      if (x_noth && hlda) bad("HLDA where no grant is due");
      if (x_ts && !ts) bad("the second half of a split word does not follow the first");
      // the locked run
      if (retired && !chan) lk = 0;
      if (ts) begin
        if (bus_kind != 3'd0) begin
          lk = lock && bus_kind < 3'd5;
          chan = lk && (chan || peack);
        end
        else begin
          if (bus_addr != pf_next) lk = 0;
          pf_next = bus_addr + (bus_be == 2'd3 ? 24'd2 : 24'd1);
        end
      end
      if (lock && !bus_valid) lk = 1;
      if (hlda && lk) bad("Th inside a locked run");
      if (hlda && was_split) bad("Th inside a split word");
      if (ts) was_split = split;
      // what the next state must be
      blk = lk || ia_pend;
      can = hq && !hlda && !blk && (!bus_valid || (fin && !split)) && !inta_valid;
      x_th = 0; x_ti = 0; x_noth = 0;
      x_ts = fin && split;
      if (hlda) begin x_th = hq; x_noth = !hq; mg = 0; end
      else if (mg && hq) begin x_th = 1; mg = 0; end
      else if (can) begin x_ti = 1; mg = 1; end
      else begin x_noth = 1; mg = 0; end
      if (flush && !chan) lk = 0;         // the clock of the jump still belongs to the run
      // latency, from the clock that samples HOLD to the first Th
      if (blk || split) was_blk = 1;
      if (hlda) begin
        th_clocks++;
        if (retired) th_retired++;
        if (!was_hlda) grants++;
      end
      if (late >= 0) begin
        late++;
        if (hlda) begin
          if (late - 1 < lat_min) lat_min = late - 1;
          if (late - 1 > lat_max) lat_max = late - 1;
          if (!was_blk && late - 1 > free_max) free_max = late - 1;
          late = -1;
        end else if (late > bound) begin bad("HLDA does not come"); late = -1; end
      end else if (hold && !hq && !hlda) begin late = 0; was_blk = blk || split; end
      if (!hold) late = -1;
      hq = hold; was_hlda = hlda;
      // the data cycles
      if (ts) begin l_kind = bus_kind; l_addr = bus_addr; l_be = bus_be; l_lock = lock; l_peack = peack; end
      if (fin && bus_kind != 3'd0 && logf != 0)
        $fdisplay(logf, "%0d %06h %0d %04h %0d %0d", l_kind, l_addr, l_be,
                  (l_kind == 3'd2 || l_kind == 3'd4) ? bus_wdata & {{8{l_be[1]}}, {8{l_be[0]}}} : 16'd0, l_lock, l_peack);
    end
  end
  final begin
    if (on || EXT)
      $display("HOLD_SUMMARY fails=%0d grants=%0d latency_min=%0d latency_max=%0d unlocked_max=%0d th_clocks=%0d retired_in_th=%0d",
               fails, grants, lat_min, lat_max, free_max, th_clocks, th_retired);
    if (logf != 0) $fclose(logf);
  end
endmodule

`default_nettype wire
