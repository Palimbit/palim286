// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (c) 2026 rtzor (Palimbit)
//
// palim286: 80286 CPU behind the PCS 286 CPU contract. One cpu_ce_i pulse
// is one 80286 processor clock. Real and protected address modes.
//
// Contract (spec/bus.md, "Mapping to the PCS 286 contract"):
// - bus_kind_o: 0 code, 1 memory read, 2 memory write, 3 I/O read, 4 I/O
//   write, 5 halt, 6 shutdown. A halt or shutdown cycle is one Ts and one
//   Tc with no transfer and does not wait for ready_i (HWR 3-23; DS 2-93).
// - Interrupt acknowledge is two INTA cycles, outside bus_valid_o:
//   inta_valid_o is high in the Tc states of a cycle, until inta_ready_i
//   is high with cpu_ce_i (READY of the cycle); inta_cycle_o is 0 in the
//   first cycle and 1 in the second; intr_vector_i is read with the
//   inta_ready_i of the second.
// - error_i is unused and reserved: the 80286 has no bus error input
//   (ERROR is the processor extension pin, error_n_i).
// - Processor extension (80287) pins, as on the chip (DS 3-64; HWR 6-1..6-6):
//   busy_n_i BUSY#, error_n_i ERROR#, pereq_i PEREQ, peack_n_o PEACK#.
//   Without a processor extension tie busy_n_i = 1, error_n_i = 1,
//   pereq_i = 0 (the chip's pull-ups); the CPU then behaves as before these
//   pins existed. The inputs are sampled with cpu_ce_i and must be
//   synchronous to clk_i. The ESC port cycles (00F8h, 00FAh, 00FCh) and the
//   data channel words are ordinary I/O and memory cycles of the bus; the
//   board decodes 00F8h-00FFh to the processor extension. peack_n_o is low
//   from the Ts to the end of the first bus operation of each data channel
//   transfer. spec/bus.md, "Processor extension".
// - Bus hold, as on the chip (DS 3-64; HWR 3-61..3-65): hold_i HOLD, active
//   high, synchronous to clk_i and sampled with cpu_ce_i; hlda_o HLDA, high
//   in the Th states, where bus_valid_o is low and no INTA cycle runs. The
//   board owns the bus while hlda_o is high, keeps hold_i high until it is
//   done, and keeps hold_i low during reset and for 17 processor clocks
//   after it. Without another bus master tie hold_i = 0. spec/bus.md, "Hold".

`default_nettype none
`timescale 1ns/1ps

