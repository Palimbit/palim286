// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (c) 2026 rtzor (Palimbit)
//
// SingleStepTests 80286 bench, compared processor clock by processor clock.
//
// The DUT is the PCS 286 CPU contract, module pcs286_palim286. One pulse of
// cpu_ce_i is one 80286 processor clock. On every pulse the bench samples
// the bus outputs as the T-state of that clock: bus_valid_o = 0 is Ti,
// bus_phase_o = 1 is Ts, 2 is Tc. Rows of the capture are matched one to
// one from the DUT's first Ts onwards.
//
// Compared on each row: T-state; on Ts rows the address, the cycle kind, the
// byte enables (from A0 and BHE) and LOCK; on Tc rows of writes the bytes
// written. After the HALT row: registers, flags (undefined flags masked) and
// the final memory bytes.
//
// Plusargs:
//   +vectors=FILE   vector file from tools/sst/sst_vectors.py (required)
//   +notrace        check final state only, ignore the cycle rows
//   +maxfail=N      stop after N failing tests (default: never)
//   +seq            with +notrace: compare the data cycles in order (kind,
//                   address, byte enables, LOCK, write data) with the capture,
//                   whatever the clocks between them (runs with HOLD)
//   +verbose        print every row mismatch, not only the first per test
//   +timeout=N      processor clocks allowed per test (default 20000)
//   +dumptrace      print the DUT's T-state, cycle kind and address per row
//
// Initial state is loaded through the contract's test_* ports with run_i
// low (test_load_i high for one processor clock), then run_i rises: the DUT
// starts as after a jump to CS:IP, with an empty queue, which is how every
// capture starts.
//
// Sampling: the bench reads the DUT outputs at each fabric clock edge where
// cpu_ce_i is high, before the DUT updates on that edge, i.e. the state the
// DUT held during the processor clock that ends there. Bench inputs change
// with non-blocking assignments after the edge.

`timescale 1ns/1ps
`default_nettype none

