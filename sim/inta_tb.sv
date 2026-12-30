// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (c) 2026 rtzor (Palimbit)
//
// Interrupt acknowledge and halt bench. Real mode, IF = 1, a run of NOPs;
// INTR rises and an interrupt controller model answers each INTA cycle
// with one wait state (two Tc, HWR 3-22). The handler is a HLT, and the
// memory model never answers READY in a halt or shutdown cycle.
// Checks (HWR 3-21..3-23; DS 2-92, 2-93 Figure 30):
// - two INTA cycles, inta_cycle_o 0 then 1, the vector taken with the second;
// - LOCK at the Ts of both cycles, from the B-2 stepping on (C-2 information
//   p.4; DS 2-93 note 4; AMD 1-101); none in the first push;
// - HOLD raised at any clock from the first INTA cycle on is granted only
//   after the first push (C-2 information p.4: the second cycle is locked to
//   it);
// - no bus cycle from the first INTA Ts to the end of the sequence;
// - three idle clocks between the two cycles (Ts of the second cycle four
//   clocks after the end of the first);
// - five idle clocks after the second cycle before the first push;
// - the frame and the jump through vector 08h; HALT without READY.
// Prints PASS or FAIL lines and a final RESULT.

`timescale 1ns/1ps
`default_nettype none

