// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (c) 2026 rtzor (Palimbit)
//
// Bench check model for cpi_tb, not a CPU: after test_load_i it pulses
// retired_o every +stub_period=K processor clocks (default 2), +stub_count=M
// times (default 12), then raises halted_o. With K equal to the table count
// the CPI tool must pass; with a smaller K it must report "faster than the
// table". Simulation only.

`default_nettype none

module pcs286_palim286 #(
  parameter int PREFETCH_ENABLE = 0, WRITE_BUFFER_ENABLE = 0, IU_ENABLE = 0,
  parameter int SCHEDULE_ENABLE = 0, COMPACT_CPU = 0, COMPACT_IMAGE_BUFFER = 0
) (
  input  wire         clk_i, reset_n_i, cpu_ce_i, run_i,
  input  wire         test_load_i,
  input  wire [127:0] test_regs_i,
  input  wire [63:0]  test_segments_i,
  input  wire [23:0]  test_csbase_i,
  input  wire [15:0]  test_ip_i, test_flags_i,
  output logic [127:0] regs_o,
  output logic [63:0]  segments_o,
  output logic [23:0]  csbase_o,
  output logic [15:0]  ip_o, flags_o,
  output logic         halted_o, fault_o, retired_o,
  output logic [31:0]  retired_count_o,
  output logic         bus_valid_o,
  output logic [1:0]   bus_phase_o,
  output logic [23:0]  bus_addr_o,
  output logic [15:0]  bus_wdata_o,
  output logic [1:0]   bus_be_o,
  output logic [2:0]   bus_kind_o,
  input  wire          ready_i, error_i,
  input  wire  [15:0]  bus_rdata_i,
  input  wire          tck_i, trst_n_i, capture_i, shift_i, update_i, tdi_i,
  output logic         tdo_o, trace_frozen_o,
  output logic [6:0]   trace_count_o,
  input  wire          intr_i, nmi_i,
  input  wire  [7:0]   intr_vector_i,
  input  wire          inta_ready_i,
  output logic         inta_valid_o, inta_cycle_o,
  output logic         lock_o, shutdown_o, drain_ready_o, protected_o,
  output logic [7:0]   fault_opcode_o,
  output logic [127:0] stop_debug_o,
  output logic         timing_overrun_o,
  input  wire          busy_n_i, error_n_i, pereq_i,
  output logic         peack_n_o,
  input  wire          hold_i,
  output logic         hlda_o
);
  int period, count, ce_n, done_n;
  bit active;
  initial begin
    if (!$value$plusargs("stub_period=%d", period)) period = 2;
    if (!$value$plusargs("stub_count=%d", count)) count = 12;
    active = 0;
  end

  always_ff @(posedge clk_i) begin
    if (!reset_n_i) begin
      retired_o <= 1'b0; halted_o <= 1'b0; active <= 0;
    end else if (cpu_ce_i) begin
      retired_o <= 1'b0;
      if (test_load_i) begin
        active <= 1; ce_n <= 0; done_n <= 0; halted_o <= 1'b0;
      end else if (active && run_i) begin
        ce_n <= ce_n + 1;
        if (ce_n % period == period - 1) begin
          retired_o <= 1'b1;
          done_n <= done_n + 1;
          if (done_n + 1 == count) begin active <= 0; halted_o <= 1'b1; end
        end
      end
    end
  end

  assign regs_o = '0;
  assign segments_o = '0;
  assign csbase_o = '0;
  assign ip_o = '0;
  assign flags_o = 16'h0002;
  assign fault_o = 1'b0;
  assign retired_count_o = '0;
  assign bus_valid_o = 1'b0;
  assign bus_phase_o = '0;
  assign bus_addr_o = '0;
  assign bus_wdata_o = '0;
  assign bus_be_o = '0;
  assign bus_kind_o = '0;
  assign tdo_o = 1'b0;
  assign trace_frozen_o = 1'b0;
  assign trace_count_o = '0;
  assign inta_valid_o = 1'b0;
  assign inta_cycle_o = 1'b0;
  assign lock_o = 1'b0;
  assign shutdown_o = 1'b0;
  assign drain_ready_o = 1'b1;
  assign protected_o = 1'b0;
  assign fault_opcode_o = '0;
  assign stop_debug_o = '0;
  assign timing_overrun_o = 1'b0;
  assign peack_n_o = 1'b1;
  assign hlda_o = 1'b0;
endmodule

`default_nettype wire
