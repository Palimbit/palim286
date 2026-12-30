// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (c) 2026 rtzor (Palimbit)
//
// Clocks-per-instruction bench. Runs programs built by tools/sim/cpi.py and
// prints, for each program, the processor clock (cpu_ce_i pulse count) of
// every retired_o pulse. The tool turns the intervals into clocks per
// instruction and compares them with spec/clocks.json (PRM Appendix B).
//
// Input: +vectors=FILE in the record layout of tools/sst/sst_vectors.py with
// no cycles and no final state (registers, memory image with the program).
// Memory: zero wait states unless +waits=N (N extra Tc on every bus cycle).
// A program ends at halted_o or after +timeout=N processor clocks.

`timescale 1ns/1ps
`default_nettype none

module cpi_tb #(
  // the COMPACT_CPU parameter of the processor under test
  parameter int COMPACT_CPU = 0,
  // fabric clocks per processor clock
  parameter int CE_DIV = 2
);
  localparam int MAXW = 1 << 20;
  localparam int MEMN = 4096;
  localparam int R_AX = 0, R_BX = 1, R_CX = 2, R_DX = 3, R_CS = 4, R_SS = 5, R_DS = 6,
                 R_ES = 7, R_SP = 8, R_BP = 9, R_SI = 10, R_DI = 11, R_IP = 12, R_FL = 13;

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
    .test_load_i(test_load), .test_regs_i(test_regs), .test_segments_i(test_segments),
    .test_csbase_i(test_csbase), .test_ip_i(test_ip), .test_flags_i(test_flags),
    .regs_o(regs), .segments_o(segments), .csbase_o(csbase), .ip_o(ip), .flags_o(flags),
    .halted_o(halted), .fault_o(fault), .retired_o(retired), .retired_count_o(retired_count),
    .bus_valid_o(bus_valid), .bus_phase_o(bus_phase), .bus_addr_o(bus_addr),
    .bus_wdata_o(bus_wdata), .bus_be_o(bus_be), .bus_kind_o(bus_kind),
    .ready_i(ready), .error_i(1'b0), .bus_rdata_i(bus_rdata),
    .tck_i(1'b0), .trst_n_i(1'b0), .capture_i(1'b0), .shift_i(1'b0), .update_i(1'b0),
    .tdi_i(1'b0), .tdo_o(tdo), .trace_frozen_o(trace_frozen), .trace_count_o(trace_count),
    .intr_i(1'b0), .nmi_i(1'b0), .intr_vector_i(8'h00), .inta_ready_i(1'b0),
    .inta_valid_o(inta_valid), .inta_cycle_o(inta_cycle),
    .lock_o(lock), .shutdown_o(shutdown), .drain_ready_o(drain_ready), .protected_o(prot),
    .fault_opcode_o(fault_opcode), .stop_debug_o(stop_debug), .timing_overrun_o(timing_overrun),
    .busy_n_i(1'b1), .error_n_i(1'b1), .pereq_i(1'b0), .peack_n_o(),
    .hold_i(1'b0), .hlda_o()
  );

  logic [31:0] vec [0:MAXW-1];
  logic [23:0] mem_a [0:MEMN-1];
  logic [7:0]  mem_v [0:MEMN-1];
  int mem_n, waits, ce_timeout;

  function automatic logic [7:0] mem_rd(input logic [23:0] a);
    for (int i = 0; i < mem_n; i++) if (mem_a[i] == a) return mem_v[i];
    return 8'h00;
  endfunction

  task automatic mem_wr(input logic [23:0] a, input logic [7:0] v);
    for (int i = 0; i < mem_n; i++) if (mem_a[i] == a) begin mem_v[i] = v; return; end
    if (mem_n >= MEMN) $fatal(1, "cpi_tb: memory model full");
    mem_a[mem_n] = a; mem_v[mem_n] = v; mem_n++;
  endtask

  // Wait states: READY held inactive for the first `waits` Tc of a cycle.
  int tc_seen;
  always_ff @(posedge clk)
    if (cpu_ce) tc_seen <= (bus_valid && bus_phase == 2'd2 && !ready) ? tc_seen + 1 : 0;
  assign ready = !(bus_valid && bus_phase == 2'd2) || tc_seen >= waits;
  always_comb begin
    bus_rdata = 16'hFFFF;
    if (bus_valid && bus_phase == 2'd2 && (bus_kind == 3'd0 || bus_kind == 3'd1))
      bus_rdata = {mem_rd({bus_addr[23:1], 1'b1}), mem_rd({bus_addr[23:1], 1'b0})};
  end

  task automatic wait_ce();
    do @(posedge clk); while (!cpu_ce);
  endtask

  initial begin
    string path;
    int n, vp, n_init, n_final, n_cyc, ce;
    logic [15:0] r [14];
    reset_n = 1'b0; run = 1'b0; test_load = 1'b0;
    test_regs = '0; test_segments = '0; test_csbase = '0; test_ip = '0; test_flags = 16'h0002;
    if (!$value$plusargs("vectors=%s", path)) $fatal(1, "cpi_tb: +vectors=FILE required");
    if (!$value$plusargs("waits=%d", waits)) waits = 0;
    if (!$value$plusargs("timeout=%d", ce_timeout)) ce_timeout = 4000;
    $readmemh(path, vec);
    n = vec[0];
    vp = 1;
    for (int t = 0; t < n; t++) begin
      if (vec[vp] !== 32'h50323836) $fatal(1, "cpi_tb: bad record at word %0d", vp);
      n_init = vec[vp + 2]; n_final = vec[vp + 3]; n_cyc = vec[vp + 4];
      for (int i = 0; i < 14; i++) r[i] = vec[vp + 10 + i][15:0];
      mem_n = 0;
      for (int i = 0; i < n_init; i++) mem_wr(vec[vp + 38 + i][31:8], vec[vp + 38 + i][7:0]);
      $display("PROGRAM %0d", vec[vp + 1]);
      vp += 38 + n_init + n_final + 3 * n_cyc;

      run <= 1'b0; test_load <= 1'b0; reset_n <= 1'b0;
      repeat (4) wait_ce();
      reset_n <= 1'b1;
      wait_ce();
      test_regs <= {r[R_DI], r[R_SI], r[R_BP], r[R_SP], r[R_BX], r[R_DX], r[R_CX], r[R_AX]};
      test_segments <= {r[R_DS], r[R_SS], r[R_CS], r[R_ES]};
      test_csbase <= {4'h0, r[R_CS], 4'h0};
      test_ip <= r[R_IP];
      test_flags <= r[R_FL];
      test_load <= 1'b1;
      wait_ce();
      test_load <= 1'b0;
      run <= 1'b1;
      for (ce = 0; ce < ce_timeout; ce++) begin
        wait_ce();
        if (retired) $display("RETIRE %0d", ce);
        if (bus_valid && bus_phase == 2'd2 && ready && (bus_kind == 3'd2)) begin
          if (bus_be[0]) mem_wr({bus_addr[23:1], 1'b0}, bus_wdata[7:0]);
          if (bus_be[1]) mem_wr({bus_addr[23:1], 1'b1}, bus_wdata[15:8]);
        end
        if (halted) break;
      end
      $display("END %0d %s", ce, halted ? "halted" : "timeout");
    end
    $display("CPI_DONE %0d", n);
    $finish;
  end
endmodule

`default_nettype wire