module inta_tb #(
  // the COMPACT_CPU parameter of the processor under test
  parameter int COMPACT_CPU = 0,
  // fabric clocks per processor clock
  parameter int CE_DIV = 4
);
  logic clk = 1'b0;
  always #5 clk = ~clk;
  logic [7:0] ce_count = 0;
  logic cpu_ce;
  always_ff @(posedge clk) ce_count <= (ce_count == CE_DIV - 1) ? 8'd0 : ce_count + 8'd1;
  assign cpu_ce = (ce_count == CE_DIV - 1);

  logic reset_n, run, test_load, intr, inta_ready, hlda;
  logic hold = 1'b0;
  logic [127:0] regs, stop_debug;
  logic [63:0] segments;
  logic [23:0] csbase, bus_addr;
  logic [15:0] ip, flags, bus_wdata, bus_rdata;
  logic halted, fault, retired, lock, shutdown, drain_ready, prot, timing_overrun;
  logic [31:0] retired_count;
  logic bus_valid, ready, inta_valid, inta_cycle, tdo, trace_frozen;
  logic [1:0] bus_phase, bus_be;
  logic [2:0] bus_kind;
  logic [6:0] trace_count;
  logic [7:0] fault_opcode;

  pcs286_palim286 #(.COMPACT_CPU(COMPACT_CPU)) dut (
    .clk_i(clk), .reset_n_i(reset_n), .cpu_ce_i(cpu_ce), .run_i(run),
    .test_load_i(test_load), .test_regs_i({16'd0, 16'd0, 16'd0, 16'h1000, 16'd0, 16'd0, 16'd0, 16'd0}),
    .test_segments_i(64'd0), .test_csbase_i(24'd0), .test_ip_i(16'h0100), .test_flags_i(16'h0202),
    .regs_o(regs), .segments_o(segments), .csbase_o(csbase), .ip_o(ip), .flags_o(flags),
    .halted_o(halted), .fault_o(fault), .retired_o(retired), .retired_count_o(retired_count),
    .bus_valid_o(bus_valid), .bus_phase_o(bus_phase), .bus_addr_o(bus_addr),
    .bus_wdata_o(bus_wdata), .bus_be_o(bus_be), .bus_kind_o(bus_kind),
    .ready_i(ready), .error_i(1'b0), .bus_rdata_i(bus_rdata),
    .tck_i(1'b0), .trst_n_i(1'b0), .capture_i(1'b0), .shift_i(1'b0), .update_i(1'b0),
    .tdi_i(1'b0), .tdo_o(tdo), .trace_frozen_o(trace_frozen), .trace_count_o(trace_count),
    .intr_i(intr), .nmi_i(1'b0), .intr_vector_i(inta_cycle ? 8'h08 : 8'hEE), .inta_ready_i(inta_ready),
    .inta_valid_o(inta_valid), .inta_cycle_o(inta_cycle),
    .lock_o(lock), .shutdown_o(shutdown), .drain_ready_o(drain_ready), .protected_o(prot),
    .fault_opcode_o(fault_opcode), .stop_debug_o(stop_debug), .timing_overrun_o(timing_overrun),
    .busy_n_i(1'b1), .error_n_i(1'b1), .pereq_i(1'b0), .peack_n_o(),
    .hold_i(hold), .hlda_o(hlda)
  );

  bit [7:0] mem [0:65535];
  // no READY for halt or shutdown
  assign ready = !(bus_valid && bus_kind >= 3'd5);
  always @(bus_valid or bus_phase or bus_kind or bus_addr) begin
    bus_rdata = 16'hFFFF;
    if (bus_valid && bus_phase == 2'd2 && (bus_kind == 3'd0 || bus_kind == 3'd1))
      bus_rdata = {mem[{bus_addr[15:1], 1'b1}], mem[{bus_addr[15:1], 1'b0}]};
  end
  // interrupt controller: READY in the second Tc of each INTA cycle
  logic ia_tc = 1'b0;
  always_ff @(posedge clk) if (cpu_ce) ia_tc <= inta_valid && !inta_ready;
  assign inta_ready = inta_valid && ia_tc;

  task automatic wait_ce();
    do @(posedge clk); while (!cpu_ce);
  endtask

  int fails = 0;
  task automatic check(input bit ok, input string what);
    $display("%s %s", ok ? "PASS" : "FAIL", what);
    if (!ok) fails++;
  endtask

  // HOLD raised h clocks after the first INTA Ts and kept for 4 clocks of
  // HLDA: the data cycles started before HLDA, counted from that Ts
  task automatic hold_run(input int h, output int pushes, output bit done);
    int t0, left;
    pushes = 0; done = 0; t0 = -1; left = 4;
    reset_n <= 1'b0; run <= 1'b0; intr <= 1'b0; hold <= 1'b0;
    repeat (4) wait_ce();
    reset_n <= 1'b1; wait_ce();
    test_load <= 1'b1; wait_ce();
    test_load <= 1'b0; run <= 1'b1;
    for (int t = 0; t < 400 && !halted; t++) begin
      wait_ce();
      if (t == 30) intr <= 1'b1;
      if (inta_valid && inta_cycle) intr <= 1'b0;
      if (t0 < 0 && lock && !bus_valid) t0 = t;
      if (t0 >= 0 && t == t0 + h) hold <= 1'b1;
      if (hlda) begin left--; if (left == 0) hold <= 1'b0; end
      if (t0 >= 0 && left == 4 && bus_valid && bus_phase == 2'd1) pushes++;
    end
    done = halted && left <= 0;
  endtask

  initial begin
    int ce, n_inta, first_ts, end1, start2, end2, first_bus, bus_in_seq, lock_1, lock_2, lock_p, least, p;
    bit ok, held;
    logic [1:0] cyc_seen;
    for (int i = 0; i < 65536; i++) mem[i] = 8'h00;
    for (int i = 0; i < 64; i++) mem[16'h0100 + i] = 8'h90;   // NOP
    mem[16'h0140] = 8'hF4;                                     // HLT (not reached)
    mem[16'h0020] = 8'h00; mem[16'h0021] = 8'h02;              // vector 08h: 0000:0200
    mem[16'h0022] = 8'h00; mem[16'h0023] = 8'h00;
    mem[16'h0200] = 8'hF4;                                     // handler: HLT
    reset_n = 1'b0; run = 1'b0; test_load = 1'b0; intr = 1'b0;
    repeat (4) wait_ce();
    reset_n <= 1'b1;
    wait_ce();
    test_load <= 1'b1;
    wait_ce();
    test_load <= 1'b0; run <= 1'b1;
    n_inta = 0; first_ts = -1; end1 = -1; start2 = -1; end2 = -1; first_bus = -1;
    bus_in_seq = 0; lock_1 = 0; lock_2 = 0; lock_p = 0; cyc_seen = 2'b00;
    for (ce = 0; ce < 400; ce++) begin
      wait_ce();
      if (ce == 30) intr <= 1'b1;
      if (bus_valid && bus_phase == 2'd2 && ready && bus_kind == 3'd2) begin
        if (bus_be[0]) mem[{bus_addr[15:1], 1'b0}] = bus_wdata[7:0];
        if (bus_be[1]) mem[{bus_addr[15:1], 1'b1}] = bus_wdata[15:8];
      end
      // the Ts of an INTA cycle is the clock before inta_valid_o rises
      if (lock && !bus_valid) begin
        if (first_ts < 0) first_ts = ce;
        if (n_inta == 0) lock_1++; else lock_2++;
      end
      if (lock && bus_valid && end2 >= 0) lock_p++;
      if (inta_valid && n_inta == 1 && start2 < 0) start2 = ce;
      if (inta_valid && inta_ready) begin
        n_inta++;
        cyc_seen[n_inta == 1 ? 0 : 1] = inta_cycle;
        if (n_inta == 1) end1 = ce;
        else begin end2 = ce; intr <= 1'b0; end
      end
      if (first_ts >= 0 && end2 < 0 && bus_valid) bus_in_seq++;
      if (end2 >= 0 && first_bus < 0 && bus_valid && bus_phase == 2'd1) begin
        first_bus = ce;
        check(bus_kind == 3'd2 && bus_addr == 24'h000FFE, "first cycle after INTA: push of FLAGS at SS:0FFE");
      end
      if (halted || shutdown) break;
    end
    check(n_inta == 2, $sformatf("two INTA cycles (%0d)", n_inta));
    check(cyc_seen == 2'b10, $sformatf("inta_cycle_o 0 then 1 (%b)", cyc_seen));
    check(lock_1 == 1 && lock_2 == 1 && lock_p == 0,
          $sformatf("LOCK at the Ts of each INTA cycle (%0d, %0d), none in the pushes (%0d)", lock_1, lock_2, lock_p));
    check(bus_in_seq == 0, $sformatf("no bus cycle during the acknowledge (%0d)", bus_in_seq));
    check(start2 - end1 == 5, $sformatf("three idle clocks between the cycles (Tc of the second %0d after)", start2 - end1));
    check(first_bus - end2 == 6, $sformatf("five idle clocks after the second cycle (Ts %0d after)", first_bus - end2));
    repeat (4) wait_ce();
    check(halted && !shutdown && !bus_valid, "HALT cycle ends without READY");
    check(ip == 16'h0201 && segments[31:16] == 16'h0000, $sformatf("IP %h CS %h after the handler HLT", ip, segments[31:16]));
    check(regs[79:64] == 16'h0FFA, $sformatf("SP %h", regs[79:64]));
    check({mem[16'h0FFF], mem[16'h0FFE]} == 16'h0202 && {mem[16'h0FFB], mem[16'h0FFA]} >= 16'h0100
          && {mem[16'h0FFB], mem[16'h0FFA]} < 16'h0140, "frame: FLAGS, CS, IP of the interrupted NOP run");
    check(!flags[9], "IF cleared");
    least = 1000; held = 1;
    for (int h = 0; h < 24; h++) begin
      hold_run(h, p, ok);
      if (p < least) least = p;
      held &= ok;
    end
    check(held && least == 1, $sformatf("HOLD during the acknowledge: granted after %0d push", least));
    $display("RESULT %s", fails == 0 ? "PASS" : "FAIL");
    $finish;
  end
endmodule

`default_nettype wire
