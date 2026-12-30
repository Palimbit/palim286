// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (c) 2026 rtzor (Palimbit)
//
// Bench check model, not a CPU: plays back the cycles and the final state of
// the same vector file the SST bench reads, through the PCS 286 CPU
// contract. With it the bench must pass every test; with +mutate_row=N or
// +mutate_reg it must fail. Simulation only.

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
  localparam int MAXW = 1 << 22;
  logic [31:0] vec [0:MAXW-1];
  int vp, n_tests, test_no, mutate_row;
  bit mutate_reg;

  // current record
  int cyc_base, n_cyc, row, present;
  logic [15:0] fin_r [14];
  bit playing;
  logic [2:0] cur_kind;

  initial begin
    string path;
    if (!$value$plusargs("vectors=%s", path)) $fatal(1, "replay: +vectors=FILE required");
    $readmemh(path, vec);
    n_tests = vec[0];
    vp = 1;
    test_no = 0;
    if (!$value$plusargs("mutate_row=%d", mutate_row)) mutate_row = -1;
    mutate_reg = $test$plusargs("mutate_reg");
    playing = 0;
  end

  assign tdo_o = 1'b0;
  assign trace_frozen_o = 1'b0;
  assign trace_count_o = '0;
  assign fault_o = 1'b0;
  assign fault_opcode_o = '0;
  assign stop_debug_o = '0;
  assign timing_overrun_o = 1'b0;
  assign peack_n_o = 1'b1;
  assign hlda_o = 1'b0;
  assign protected_o = 1'b0;
  assign shutdown_o = 1'b0;
  assign drain_ready_o = !bus_valid_o;
  assign inta_cycle_o = 1'b0;
  assign retired_count_o = '0;

  task automatic load_record();
    int n_init, n_final;
    n_init = vec[vp + 2]; n_final = vec[vp + 3]; n_cyc = vec[vp + 4]; present = vec[vp + 5];
    for (int r = 0; r < 14; r++) fin_r[r] = vec[vp + 24 + r][15:0];
    cyc_base = vp + 38 + n_init + n_final;
    vp = cyc_base + 3 * n_cyc;
  endtask

  always_ff @(posedge clk_i) begin
    retired_o <= 1'b0;
    if (!reset_n_i) begin
      bus_valid_o <= 1'b0; bus_phase_o <= 2'd0; halted_o <= 1'b0; lock_o <= 1'b0;
      inta_valid_o <= 1'b0; playing <= 0;
    end else if (cpu_ce_i) begin
      if (test_load_i) begin
        load_record();
        regs_o <= test_regs_i;
        segments_o <= test_segments_i;
        csbase_o <= test_csbase_i;
        ip_o <= test_ip_i;
        flags_o <= test_flags_i;
        halted_o <= 1'b0;
        row = 0;
        playing <= 1;
        bus_valid_o <= 1'b0;
      end else if (playing && run_i) begin
        if (row < n_cyc) begin
          logic [31:0] w0, w1, w2;
          w0 = vec[cyc_base + 3 * row]; w1 = vec[cyc_base + 3 * row + 1]; w2 = vec[cyc_base + 3 * row + 2];
          inta_valid_o <= 1'b0;
          case (w2[5:4])
            2'd1: begin
              bus_valid_o <= 1'b1; bus_phase_o <= 2'd1;
              bus_addr_o <= w0[23:0] ^ ((row == mutate_row) ? 24'h2 : 24'h0);
              bus_be_o <= w0[0] ? 2'd2 : (w2[1] ? 2'd1 : 2'd3);
              lock_o <= !w2[3];
              case (w2[11:8])
                4'd13: cur_kind = 3'd0;
                4'd5:  cur_kind = 3'd1;
                4'd6:  cur_kind = 3'd2;
                4'd9:  cur_kind = 3'd3;
                4'd10: cur_kind = 3'd4;
                4'd4:  cur_kind = w0[1] ? 3'd5 : 3'd6;
                default: begin cur_kind = 3'd7; inta_valid_o <= (w2[11:8] == 4'd0); end
              endcase
              bus_kind_o <= cur_kind;
            end
            2'd2: begin
              bus_valid_o <= 1'b1; bus_phase_o <= 2'd2; bus_kind_o <= cur_kind;
              bus_wdata_o <= w1[15:0];
            end
            default: begin
              bus_valid_o <= 1'b0; bus_phase_o <= 2'd0;
            end
          endcase
          row = row + 1;
          if (row == n_cyc) begin
            // last row is the HALT Ts; the final state is visible from here
            for (int r = 0; r < 14; r++) if (present[r]) set_reg(r, fin_r[r]);
            if (mutate_reg) regs_o[0] <= ~regs_o[0];
          end
        end else begin
          bus_valid_o <= 1'b0; bus_phase_o <= 2'd0;
          halted_o <= 1'b1;
          playing <= 0;
        end
      end
    end
  end

  task automatic set_reg(input int r, input logic [15:0] v);
    case (r)
      0:  regs_o[15:0] <= v;      // ax
      1:  regs_o[63:48] <= v;     // bx
      2:  regs_o[31:16] <= v;     // cx
      3:  regs_o[47:32] <= v;     // dx
      4:  segments_o[31:16] <= v; // cs
      5:  segments_o[47:32] <= v; // ss
      6:  segments_o[63:48] <= v; // ds
      7:  segments_o[15:0] <= v;  // es
      8:  regs_o[79:64] <= v;     // sp
      9:  regs_o[95:80] <= v;     // bp
      10: regs_o[111:96] <= v;    // si
      11: regs_o[127:112] <= v;   // di
      12: ip_o <= v;
      default: flags_o <= v;
    endcase
  endtask
endmodule

`default_nettype wire