module pcs286_palim286 #(
  parameter int PREFETCH_ENABLE = 1, WRITE_BUFFER_ENABLE = 1, IU_ENABLE = 1,
  parameter int SCHEDULE_ENABLE = 1, COMPACT_IMAGE_BUFFER = 0,
  // 1: the area-reduced implementation of the three units, with the same
  // behaviour clock by clock as 0; 2: smaller still, with registers in
  // block RAM reached at different fabric clocks of a processor clock: it
  // needs CE_RATIO >= 8 and reset_n_i low for at least 16 fabric clocks
  parameter int COMPACT_CPU = 0,
  // fabric clocks per processor clock; cpu_ce_i must not come more often
  parameter int CE_RATIO = 4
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
  // decoded instruction queue: three entries, as on the chip (HWR 3-37)
  localparam int DEPTH = 3;

  logic rst;
  assign rst = !reset_n_i;

  logic        eu_req, eu_word, eu_lock, eu_lockx, eu_fwd, eu_ack, rd_done, bus_busy, split_first;
  logic [2:0]  eu_kind;
  logic [23:0] eu_addr, jmp_base;
  logic [15:0] eu_wdata, rd_data, jmp_ip;
  logic        jmp, pf_inhibit, eu_stop, iu_stop, take, eu_take;
  logic [47:0] q;
  logic [2:0]  qcount;
  logic        head_valid, head_ready, eu_idle;
  logic        eu_inta, eu_inta_ready, ia_lock, bus_lock;
  logic [7:0]  ia_vec;
  logic [88:0] head;
  logic [11:0] head_nx;
  logic [8:0]  head_da;
  // processor extension data channel
  logic        dc_init, dc_ed, dc_wr, dc_ovr, dc_hold, peack, hold_own, rs_busy;
  logic [23:0] dc_base;
  logic [15:0] dc_off, dc_lim;

  // a test load restarts the front end at the loaded CS:IP
  logic        flush;
  logic [15:0] flush_ip;
  logic [23:0] flush_base;
  assign flush      = jmp || test_load_i;
  assign flush_ip   = test_load_i ? test_ip_i : jmp_ip;
  assign flush_base = test_load_i ? test_csbase_i : jmp_base;

  palim286_bus #(.COMPACT(COMPACT_CPU != 0)) u_bus (
    .clk(clk_i), .ce(cpu_ce_i), .rst(rst),
    .eu_req(eu_req), .eu_kind(eu_kind), .eu_addr(eu_addr), .eu_word(eu_word),
    .eu_lock(eu_lock), .eu_lockx(eu_lockx), .eu_fwd(eu_fwd), .eu_wdata(eu_wdata), .eu_ack(eu_ack),
    .rd_done(rd_done), .rd_data(rd_data), .busy(bus_busy), .split_first(split_first),
    .jmp(flush), .jmp_ip(flush_ip), .jmp_base(flush_base),
    .pf_inhibit(pf_inhibit || !run_i), .pf_stop(eu_stop || iu_stop || eu_inta),
    .q(q), .qcount(qcount), .take(take),
    .dc_init(dc_init), .dc_base_i(dc_base), .dc_off_i(dc_off), .dc_lim_i(dc_lim),
    .dc_ed_i(dc_ed), .dc_wr_i(dc_wr), .dc_hold(dc_hold), .eu_run(!eu_idle), .dc_ovr(dc_ovr),
    .pereq(pereq_i), .peack(peack),
    .hold(hold_i), .hlda(hlda_o), .hold_own(hold_own), .rs_busy(rs_busy),
    .bus_valid(bus_valid_o), .bus_phase(bus_phase_o), .bus_addr(bus_addr_o),
    .bus_wdata(bus_wdata_o), .bus_be(bus_be_o), .bus_kind(bus_kind_o), .bus_lock(bus_lock),
    .ready(ready_i), .rdata(bus_rdata_i)
  );

  palim286_decode #(.DEPTH(DEPTH), .LAT(3), .COMPACT(COMPACT_CPU != 0), .SHARE(COMPACT_CPU == 2)) u_iu (
    .clk(clk_i), .ce(cpu_ce_i), .rst(rst),
    .flush(flush), .flush_ip(flush_ip), .q(q), .qcount(qcount), .take(take),
    .head_valid(head_valid), .head_ready(head_ready), .head(head),
    .head_nx(head_nx), .head_da(head_da), .eu_take(eu_take), .stop(iu_stop)
  );

  palim286_exec #(.COMPACT(COMPACT_CPU != 0), .SHARE(COMPACT_CPU == 2)) u_eu (
    .clk(clk_i), .ce(cpu_ce_i), .rst(rst),
    .load(test_load_i), .l_regs(test_regs_i), .l_segs(test_segments_i),
    .l_csbase(test_csbase_i), .l_ip(test_ip_i), .l_flags(test_flags_i),
    .run(run_i),
    .head_valid(head_valid), .head_ready(head_ready), .head(head), .head_nx(head_nx), .head_da(head_da),
    .eu_take(eu_take),
    .eu_req(eu_req), .eu_kind(eu_kind), .eu_addr(eu_addr), .eu_word(eu_word),
    .eu_lock(eu_lock), .eu_lockx(eu_lockx), .eu_fwd(eu_fwd), .eu_wdata(eu_wdata),
    .eu_ack(eu_ack), .rd_done(rd_done), .rd_data(rd_data), .bus_busy(bus_busy), .split_first(split_first),
    .jmp(jmp), .jmp_ip(jmp_ip), .jmp_base(jmp_base),
    .pf_inhibit(pf_inhibit), .eu_stop(eu_stop),
    .npx_busy_n(busy_n_i), .npx_error_n(error_n_i),
    .dc_init(dc_init), .dc_base(dc_base), .dc_off(dc_off), .dc_lim(dc_lim),
    .dc_ed(dc_ed), .dc_wr(dc_wr), .dc_ovr(dc_ovr),
    // NMI is not recognized during the internal reset (HWR 3-67); IF is 0
    .intr(intr_i), .nmi(nmi_i && !rs_busy), .intr_vector(ia_vec), .inta_ready(eu_inta_ready),
    .inta_valid(eu_inta),
    .regs_o(regs_o), .segs_o(segments_o), .csbase_o(csbase_o), .ip_o(ip_o), .flags_o(flags_o),
    .halted_o(halted_o), .shutdown_o(shutdown_o), .retired_o(retired_o),
    .protected_o(protected_o), .fault_o(fault_o), .fault_op_o(fault_opcode_o),
    .idle_o(eu_idle)
  );

  always_ff @(posedge clk_i) begin
    if (rst || test_load_i) retired_count_o <= 32'd0;
    else if (cpu_ce_i && retired_o) retired_count_o <= retired_count_o + 32'd1;
  end

  assign drain_ready_o = !run_i && eu_idle && !bus_busy;

  // Interrupt acknowledge (HWR 3-21..3-23; DS 2-92, 2-93 Figure 30): two
  // back-to-back INTA cycles once the bus is idle, each a Ts and then Tc
  // until inta_ready_i. Both cycles carry LOCK at their Ts: the first is
  // locked to the second and the second to the next cycle of the execution
  // unit, the first push of a real mode interrupt (B-2 stepping on, C-2
  // information p.4; DS 2-93 note 4; AMD 1-101).
  // Three idle clocks lie between the cycles. The vector is read at
  // the end of the second cycle; at least five idle clocks follow it before
  // the next bus cycle (two here, the rest are the first clocks of the
  // interrupt sequence). No prefetch starts during the acknowledge. The
  // sequence waits while the bus is held; once requested it is not
  // interrupted by a new HOLD (HWR 3-23).
  localparam logic [2:0] IA_IDLE = 3'd0, IA_TS = 3'd1, IA_TC = 3'd2, IA_TI = 3'd3, IA_END = 3'd4;
  logic [2:0] ia_st;
  logic [1:0] ia_n;
  logic       ia_second;
  logic       ia_lk;                     // the second cycle is locked to the next one
  always_ff @(posedge clk_i) begin
    if (rst || test_load_i) begin
      ia_st <= IA_IDLE; ia_n <= 2'd0; ia_second <= 1'b0; ia_vec <= 8'd0; ia_lk <= 1'b0;
    end else if (cpu_ce_i) begin
      if (ia_st == IA_END) ia_lk <= 1'b1;
      else if (eu_ack || eu_idle) ia_lk <= 1'b0;
      case (ia_st)
        IA_IDLE: if (eu_inta && !bus_busy && !hold_own) begin ia_st <= IA_TS; ia_second <= 1'b0; end
        IA_TS:   ia_st <= IA_TC;
        IA_TC:   if (inta_ready_i) begin
                   ia_n <= 2'd0;
                   ia_st <= ia_second ? IA_END : IA_TI;
                   if (ia_second) ia_vec <= intr_vector_i;
                 end
        IA_TI:   begin
                   ia_n <= ia_n + 2'd1;
                   if (ia_n == 2'd2) begin ia_st <= IA_TS; ia_second <= 1'b1; end
                 end
        IA_END:  begin
                   ia_n <= ia_n + 2'd1;
                   if (ia_n == 2'd1) ia_st <= IA_IDLE;
                 end
        default: ia_st <= IA_IDLE;
      endcase
    end
  end
  // the interrupt acknowledge is locked: no data channel transfer and no hold from the
  // request to the start of the cycle that follows the sequence
  assign dc_hold = eu_inta || ia_st != IA_IDLE || ia_lk;
  assign peack_n_o = !peack;
  assign inta_valid_o  = ia_st == IA_TC;
  assign inta_cycle_o  = ia_second;
  assign eu_inta_ready = ia_st == IA_END && ia_n == 2'd1;
  // LOCK as the bus gives it: at the Ts of a cycle locked to the next
  assign ia_lock = ia_st == IA_TS;
  assign lock_o  = bus_lock || ia_lock;
  assign tdo_o = 1'b0;
  assign trace_frozen_o = 1'b0;
  assign trace_count_o = 7'd0;
  assign stop_debug_o = {head, 39'd0};
  // A cpu_ce_i pulse sooner than CE_RATIO fabric clocks after the previous
  // one: the multicycle timing of the processor does not hold. One-clock
  // pulse. This counter runs on every fabric clock.
  logic [7:0] ce_gap;
  always_ff @(posedge clk_i) begin
    if (rst) begin
      ce_gap <= 8'hFF; timing_overrun_o <= 1'b0;
    end else begin
      timing_overrun_o <= cpu_ce_i && ({24'd0, ce_gap} < CE_RATIO - 1);
      if (cpu_ce_i) ce_gap <= 8'd0;
      else if (ce_gap != 8'hFF) ce_gap <= ce_gap + 8'd1;
    end
  end

  logic unused;
  assign unused = &{1'b0, error_i, tck_i, trst_n_i, capture_i, shift_i, update_i, tdi_i,
                    head_valid, PREFETCH_ENABLE[0], WRITE_BUFFER_ENABLE[0], IU_ENABLE[0],
                    SCHEDULE_ENABLE[0], COMPACT_IMAGE_BUFFER[0]};
endmodule

`default_nettype wire
