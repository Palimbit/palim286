// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (c) 2026 rtzor (Palimbit)
//
// Processor extension bench: the protected mode bench's memory and start-up
// (sim/pm_tb.sv) with the 80287 port model (sim/npx287_model.sv) on
// 00F8h-00FFh and its BUSY#, ERROR#, PEREQ and PEACK# pins, an interrupt
// controller answering INTA with +intr_vec=H from +intr_at=N (processor
// clocks) until the acknowledge, and NMI at +nmi_at=N. Prints every bus
// cycle as it ends: "BUS clock kind address be data peack lock", where peack
// and lock are the pins at its Ts; "INTA clock" for each acknowledge cycle;
// "RETIRE clock" with +trace.
//
// Plusargs of pm_tb (+image, +regs, +segs, +ip, +flags, +dump, +dumpn,
// +timeout) and of the model (+npx...). +memw=N and +iow=N add wait states
// to the memory and I/O cycles.

`timescale 1ns/1ps
`default_nettype none

module npx_tb #(
  // the COMPACT_CPU parameter of the processor under test
  parameter int COMPACT_CPU = 0,
  // fabric clocks per processor clock
  parameter int CE_DIV = 2
);
  logic clk = 1'b0;
  always #5 clk = ~clk;
  logic [7:0] ce_count = 0;
  logic cpu_ce;
  always_ff @(posedge clk) ce_count <= (ce_count == CE_DIV - 1) ? 8'd0 : ce_count + 8'd1;
  assign cpu_ce = (ce_count == CE_DIV - 1);

  logic reset_n, run, test_load;
  logic [127:0] test_regs;
  logic [63:0] test_segments;
  logic [23:0] test_csbase;
  logic [15:0] test_ip, test_flags;
  logic [127:0] regs, stop_debug;
  logic [63:0] segments;
  logic [23:0] csbase, bus_addr;
  logic [15:0] ip, flags, bus_wdata, bus_rdata, mem_rdata, npx_rdata;
  logic halted, fault, retired, lock, shutdown, drain_ready, prot, timing_overrun;
  logic [31:0] retired_count;
  logic bus_valid, ready, inta_valid, inta_cycle, tdo, trace_frozen;
  logic [1:0] bus_phase, bus_be;
  logic [2:0] bus_kind;
  logic [6:0] trace_count;
  logic [7:0] fault_opcode, intr_vec;
  logic busy_n, error_n, pereq, peack_n, npx_rsel, intr, nmi, inta_ready;
  logic [31:0] cnum;

  `include "hold_bench.svh"
  pcs286_palim286 #(.COMPACT_CPU(COMPACT_CPU)) dut (
    .clk_i(clk), .reset_n_i(reset_n), .cpu_ce_i(cpu_ce), .run_i(run),
    .test_load_i(test_load), .test_regs_i(test_regs), .test_segments_i(test_segments),
    .test_csbase_i(test_csbase), .test_ip_i(test_ip), .test_flags_i(test_flags),
    .regs_o(regs), .segments_o(segments), .csbase_o(csbase), .ip_o(ip), .flags_o(flags),
    .halted_o(halted), .fault_o(fault), .retired_o(retired), .retired_count_o(retired_count),
    .bus_valid_o(bus_valid), .bus_phase_o(bus_phase), .bus_addr_o(bus_addr),
    .bus_wdata_o(bus_wdata), .bus_be_o(bus_be), .bus_kind_o(bus_kind),
    .ready_i(ready), .error_i(1'b0), .bus_rdata_i(bus_rdata),
    .tck_i(1'b0), .trst_n_i(1'b0), .capture_i(1'b0), .shift_i(1'b0), .update_i(1'b0),
    .tdi_i(1'b0), .tdo_o(tdo), .trace_frozen_o(trace_frozen), .trace_count_o(trace_count),
    .intr_i(intr), .nmi_i(nmi), .intr_vector_i(intr_vec), .inta_ready_i(inta_ready),
    .inta_valid_o(inta_valid), .inta_cycle_o(inta_cycle),
    .lock_o(lock), .shutdown_o(shutdown), .drain_ready_o(drain_ready), .protected_o(prot),
    .fault_opcode_o(fault_opcode), .stop_debug_o(stop_debug), .timing_overrun_o(timing_overrun),
    .busy_n_i(busy_n), .error_n_i(error_n), .pereq_i(pereq), .peack_n_o(peack_n),
    .hold_i(hold), .hlda_o(hlda)
  );

  npx287_model npx (
    .clk(clk), .ce(cpu_ce), .rst(!reset_n), .cnum(cnum),
    .bus_valid(bus_valid), .bus_phase(bus_phase), .bus_kind(bus_kind), .bus_addr(bus_addr),
    .bus_wdata(bus_wdata), .ready(ready), .rsel(npx_rsel), .rdata(npx_rdata),
    .peack_n(peack_n), .busy_n(busy_n), .error_n(error_n), .pereq(pereq)
  );

  bit [7:0] mem [0:(1 << 21) - 1];
  int memw, iow, wcnt = 0;
  initial begin
    if (!$value$plusargs("memw=%d", memw)) memw = 0;
    if (!$value$plusargs("iow=%d", iow)) iow = 0;
  end
  assign ready = hold_ready && wcnt >= ((bus_kind == 3'd3 || bus_kind == 3'd4) ? iow : memw);
  always_ff @(posedge clk) if (cpu_ce) wcnt <= (bus_valid && bus_phase == 2'd2 && !ready) ? wcnt + 1 : 0;
  always @(bus_valid or bus_phase or bus_kind or bus_addr) begin
    mem_rdata = 16'hFFFF;
    if (bus_valid && bus_phase == 2'd2 && (bus_kind == 3'd0 || bus_kind == 3'd1))
      mem_rdata = {mem[{bus_addr[20:1], 1'b1}], mem[{bus_addr[20:1], 1'b0}]};
  end
  assign bus_rdata = npx_rsel ? npx_rdata : mem_rdata;
  assign inta_ready = inta_valid;

  task automatic wait_ce();
    do @(posedge clk); while (!cpu_ce);
  endtask

  // pins at the Ts of the cycle
  logic ts_peack, ts_lock;
  always_ff @(posedge clk) if (cpu_ce && bus_valid && bus_phase == 2'd1) begin
    ts_peack <= !peack_n; ts_lock <= lock;
  end

  initial begin
    string path, arg;
    int ce, timeout, dump, dumpn, trace, intr_at, nmi_at;
    logic [15:0] r0, r1, r2, r3, r4, r5, r6, r7, s0, s1, s2, s3, ip0, fl0;
    if (!$value$plusargs("image=%s", path)) $fatal(1, "npx_tb: +image=FILE required");
    $readmemh(path, mem);
    if (!$value$plusargs("timeout=%d", timeout)) timeout = 20000;
    if (!$value$plusargs("dump=%h", dump)) dump = 0;
    if (!$value$plusargs("dumpn=%d", dumpn)) dumpn = 0;
    if (!$value$plusargs("intr_at=%d", intr_at)) intr_at = -1;
    if (!$value$plusargs("nmi_at=%d", nmi_at)) nmi_at = -1;
    if (!$value$plusargs("intr_vec=%h", intr_vec)) intr_vec = 8'h20;
    trace = $test$plusargs("trace");
    {r0, r1, r2, r3, r4, r5, r6, r7} = '0;
    {s0, s1, s2, s3} = '0;
    if ($value$plusargs("regs=%s", arg)) void'($sscanf(arg, "%h,%h,%h,%h,%h,%h,%h,%h", r0, r1, r2, r3, r4, r5, r6, r7));
    if ($value$plusargs("segs=%s", arg)) void'($sscanf(arg, "%h,%h,%h,%h", s0, s1, s2, s3));
    if (!$value$plusargs("ip=%h", ip0)) ip0 = 16'd0;
    if (!$value$plusargs("flags=%h", fl0)) fl0 = 16'h0002;
    reset_n = 1'b0; run = 1'b0; test_load = 1'b0; intr = 1'b0; nmi = 1'b0; cnum = 0;
    test_regs = '0; test_segments = '0; test_csbase = '0; test_ip = '0; test_flags = 16'h0002;
    repeat (4) wait_ce();
    reset_n <= 1'b1;
    wait_ce();
    test_regs <= {r7, r6, r5, r4, r3, r2, r1, r0};
    test_segments <= {s3, s2, s1, s0};
    test_csbase <= {4'h0, s1, 4'h0};
    test_ip <= ip0; test_flags <= fl0; test_load <= 1'b1;
    wait_ce();
    test_load <= 1'b0; run <= 1'b1;
    for (ce = 0; ce < timeout; ce++) begin
      cnum <= ce;
      wait_ce();
      if (ce == intr_at) intr <= 1'b1;
      if (ce == nmi_at) nmi <= 1'b1;
      if (inta_valid && inta_cycle) intr <= 1'b0;
      if (inta_valid) $display("INTA %0d %0d", ce, inta_cycle);
      if (bus_valid && bus_phase == 2'd2 && ready) begin
        $display("BUS %0d %0d %06h %0d %04h %0d %0d", ce, bus_kind, bus_addr, bus_be,
                 (bus_kind == 3'd2 || bus_kind == 3'd4) ? bus_wdata : bus_rdata, ts_peack, ts_lock);
        if (bus_kind == 3'd2) begin
          if (bus_be[0]) mem[{bus_addr[20:1], 1'b0}] = bus_wdata[7:0];
          if (bus_be[1]) mem[{bus_addr[20:1], 1'b1}] = bus_wdata[15:8];
        end
      end
      if (trace && retired) $display("RETIRE %0d", ce);
      if (halted || shutdown) begin
        // a halted CPU still serves the data channel: let it finish
        if (busy_n && !pereq && !bus_valid) break;
      end
    end
    $display("END %s %0d", halted ? "halted" : shutdown ? "shutdown" : "timeout", ce);
    $display("REGS %h", regs);
    $display("SEGS %h", segments);
    $display("IP %h FLAGS %h PE %0d", ip, flags, prot);
    for (int i = 0; i < dumpn; i++) $display("MEM %05h %02h", dump + i, mem[dump + i]);
    $finish;
  end
endmodule

`default_nettype wire
