// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (c) 2026 rtzor (Palimbit)
//
// Rules bench: short directed programs in real mode, zero wait states. The
// expected values come from the documents named at each check. Sections:
//   step: the single step trap and INT n, INT 3, INTO;
//   stack: stack words at offset FFFFh;
//   table: the operand of SGDT, SIDT, LGDT, LIDT at offset FFFFh;
//   lock: LOCK over a repeated MOVS, INS, OUTS;
//   reset: the first bus cycle after RESET.
// Prints PASS or FAIL lines and a final RESULT.

`timescale 1ns/1ps
`default_nettype none

module rules_tb #(parameter int COMPACT = 0, CE_DIV = 4);
  logic clk = 1'b0;
  always #5 clk = ~clk;
  int ce_count = 0;
  wire cpu_ce = ce_count == CE_DIV - 1;
  always_ff @(posedge clk) ce_count <= cpu_ce ? 0 : ce_count + 1;

  logic reset_n = 1'b0, run = 1'b0, test_load = 1'b0, nmi = 1'b0, hold = 1'b0;
  logic [15:0] r_ax, r_cx, r_dx, r_bx, r_sp, r_bp, r_si, r_di, r_fl;
  wire [127:0] regs;
  wire [23:0]  bus_addr;
  wire [15:0]  ip, flags, bus_wdata;
  wire         halted, shutdown, lock, bus_valid, hlda;
  wire [1:0]   bus_phase, bus_be;
  wire [2:0]   bus_kind;
  logic [15:0] bus_rdata;
  wire ready = bus_kind < 3'd5;

  pcs286_palim286 #(.COMPACT_CPU(COMPACT), .CE_RATIO(CE_DIV)) dut (
    .clk_i(clk), .reset_n_i(reset_n), .cpu_ce_i(cpu_ce), .run_i(run), .test_load_i(test_load),
    .test_regs_i({r_di, r_si, r_bp, r_sp, r_bx, r_dx, r_cx, r_ax}),
    .test_segments_i(64'd0), .test_csbase_i(24'd0), .test_ip_i(16'h0100), .test_flags_i(r_fl),
    .regs_o(regs), .segments_o(), .csbase_o(), .ip_o(ip), .flags_o(flags),
    .halted_o(halted), .fault_o(), .retired_o(), .retired_count_o(),
    .bus_valid_o(bus_valid), .bus_phase_o(bus_phase), .bus_addr_o(bus_addr),
    .bus_wdata_o(bus_wdata), .bus_be_o(bus_be), .bus_kind_o(bus_kind),
    .ready_i(ready), .error_i(1'b0), .bus_rdata_i(bus_rdata),
    .tck_i(1'b0), .trst_n_i(1'b0), .capture_i(1'b0), .shift_i(1'b0), .update_i(1'b0), .tdi_i(1'b0),
    .tdo_o(), .trace_frozen_o(), .trace_count_o(),
    .intr_i(1'b0), .nmi_i(nmi), .intr_vector_i(8'h00), .inta_ready_i(1'b1), .inta_valid_o(), .inta_cycle_o(),
    .lock_o(lock), .shutdown_o(shutdown), .drain_ready_o(), .protected_o(),
    .fault_opcode_o(), .stop_debug_o(), .timing_overrun_o(),
    .busy_n_i(1'b1), .error_n_i(1'b1), .pereq_i(1'b0), .peack_n_o(),
    .hold_i(hold), .hlda_o(hlda)
  );

  // 128 Kbyte of memory; address bits 23-17 are not decoded
  bit [7:0] mem [0:131071];
  always @(bus_valid or bus_phase or bus_kind or bus_addr)
    bus_rdata = {mem[{bus_addr[16:1], 1'b1}], mem[{bus_addr[16:1], 1'b0}]};

  int fails = 0;
  task automatic check(input bit ok, input string what);
    $display("%s %s", ok ? "PASS" : "FAIL", what);
    if (!ok) fails++;
  endtask
  task automatic wait_ce();
    do @(posedge clk); while (!cpu_ce);
  endtask
  function automatic logic [15:0] word(input int a);
    return {mem[a + 1], mem[a]};
  endfunction
  task automatic put(input int a, input logic [15:0] v);
    mem[a] = v[7:0]; mem[a + 1] = v[15:8];
  endtask

  // NOPs everywhere; vector v at 0000:(20h+v)00h, its handler is NOP, HLT;
  // the program of n bytes at 0100h
  task automatic program_load(input logic [8*12-1:0] c, input int n);
    for (int i = 0; i < 131072; i++) mem[i] = 8'h90;
    for (int v = 0; v < 64; v++) begin
      put(v * 4, 16'h2000 + 16'(v * 256)); put(v * 4 + 2, 16'h0000);
      mem[16'h2001 + v * 256] = 8'hF4;
    end
    for (int i = 0; i < n; i++) mem[16'h0100 + i] = c[8 * (n - 1 - i) +: 8];
    r_ax = 16'hA1A2; r_cx = 16'h0003; r_dx = 16'h0060; r_bx = 16'h0500;
    r_sp = 16'h1000; r_bp = 16'h0800; r_si = 16'h0400; r_di = 16'h0600; r_fl = 16'h0002;
  endtask

  // what a run did: vectors read, LOCK of each data cycle, writes at offset
  // FFFFh or above, clock of the first HLDA
  bit [63:0] vectors;
  string locks;
  int n_wr, n_high, t_hlda, n_after_hlda;
  // runs to HLT or shutdown; HOLD rises after h_at data cycles
  task automatic go(input int h_at);
    int n_cyc, still;
    vectors = '0; locks = ""; n_wr = 0; n_high = 0; t_hlda = -1; n_after_hlda = 0;
    reset_n <= 1'b0; run <= 1'b0; hold <= 1'b0; nmi <= 1'b0;
    repeat (3) wait_ce();
    reset_n <= 1'b1; wait_ce();
    test_load <= 1'b1; wait_ce();
    test_load <= 1'b0; run <= 1'b1;
    n_cyc = 0; still = 0;
    for (int t = 0; t < 1500 && still < 4; t++) begin
      wait_ce();
      if (bus_valid && bus_phase == 2'd1 && bus_kind != 3'd0 && bus_kind < 3'd5) begin
        locks = {locks, lock ? "L" : "-"};
        n_cyc++;
        if (n_cyc == h_at) hold <= 1'b1;
        if (t_hlda >= 0) n_after_hlda++;
        if (bus_kind == 3'd1 && bus_addr < 24'h000100 && !bus_addr[1]) vectors[bus_addr[7:2]] = 1'b1;
      end
      if (hlda && t_hlda < 0) t_hlda = t;
      if (t_hlda >= 0 && t == t_hlda + 5) hold <= 1'b0;
      if (bus_valid && bus_phase == 2'd2 && bus_kind == 3'd2) begin
        n_wr++;
        if (bus_addr >= 24'h00FFFF) n_high++;
        if (bus_be[0]) mem[{bus_addr[16:1], 1'b0}] = bus_wdata[7:0];
        if (bus_be[1]) mem[{bus_addr[16:1], 1'b1}] = bus_wdata[15:8];
      end
      still = ((halted || shutdown) && !hold) ? still + 1 : 0;
    end
  endtask
  wire [15:0] sp = regs[79:64];

  // Single step (PRM 9-14; C-2 information p.4): no trap after INT n, INT 3
  // or INTO taken, TF is clear in the handler and set in the pushed FLAGS;
  // the trap follows any other instruction
  task automatic sec_step();
    for (int i = 0; i < 3; i++) begin
      int v;
      v = (i == 0) ? 8 : (i == 1) ? 3 : 4;
      case (i)
        0: program_load({8'hCD, 8'h08}, 2);
        1: program_load({8'hCC}, 1);
        default: program_load({8'hCE}, 1);
      endcase
      r_fl = 16'h0902;                                       // OF, TF
      go(0);
      check(halted && vectors == (64'd1 << v) && ip == 16'h2002 + 16'(v * 256) && sp == 16'h0FFA && !flags[8]
            && word(16'h0FFE) == 16'h0902 && word(16'h0FFA) == ((i == 0) ? 16'h0102 : 16'h0101),
            $sformatf("%s with TF = 1: no trap in the handler (vectors %h, IP %h)",
                      i == 0 ? "INT 8" : i == 1 ? "INT 3" : "INTO", vectors, ip));
    end
    program_load({8'hCE}, 1); r_fl = 16'h0102; go(0);
    check(halted && vectors == 64'd2 && word(16'h0FFA) == 16'h0101, "INTO not taken with TF = 1: trap after it");
    program_load({8'h90}, 1); r_fl = 16'h0102; go(0);
    check(halted && vectors == 64'd2 && word(16'h0FFA) == 16'h0101 && word(16'h0FFE) == 16'h0102 && !flags[8],
          "NOP with TF = 1: trap after it");
    program_load({8'hCF}, 1);                                // IRET loads TF
    put(16'h1000, 16'h0140); put(16'h1002, 16'h0000); put(16'h1004, 16'h0102);
    go(0);
    check(halted && vectors == 64'd2 && word(16'h1000) == 16'h0141, "IRET that sets TF: trap after the next instruction");
  endtask

  // Stack words at offset FFFFh (DS 3-75; PRM B-44, B-50, B-87 to B-89)
  task automatic shut_case(input string name, input logic [15:0] s);
    r_sp = s; go(0);
    check(shutdown && !halted && vectors == 0 && n_high == 0,
          $sformatf("%s, SP = %0d: shutdown, nothing written at FFFFh (shutdown %0d, %0d writes there)", name, s, shutdown, n_high));
  endtask
  task automatic sec_stack();
    program_load({8'h50}, 1);                       shut_case("PUSH AX", 1);
    program_load({8'h1E}, 1);                       shut_case("PUSH DS", 1);
    program_load({8'h68, 16'h3412}, 3);             shut_case("PUSH imm", 1);
    program_load({8'hFF, 8'h37}, 2);                shut_case("PUSH [BX]", 1);
    program_load({8'h9C}, 1);                       shut_case("PUSHF", 1);
    program_load({8'hE8, 16'h1000}, 3);             shut_case("CALL near", 1);
    program_load({8'hFF, 8'hD3}, 2);                shut_case("CALL BX", 1);
    program_load({8'hFF, 8'h17}, 2);                shut_case("CALL [BX]", 1);
    for (int s = 1; s < 4; s += 2) begin
      program_load({8'h9A, 16'h0040, 16'h0000}, 5); shut_case("CALL far", 16'(s));
      program_load({8'hFF, 8'h1F}, 2);              shut_case("CALL far [BX]", 16'(s));
    end
    for (int s = 1; s < 6; s += 2) begin
      program_load({8'hCD, 8'h08}, 2);              shut_case("INT 8", 16'(s));
      program_load({8'hCC}, 1);                     shut_case("INT 3", 16'(s));
      program_load({8'hCE}, 1); r_fl = 16'h0802;    shut_case("INTO", 16'(s));
      program_load({8'h60}, 1);                     shut_case("PUSHA", 16'(s));
      program_load({8'h0F, 8'hFF}, 2);              shut_case("exception 6", 16'(s));
    end
    program_load({8'hC8, 16'h0400, 8'h00}, 4);      shut_case("ENTER 4,0", 1);
    program_load({8'hC8, 16'h0400, 8'h03}, 4);      shut_case("ENTER 4,3", 5);
    for (int s = 7; s < 16; s += 2) begin
      program_load({8'h60}, 1); r_sp = 16'(s); go(0);
      check(halted && vectors == (64'd1 << 13) && n_high == 0 && sp == 16'(s - 6) && word(s - 6) == 16'h0100
            && regs[15:0] == 16'hA1A2, $sformatf("PUSHA, SP = %0d: #13 (vectors %h, SP %h, %0d writes at FFFFh)", s, vectors, sp, n_high));
    end
    program_load({8'hC8, 16'h0400, 8'h03}, 4); r_sp = 16'd7; go(0);
    check(halted && vectors == (64'd1 << 13) && n_high == 0 && sp == 16'd1 && word(1) == 16'h0100 && regs[95:80] == 16'h0800,
          $sformatf("ENTER 4,3, SP = 7: #13 (vectors %h, SP %h, %0d writes at FFFFh)", vectors, sp, n_high));
    // what does not wrap, or wraps with SP even
    program_load({8'h50, 8'hF4}, 2); r_sp = 16'd3; go(0);
    check(halted && vectors == 0 && sp == 16'd1 && word(1) == 16'hA1A2, "PUSH AX, SP = 3: written at 1");
    program_load({8'h50, 8'hF4}, 2); r_sp = 16'd0; go(0);
    check(halted && vectors == 0 && sp == 16'hFFFE && word(16'hFFFE) == 16'hA1A2, "PUSH AX, SP = 0: written at FFFEh");
    program_load({8'hCD, 8'h08}, 2); r_sp = 16'd4; go(0);
    check(halted && vectors == 64'h100 && sp == 16'hFFFE && word(16'hFFFE) == 16'h0102, "INT 8, SP = 4: wraps to FFFEh");
    program_load({8'h89, 8'h46, 8'h00}, 3); r_bp = 16'hFFFF; go(0);
    check(halted && vectors == (64'd1 << 13) && n_high == 0, "MOV [BP],AX at offset FFFFh: #13");
  endtask

  // SGDT, SIDT, LGDT, LIDT with a word of the operand at offset FFFFh: #13
  // (PRM B-65, B-101), and LGDT, LIDT leave the register as it was
  task automatic sec_table();
    logic [15:0] tab_lim [0:1];
    tab_lim[0] = 16'hFFFF; tab_lim[1] = 16'h03FF;                 // after RESET
    for (int r = 0; r < 4; r++) for (int a = 16'hFFF9; a <= 16'hFFFF; a++) begin
      bit bad;
      bad = a[0] && a >= 16'hFFFB;
      program_load({8'h0F, 8'h01, 5'(r), 3'd7, 8'hF4}, 4); r_bx = 16'(a);
      go(0);
      check(halted && !shutdown && n_high == 0 && vectors[13] == bad && sp == (bad ? 16'h0FFA : 16'h1000)
            && (!bad || word(16'h0FFA) == 16'h0100),
            $sformatf("0F 01 /%0d at offset %h: %s (vectors %h, SP %h, %0d writes at FFFFh)", r, 16'(a), bad ? "#13" : "no exception", vectors, sp, n_high));
      if (r[1] && bad) begin
        // the handler of vector 13 stores the register: base and limit unchanged
        program_load({8'h0F, 8'h01, 5'(r), 3'd7}, 3); r_bx = 16'(a);
        mem[16'h2D00] = 8'h0F; mem[16'h2D01] = 8'h01; mem[16'h2D02] = r[0] ? 8'h0C : 8'h04; mem[16'h2D03] = 8'hF4;
        go(0);
        check(halted && word(16'h0400) == tab_lim[r[0]] && word(16'h0402) == 16'h0000 && mem[16'h0404] == 8'h00,
              $sformatf("0F 01 /%0d at offset %h: register unchanged (%h %h)", r, 16'(a), word(16'h0402), word(16'h0400)));
      end
    end
  endtask

  // LOCK REP MOVS, INS, OUTS (HWR Table 3-5): every transfer but the last of
  // the whole repetition is locked, and HOLD waits for it
  task automatic lock_case(input string name, input string want);
    int n;
    n = want.len();
    go(0);
    check(halted && locks == want, $sformatf("%s: LOCK %s, expected %s", name, locks, want));
    r_cx = 16'd3; r_si = 16'h0400; r_di = 16'h0600;
    go(3);
    check(halted && t_hlda >= 0 && n_after_hlda == 0,
          $sformatf("%s: HOLD waits for the last transfer (%0d transfers after HLDA)", name, n_after_hlda));
  endtask
  task automatic sec_lock();
    program_load({8'hF0, 8'hF3, 8'hA5, 8'hF4}, 4);                   lock_case("LOCK REP MOVSW", "LLLLL-");
    program_load({8'hF0, 8'hF3, 8'hA4, 8'hF4}, 4);                   lock_case("LOCK REP MOVSB", "LLLLL-");
    program_load({8'hF0, 8'hF3, 8'h6D, 8'hF4}, 4);                   lock_case("LOCK REP INSW", "LLLLL-");
    program_load({8'hF0, 8'hF3, 8'h6E, 8'hF4}, 4);                   lock_case("LOCK REP OUTSB", "LLLLL-");
    program_load({8'hF0, 8'hF3, 8'hA5, 8'hF4}, 4); r_si = 16'h0401; r_di = 16'h0601; go(0);
    check(halted && locks == "LLLLLLLLLLL-", $sformatf("LOCK REP MOVSW, odd addresses: LOCK %s", locks));
    program_load({8'hF0, 8'hA5, 8'hF4}, 3); go(0);
    check(halted && locks == "L-", $sformatf("LOCK MOVSW: LOCK %s", locks));
    program_load({8'hF3, 8'hA5, 8'hF4}, 3); go(0);
    check(halted && locks == "------", $sformatf("REP MOVSW: LOCK %s", locks));
    program_load({8'hF0, 8'hF3, 8'hAB, 8'hF4}, 4); go(0);
    check(halted && locks == "---", $sformatf("LOCK REP STOSW: LOCK %s (SST)", locks));
    program_load({8'hF0, 8'hF3, 8'hA7, 8'hF4}, 4); go(0);
    check(halted && locks == "L-L-L-", $sformatf("LOCK REPE CMPSW: LOCK %s (SST)", locks));
  endtask

  // Internal reset (HWR 3-67; DS 3-65, 3-91): the first bus cycle at least 19
  // processor clocks after RESET falls, whatever the phase of cpu_ce_i; NMI not
  // recognized before; HOLD may come after 17 clocks
  task automatic sec_reset();
    int t0, t1, tn;
    bit nmi_seen;
    for (int ph = 0; ph < CE_DIV; ph++) for (int m = 0; m < 3; m++) begin
      program_load(0, 0);
      test_load <= 1'b0; run <= 1'b1; hold <= 1'b0; nmi <= 1'b0; reset_n <= 1'b0;
      repeat (20) wait_ce();
      repeat (ph) @(posedge clk);
      reset_n <= 1'b1;
      t1 = -1; tn = -1; nmi_seen = 0; t0 = -1;
      for (int f = 1; f < 200 * CE_DIV; f++) begin
        @(posedge clk);
        if (m == 1) nmi <= (f >= 5 * CE_DIV && f < 9 * CE_DIV);
        if (m == 2) begin
          if (f == 17 * CE_DIV) hold <= 1'b1;
          if (f == 40 * CE_DIV) hold <= 1'b0;
        end
        // the level after this clock edge
        #1;
        if (hlda && tn < 0) tn = f;
        if (bus_valid && t1 < 0) begin
          t1 = f;
          if (bus_addr != 24'hFFFFF0 || bus_kind != 3'd0) t1 = -2;
        end
        if (bus_valid && bus_kind == 3'd1) nmi_seen = 1;
      end
      if (m == 0) check(t1 >= 19 * CE_DIV + 1 && t1 <= 20 * CE_DIV + 1,
                        $sformatf("phase %0d: first fetch at FFFFF0h %0d fabric clocks after RESET (19 processor clocks are %0d)", ph, t1 - 1, 19 * CE_DIV));
      if (m == 1) check(t1 >= 19 * CE_DIV + 1 && !nmi_seen, $sformatf("phase %0d: an NMI pulse during the internal reset is not recognized", ph));
      if (m == 2) check(tn >= 0 && tn < 40 * CE_DIV && t1 > 40 * CE_DIV,
                        $sformatf("phase %0d: HOLD 17 clocks after RESET is granted, the first fetch follows it (HLDA %0d, fetch %0d)", ph, tn, t1));
    end
    nmi <= 1'b0; hold <= 1'b0;
  endtask

  initial begin
    repeat (4) wait_ce();
    sec_step();
    sec_stack();
    sec_table();
    sec_lock();
    sec_reset();
    $display("RESULT %s", fails == 0 ? "PASS" : "FAIL");
    $finish;
  end
endmodule

`default_nettype wire