module sst_tb #(
  // the COMPACT_CPU parameter of the processor under test
  parameter int COMPACT_CPU = 0,
  // fabric clocks per processor clock
  parameter int CE_DIV = 2
);
  localparam int MAXW   = 1 << 22;      // vector words
  localparam int MEMN   = 16384;        // sparse memory entries

  // REG16 order of the vector file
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

  logic [127:0] regs;
  logic [63:0] segments;
  logic [23:0] csbase;
  logic [15:0] ip, flags;
  logic halted, fault, retired, lock, shutdown, drain_ready, prot, timing_overrun;
  logic [31:0] retired_count;
  logic bus_valid;
  logic [1:0] bus_phase, bus_be;
  logic [23:0] bus_addr;
  logic [15:0] bus_wdata, bus_rdata;
  logic [2:0] bus_kind;
  logic ready;
  logic inta_valid, inta_cycle, tdo, trace_frozen;
  logic [6:0] trace_count;
  logic [7:0] fault_opcode;
  logic [127:0] stop_debug;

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
    .intr_i(1'b0), .nmi_i(1'b0), .intr_vector_i(8'h00), .inta_ready_i(1'b0),
    .inta_valid_o(inta_valid), .inta_cycle_o(inta_cycle),
    .lock_o(lock), .shutdown_o(shutdown), .drain_ready_o(drain_ready), .protected_o(prot),
    .fault_opcode_o(fault_opcode), .stop_debug_o(stop_debug), .timing_overrun_o(timing_overrun),
    .busy_n_i(1'b1), .error_n_i(1'b1), .pereq_i(1'b0), .peack_n_o(),
    .hold_i(hold), .hlda_o(hlda)
  );

  // ---------------------------------------------------------------- vectors
  logic [31:0] vec [0:MAXW-1];
  int vp;

  // ----------------------------------------------------------------- memory
  logic [23:0] mem_a [0:MEMN-1];
  logic [7:0]  mem_v [0:MEMN-1];
  int mem_n;
  int unlisted_reads;

  function automatic int mem_find(input logic [23:0] a);
    for (int i = 0; i < mem_n; i++) if (mem_a[i] == a) return i;
    return -1;
  endfunction

  function automatic logic [7:0] mem_rd(input logic [23:0] a);
    int i;
    i = mem_find(a);
    if (i < 0) begin
      unlisted_reads++;
      return 8'h00;
    end
    return mem_v[i];
  endfunction

  task automatic mem_wr(input logic [23:0] a, input logic [7:0] v);
    int i;
    i = mem_find(a);
    if (i < 0) begin
      if (mem_n >= MEMN) $fatal(1, "sst_tb: memory model full");
      i = mem_n++;
      mem_a[i] = a;
    end
    mem_v[i] = v;
  endtask

  // Read data served during Tc (zero wait states, as in the captures).
  logic [15:0] rdata_now;
  always_comb begin
    rdata_now = 16'hFFFF;
    if (bus_valid && bus_phase == 2'd2 && (bus_kind == 3'd0 || bus_kind == 3'd1)) begin
      rdata_now[7:0]  = mem_rd({bus_addr[23:1], 1'b0});
      rdata_now[15:8] = mem_rd({bus_addr[23:1], 1'b1});
    end
  end
  assign bus_rdata = rdata_now;   // I/O reads return FFFFh (capture README)
  assign ready = hold_ready;

  // ------------------------------------------------------------- reporting
  int ce_timeout;
  int tests_total, tests_pass, trace_fail, state_fail, timeouts, maxfail, failed_tests;
  bit notrace, verbose, dumptrace, seq;

  function automatic logic [15:0] dut_reg(input int r);
    case (r)
      R_AX: return regs[15:0];
      R_CX: return regs[31:16];
      R_DX: return regs[47:32];
      R_BX: return regs[63:48];
      R_SP: return regs[79:64];
      R_BP: return regs[95:80];
      R_SI: return regs[111:96];
      R_DI: return regs[127:112];
      R_ES: return segments[15:0];
      R_CS: return segments[31:16];
      R_SS: return segments[47:32];
      R_DS: return segments[63:48];
      R_IP: return ip;
      default: return flags;
    endcase
  endfunction

  function automatic string reg_name(input int r);
    string n[14] = '{"ax", "bx", "cx", "dx", "cs", "ss", "ds", "es", "sp", "bp", "si", "di", "ip", "flags"};
    return n[r];
  endfunction

  // Expected contract cycle kind for a capture bus status (HWR Table 3-1).
  function automatic int kind_of(input logic [3:0] st, input logic [23:0] a);
    case (st)
      4'd13: return 0;               // code fetch
      4'd5:  return 1;               // memory read
      4'd6:  return 2;               // memory write
      4'd9:  return 3;               // I/O read
      4'd10: return 4;               // I/O write
      4'd4:  return a[1] ? 5 : 6;    // halt (A1 = 1) or shutdown
      4'd0:  return 7;               // INTA: separate channel in the contract
      default: return -1;
    endcase
  endfunction

  // ------------------------------------------------------------------ test
  task automatic wait_ce();
    do @(posedge clk); while (!cpu_ce);
  endtask

  task automatic run_test();
    int idx, n_init, n_final, n_cyc, present, fmask, exc, flag_addr;
    logic [31:0] hash;
    logic [15:0] init_r [14];
    logic [15:0] fin_r [14];
    int sq;
    int cyc_base, row, ce, first_bad_row, row_fail, st_fail, halt_row;
    bit started, done;
    logic [23:0] a;
    logic [7:0] v, mask_b;
    int k;

    if (vec[vp] !== 32'h50323836) $fatal(1, "sst_tb: bad vector record at word %0d", vp);
    idx = vec[vp + 1]; n_init = vec[vp + 2]; n_final = vec[vp + 3]; n_cyc = vec[vp + 4];
    present = vec[vp + 5]; fmask = vec[vp + 6]; exc = vec[vp + 7]; flag_addr = vec[vp + 8];
    hash = vec[vp + 9];
    for (int r = 0; r < 14; r++) begin
      init_r[r] = vec[vp + 10 + r][15:0];
      fin_r[r] = vec[vp + 24 + r][15:0];
    end
    vp += 38;
    mem_n = 0;
    unlisted_reads = 0;
    for (int i = 0; i < n_init; i++) mem_wr(vec[vp + i][31:8], vec[vp + i][7:0]);
    vp += n_init;
    k = vp;                 // final RAM entries
    vp += n_final;
    cyc_base = vp;
    vp += 3 * n_cyc;

    // Reset, load the initial state, run.
    run <= 1'b0; test_load <= 1'b0; reset_n <= 1'b0;
    repeat (4) wait_ce();
    reset_n <= 1'b1;
    wait_ce();
    test_regs <= {init_r[R_DI], init_r[R_SI], init_r[R_BP], init_r[R_SP],
                 init_r[R_BX], init_r[R_DX], init_r[R_CX], init_r[R_AX]};
    test_segments <= {init_r[R_DS], init_r[R_SS], init_r[R_CS], init_r[R_ES]};
    test_csbase <= {4'h0, init_r[R_CS], 4'h0};
    test_ip <= init_r[R_IP];
    test_flags <= init_r[R_FL];
    test_load <= 1'b1;
    wait_ce();
    test_load <= 1'b0;
    run <= 1'b1;

    row = 0; started = 0; done = 0; first_bad_row = -1; row_fail = 0; st_fail = 0;
    halt_row = -1; sq = -1;
    for (ce = 0; ce < ce_timeout && !done; ce++) begin
      wait_ce();
      if (!started && bus_valid && bus_phase == 2'd1) started = 1;
      if (started) begin
        logic [31:0] w0, w1, w2;
        logic [1:0] t_exp, t_dut, be_exp;
        int kexp;
        bit bad;
        string why;
        logic [15:0] wm;
        w0 = vec[cyc_base + 3 * row]; w1 = vec[cyc_base + 3 * row + 1]; w2 = vec[cyc_base + 3 * row + 2];
        t_exp = w2[5:4];
        t_dut = !bus_valid ? 2'd0 : bus_phase;
        if (dumptrace)
          $display("  dut row %0d T%0d kind %0d addr %06h | exp T%0d st %0d addr %06h",
                   row, t_dut, bus_kind, bus_addr, w2[5:4], w2[11:8], w0[23:0]);
`ifdef DUT_DEBUG
        if (dumptrace) `DUT_DEBUG;
`endif
        bad = 0; why = "";
        if (!notrace) begin
          if (t_dut != t_exp) begin bad = 1; why = $sformatf("T exp %0d got %0d", t_exp, t_dut); end
          else if (t_exp == 2'd1) begin
            kexp = kind_of(w2[11:8], w0[23:0]);
            be_exp = w0[0] ? 2'd2 : (w2[1] ? 2'd1 : 2'd3);
            if (kexp == 7) begin
              if (!inta_valid) begin bad = 1; why = "INTA expected"; end
            end else if (bus_kind != kexp[2:0]) begin
              bad = 1; why = $sformatf("kind exp %0d got %0d", kexp, bus_kind);
            end else if (kexp < 5 && bus_addr != w0[23:0]) begin
              bad = 1; why = $sformatf("addr exp %06h got %06h", w0[23:0], bus_addr);
            end else if (kexp < 5 && bus_be != be_exp) begin
              bad = 1; why = $sformatf("be exp %0d got %0d", be_exp, bus_be);
            end else if (kexp == 5 || kexp == 6) begin
              if (bus_addr[1] != w0[1]) begin bad = 1; why = "halt/shutdown A1"; end
            end
            if (!bad && lock != !w2[3]) begin
              bad = 1; why = $sformatf("LOCK exp %0d got %0d", !w2[3], lock);
            end
          end else if (t_exp == 2'd2 && (bus_kind == 3'd2 || bus_kind == 3'd4)) begin
            // the FLAGS image pushed by an exception: its undefined flags
            // (the form's flag mask, as in the final memory check) are not compared
            wm = 16'hFFFF;
            if (bus_kind == 3'd2 && exc != 32'hFFFFFFFF)
              for (int l = 0; l < 2; l++) begin
                if ({bus_addr[23:1], l[0]} == flag_addr[23:0]) wm[8*l +: 8] = fmask[7:0];
                if ({bus_addr[23:1], l[0]} == flag_addr[23:0] + 24'd1) wm[8*l +: 8] = fmask[15:8];
              end
            if (bus_be[0] && ((bus_wdata[7:0] ^ w1[7:0]) & wm[7:0]) != 8'h00) begin bad = 1; why = "write data low byte"; end
            if (bus_be[1] && ((bus_wdata[15:8] ^ w1[15:8]) & wm[15:8]) != 8'h00) begin bad = 1; why = "write data high byte"; end
          end
        end
        if (bad) begin
          row_fail++;
          if (first_bad_row < 0 || verbose)
            $display("  row %0d: %s", row, why);
          if (first_bad_row < 0) first_bad_row = row;
        end
        // the data cycles in order: the next one of the capture
        if (seq && bus_valid && bus_kind != 3'd0) begin
          if (bus_phase == 2'd1) begin
            sq++;
            while (sq < n_cyc && !(vec[cyc_base + 3 * sq + 2][5:4] == 2'd1 && vec[cyc_base + 3 * sq + 2][11:8] != 4'd13)) sq++;
            if (sq >= n_cyc) begin bad = 1; why = "a data cycle the capture does not have"; end
            else begin
              w0 = vec[cyc_base + 3 * sq]; w2 = vec[cyc_base + 3 * sq + 2];
              kexp = kind_of(w2[11:8], w0[23:0]);
              be_exp = w0[0] ? 2'd2 : (w2[1] ? 2'd1 : 2'd3);
              if (bus_kind != kexp[2:0] || (kexp < 5 && (bus_addr != w0[23:0] || bus_be != be_exp)) || lock != !w2[3]) begin
                bad = 1; why = $sformatf("data cycle exp %0d %06h be %0d got %0d %06h be %0d", kexp, w0[23:0], be_exp, bus_kind, bus_addr, bus_be);
              end
            end
          end else if (ready && (bus_kind == 3'd2 || bus_kind == 3'd4) && sq + 1 < n_cyc) begin
            w1 = vec[cyc_base + 3 * (sq + 1) + 1];
            wm = 16'hFFFF;
            if (bus_kind == 3'd2 && exc != 32'hFFFFFFFF)
              for (int l = 0; l < 2; l++) begin
                if ({bus_addr[23:1], l[0]} == flag_addr[23:0]) wm[8*l +: 8] = fmask[7:0];
                if ({bus_addr[23:1], l[0]} == flag_addr[23:0] + 24'd1) wm[8*l +: 8] = fmask[15:8];
              end
            if ((((bus_wdata ^ w1[15:0]) & wm) & {{8{bus_be[1]}}, {8{bus_be[0]}}}) != 16'h0000) begin bad = 1; why = "write data"; end
          end
          if (bad) begin
            row_fail++;
            if (first_bad_row < 0) begin $display("  seq %0d: %s", sq, why); first_bad_row = sq; end
          end
        end
        // Memory writes take effect at the end of Tc.
        if (bus_valid && bus_phase == 2'd2 && bus_kind == 3'd2 && ready) begin
          if (bus_be[0]) mem_wr({bus_addr[23:1], 1'b0}, bus_wdata[7:0]);
          if (bus_be[1]) mem_wr({bus_addr[23:1], 1'b1}, bus_wdata[15:8]);
        end
        if (t_exp == 2'd1 && w2[11:8] == 4'd4 && halt_row < 0) halt_row = row;
        row++;
        if (notrace ? halted : (row >= n_cyc)) done = 1;
      end
    end
    if (!done) begin
      timeouts++;
      $display("  timeout after %0d processor clocks (row %0d of %0d)", ce, row, n_cyc);
    end
    if (seq && done) begin
      for (sq = sq + 1; sq < n_cyc; sq++)
        if (vec[cyc_base + 3 * sq + 2][5:4] == 2'd1 && vec[cyc_base + 3 * sq + 2][11:8] != 4'd13) begin
          row_fail++;
          $display("  a data cycle of the capture is missing (row %0d)", sq);
        end
    end
    // Let the DUT settle its architectural state at the HALT.
    for (int i = 0; i < 8 && !halted; i++) wait_ce();
    if (!halted) begin st_fail++; $display("  halted_o not set"); end

    for (int r = 0; r < 14; r++) begin
      logic [15:0] e, g, m;
      e = present[r] ? fin_r[r] : init_r[r];
      g = dut_reg(r);
      m = (r == R_FL) ? fmask[15:0] : 16'hFFFF;
      if ((e & m) != (g & m)) begin
        st_fail++;
        $display("  %s exp %04h got %04h (mask %04h)", reg_name(r), e, g, m);
      end
    end
    for (int i = 0; i < n_final; i++) begin
      a = vec[k + i][31:8]; v = vec[k + i][7:0];
      mask_b = 8'hFF;
      if (exc != 32'hFFFFFFFF && a == flag_addr[23:0]) mask_b = fmask[7:0];
      if (exc != 32'hFFFFFFFF && a == flag_addr[23:0] + 24'd1) mask_b = fmask[15:8];
      if (((mem_rd(a) ^ v) & mask_b) != 8'h00) begin
        st_fail++;
        $display("  ram %06h exp %02h got %02h", a, v, mem_rd(a));
      end
    end

    tests_total++;
    if (row_fail) trace_fail++;
    if (st_fail) state_fail++;
    if (!row_fail && !st_fail && done) tests_pass++; else failed_tests++;
    $display("TEST %0d hash %06h %s rows=%0d/%0d row_mismatch=%0d first_bad_row=%0d state_mismatch=%0d unlisted_reads=%0d",
             idx, hash[23:0], (!row_fail && !st_fail && done) ? "PASS" : "FAIL",
             row, n_cyc, row_fail, first_bad_row, st_fail, unlisted_reads);
  endtask

  initial begin
    string path;
    int n;
    reset_n = 1'b0; run = 1'b0; test_load = 1'b0;
    test_regs = '0; test_segments = '0; test_csbase = '0; test_ip = '0; test_flags = 16'h0002;
    notrace = $test$plusargs("notrace");
    verbose = $test$plusargs("verbose");
    dumptrace = $test$plusargs("dumptrace");
    seq = $test$plusargs("seq");
    if (!$value$plusargs("maxfail=%d", maxfail)) maxfail = 0;
    if (!$value$plusargs("timeout=%d", ce_timeout)) ce_timeout = 20000;
    if (!$value$plusargs("vectors=%s", path)) $fatal(1, "sst_tb: +vectors=FILE required");
    $readmemh(path, vec);
    n = vec[0];
    vp = 1;
    for (int t = 0; t < n; t++) begin
      run_test();
      if (maxfail != 0 && failed_tests >= maxfail) break;
    end
    $display("SST_SUMMARY tests=%0d pass=%0d trace_fail=%0d state_fail=%0d timeouts=%0d mode=%s",
             tests_total, tests_pass, trace_fail, state_fail, timeouts, notrace ? "state" : "trace");
    $finish;
  end
endmodule

`default_nettype wire
