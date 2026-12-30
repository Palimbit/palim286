// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (c) 2026 rtzor (Palimbit)
//
// NMI masking bench. Real mode, a run of NOPs; an NMI enters the handler
// at 0000:0300, which sets IF (STI) and runs NOPs. While it runs, a second
// NMI edge arrives and INTR rises; an interrupt controller model answers
// each INTA cycle with one wait state and returns vector 08h, whose handler
// at 0000:0200 is an IRET. PRM 9-3 (210498): after an NMI is accepted,
// further NMIs are masked until the next IRET; an INTR taken with IF = 1
// inside the NMI handler is serviced normally.
// Checks:
// - interrupt table reads in the order 0008h (NMI), 0020h (vector 08h),
//   0008h (the second NMI, after the IRET of the INTR handler);
// - two INTA cycles; the second NMI is not taken before that IRET;
// - final SP: the two NMI frames, the INTR frame popped by its IRET; the
//   second NMI frame holds an IP inside the first NMI handler.
// Prints PASS or FAIL lines and a final RESULT.

`timescale 1ns/1ps
`default_nettype none

module nmi_tb #(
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

  logic reset_n, run, test_load, intr, nmi, inta_ready;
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
    .test_segments_i(64'd0), .test_csbase_i(24'd0), .test_ip_i(16'h0100), .test_flags_i(16'h0002),
    .regs_o(regs), .segments_o(segments), .csbase_o(csbase), .ip_o(ip), .flags_o(flags),
    .halted_o(halted), .fault_o(fault), .retired_o(retired), .retired_count_o(retired_count),
    .bus_valid_o(bus_valid), .bus_phase_o(bus_phase), .bus_addr_o(bus_addr),
    .bus_wdata_o(bus_wdata), .bus_be_o(bus_be), .bus_kind_o(bus_kind),
    .ready_i(ready), .error_i(1'b0), .bus_rdata_i(bus_rdata),
    .tck_i(1'b0), .trst_n_i(1'b0), .capture_i(1'b0), .shift_i(1'b0), .update_i(1'b0),
    .tdi_i(1'b0), .tdo_o(tdo), .trace_frozen_o(trace_frozen), .trace_count_o(trace_count),
    .intr_i(intr), .nmi_i(nmi), .intr_vector_i(inta_cycle ? 8'h08 : 8'hEE), .inta_ready_i(inta_ready),
    .inta_valid_o(inta_valid), .inta_cycle_o(inta_cycle),
    .lock_o(lock), .shutdown_o(shutdown), .drain_ready_o(drain_ready), .protected_o(prot),
    .fault_opcode_o(fault_opcode), .stop_debug_o(stop_debug), .timing_overrun_o(timing_overrun),
    .busy_n_i(1'b1), .error_n_i(1'b1), .pereq_i(1'b0), .peack_n_o(),
    .hold_i(1'b0), .hlda_o()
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

  initial begin
    int ce, n_inta, n_vec, nmi2_at, in_handler;
    logic [15:0] vecs [0:3];
    for (int i = 0; i < 65536; i++) mem[i] = 8'h00;
    for (int i = 0; i < 64; i++) mem[16'h0100 + i] = 8'h90;   // NOP
    mem[16'h0140] = 8'hF4;                                     // HLT (not reached)
    mem[16'h0008] = 8'h00; mem[16'h0009] = 8'h03;              // vector 02h: 0000:0300
    mem[16'h000A] = 8'h00; mem[16'h000B] = 8'h00;
    mem[16'h0020] = 8'h00; mem[16'h0021] = 8'h02;              // vector 08h: 0000:0200
    mem[16'h0022] = 8'h00; mem[16'h0023] = 8'h00;
    mem[16'h0200] = 8'hCF;                                     // INTR handler: IRET
    mem[16'h0300] = 8'hFB;                                     // NMI handler: STI
    for (int i = 1; i < 48; i++) mem[16'h0300 + i] = 8'h90;   // NOP
    mem[16'h0330] = 8'hF4;                                     // HLT
    reset_n = 1'b0; run = 1'b0; test_load = 1'b0; intr = 1'b0; nmi = 1'b0;
    repeat (4) wait_ce();
    reset_n <= 1'b1;
    wait_ce();
    test_load <= 1'b1;
    wait_ce();
    test_load <= 1'b0; run <= 1'b1;
    n_inta = 0; n_vec = 0; nmi2_at = -1; in_handler = 0;
    for (int i = 0; i < 4; i++) vecs[i] = 16'hFFFF;
    for (ce = 0; ce < 600; ce++) begin
      wait_ce();
      // first NMI: a rising edge held for eight clocks
      if (ce == 20) nmi <= 1'b1;
      if (ce == 28) nmi <= 1'b0;
      if (bus_valid && bus_phase == 2'd2 && ready && bus_kind == 3'd2) begin
        if (bus_be[0]) mem[{bus_addr[15:1], 1'b0}] = bus_wdata[7:0];
        if (bus_be[1]) mem[{bus_addr[15:1], 1'b1}] = bus_wdata[15:8];
      end
      if (bus_valid && bus_phase == 2'd2 && ready && bus_kind == 3'd1
          && (bus_addr == 24'h000008 || bus_addr == 24'h000020)) begin
        if (n_vec < 4) vecs[n_vec] = bus_addr[15:0];
        n_vec++;
      end
      // the first code fetch of the NMI handler: second NMI edge, then INTR
      if (!in_handler && bus_valid && bus_phase == 2'd1 && bus_kind == 3'd0 && bus_addr == 24'h000300) begin
        in_handler = 1; nmi2_at = ce; nmi <= 1'b1;
      end
      if (nmi2_at >= 0 && ce == nmi2_at + 8) nmi <= 1'b0;
      if (nmi2_at >= 0 && ce == nmi2_at + 10) intr <= 1'b1;
      if (inta_valid && inta_ready) begin
        n_inta++;
        if (n_inta == 2) intr <= 1'b0;
      end
      if (halted || shutdown) break;
    end
    repeat (4) wait_ce();
    check(nmi2_at >= 0, "NMI handler entered");
    check(n_vec == 3, $sformatf("three interrupt table reads (%0d)", n_vec));
    check(vecs[0] == 16'h0008 && vecs[1] == 16'h0020 && vecs[2] == 16'h0008,
          $sformatf("order NMI, INTR 08h, NMI after IRET (%h %h %h)", vecs[0], vecs[1], vecs[2]));
    check(n_inta == 2, $sformatf("two INTA cycles (%0d)", n_inta));
    check(halted && !shutdown, "HLT reached in the NMI handler");
    check(regs[79:64] == 16'h0FF4, $sformatf("SP %h: two NMI frames, the INTR frame popped", regs[79:64]));
    check(ip == 16'h0331 && segments[31:16] == 16'h0000, $sformatf("IP %h CS %h after the handler HLT", ip, segments[31:16]));
    check({mem[16'h0FF5], mem[16'h0FF4]} >= 16'h0300 && {mem[16'h0FF5], mem[16'h0FF4]} < 16'h0330,
          $sformatf("second NMI frame: IP %h inside the first NMI handler", {mem[16'h0FF5], mem[16'h0FF4]}));
    $display("RESULT %s", fails == 0 ? "PASS" : "FAIL");
    $finish;
  end
endmodule

`default_nettype wire
