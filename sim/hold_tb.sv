// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (c) 2026 rtzor (Palimbit)
//
// Bus hold bench (spec/bus.md, "Hold", H1-H9). Real mode programs; each one
// runs once without HOLD and then with HOLD raised at every processor clock
// of the run, and once with HOLD raised again as soon as HLDA has fallen.
// The checker of sim/hold_agent.sv follows every clock; the data cycles, the
// registers and the memory must be those of the run without HOLD. Programs:
// words at odd addresses with wait states, XCHG with memory, LOCK and
// LOCK REP MOVS, REP MOVS and REP STOS, jumps and an interrupt through INT,
// register instructions (they retire from the queue in Th), I/O, a halt
// ended by INTR (the INTA pair), and data channel transfers with the 80287
// model. Then directed checks: the clocks of a grant and of a release, a
// HOLD withdrawn before HLDA, HOLD against an INTR of the same clock.
// Needs +npx. Prints PASS or FAIL lines, a final RESULT.

`timescale 1ns/1ps
`default_nettype none

module hold_tb #(parameter int COMPACT_CPU = 0, CE_DIV = 2);
  logic clk = 1'b0;
  always #5 clk = ~clk;
  logic [7:0] ce_count = 0;
  logic cpu_ce;
  always_ff @(posedge clk) ce_count <= (ce_count == CE_DIV - 1) ? 8'd0 : ce_count + 8'd1;
  assign cpu_ce = (ce_count == CE_DIV - 1);

  logic reset_n = 1'b0, run = 1'b0, test_load = 1'b0, intr = 1'b0, hold = 1'b0, inta_ready;
  logic [127:0] regs, stop_debug;
  logic [63:0] segments;
  logic [23:0] csbase, bus_addr;
  logic [15:0] ip, flags, bus_wdata, bus_rdata, mem_rdata, npx_rdata;
  logic halted, fault, retired, lock, shutdown, drain_ready, prot, timing_overrun;
  logic [31:0] retired_count;
  logic bus_valid, ready, inta_valid, inta_cycle, tdo, trace_frozen, hlda, hold_o, agent_ready;
  logic [1:0] bus_phase, bus_be;
  logic [2:0] bus_kind;
  logic [6:0] trace_count;
  logic [7:0] fault_opcode;
  logic busy_n, error_n, pereq, peack_n, npx_rsel;
  int ce;

  pcs286_palim286 #(.COMPACT_CPU(COMPACT_CPU)) dut (
    .clk_i(clk), .reset_n_i(reset_n), .cpu_ce_i(cpu_ce), .run_i(run),
    .test_load_i(test_load),
    // DI 0430, SI 0420, BP 0, SP 1000, BX 1234, DX 0060, CX 5, AX A55A
    .test_regs_i({16'h0430, 16'h0420, 16'd0, 16'h1000, 16'h1234, 16'h0060, 16'd5, 16'hA55A}),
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
    .busy_n_i(busy_n), .error_n_i(error_n), .pereq_i(pereq), .peack_n_o(peack_n),
    .hold_i(hold), .hlda_o(hlda)
  );

  npx287_model npx (
    .clk(clk), .ce(cpu_ce), .rst(!reset_n), .cnum(ce),
    .bus_valid(bus_valid), .bus_phase(bus_phase), .bus_kind(bus_kind), .bus_addr(bus_addr),
    .bus_wdata(bus_wdata), .ready(ready), .rsel(npx_rsel), .rdata(npx_rdata),
    .peack_n(peack_n), .busy_n(busy_n), .error_n(error_n), .pereq(pereq)
  );

  hold_agent #(.EXT(1'b1)) agent (
    .clk(clk), .ce(cpu_ce), .rst(!reset_n), .run(run), .hold_x(hold), .hold(hold_o), .ready_o(agent_ready),
    .hlda(hlda), .bus_valid(bus_valid), .bus_phase(bus_phase), .bus_be(bus_be), .bus_kind(bus_kind),
    .bus_addr(bus_addr), .bus_wdata(bus_wdata), .lock(lock), .peack(!peack_n), .ready(ready),
    .retired(retired), .inta_valid(inta_valid), .inta_ready(inta_ready), .inta_cycle(inta_cycle),
    .split(dut.u_bus.c_split && !dut.u_bus.c_second && bus_valid), .ia_pend(dut.dc_hold), .flush(dut.flush)
  );

  // ---------------------------------------------------------------- memory
  bit [7:0] mem [0:8191];
  int waits;                                   // wait states of every cycle
  int wcnt = 0;
  always_ff @(posedge clk) if (cpu_ce) wcnt <= (bus_valid && bus_phase == 2'd2 && !ready) ? wcnt + 1 : 0;
  assign ready = bus_kind < 3'd5 && wcnt >= waits;
  always @(bus_valid or bus_phase or bus_kind or bus_addr) begin
    mem_rdata = 16'hFFFF;
    if (bus_valid && bus_phase == 2'd2 && (bus_kind == 3'd0 || bus_kind == 3'd1))
      mem_rdata = {mem[{bus_addr[12:1], 1'b1}], mem[{bus_addr[12:1], 1'b0}]};
  end
  assign bus_rdata = npx_rsel ? npx_rdata : mem_rdata;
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

  // -------------------------------------------------------------- programs
  localparam int NP = 8;
  function automatic string pname(input int p);
    case (p)
      0: return "odd words";
      1: return "XCHG with memory";
      2: return "LOCK MOVS";
      3: return "REP MOVS, REP STOS";
      4: return "jumps, CALL, INT";
      5: return "register instructions, I/O";
      6: return "halt, INTR";
      default: return "data channel";
    endcase
  endfunction

  task automatic program_load(input int p);
    logic [8*48-1:0] c;
    int n;
    for (int i = 0; i < 8192; i++) mem[i] = 8'h00;
    for (int i = 0; i < 64; i++) mem[16'h0400 + i] = 8'h30 + i[7:0];
    mem[16'h0021] = 8'h02;                                  // vector 08h: 0000:0200
    mem[16'h0200] = 8'hA3; mem[16'h0201] = 8'h00; mem[16'h0202] = 8'h06;  // MOV [0600],AX
    mem[16'h0203] = 8'hF4;                                                // HLT
    case (p)
      0: begin n = 14; c = {8'hA1, 16'h0104, 8'hA3, 16'h1104, 8'h8B, 8'h1E, 16'h2004, 8'h40, 8'hA3, 8'h13, 8'h04}; end
      1: begin n = 13; c = {8'h87, 8'h06, 16'h0004, 8'h87, 8'h1E, 16'h0504, 8'h40, 8'h86, 8'h06, 16'h0904}; end
      2: begin n = 10; c = {8'hF0, 8'hA5, 8'h46, 8'hB9, 16'h0300, 8'hF0, 8'hF3, 8'hA5, 8'h40}; end
      3: begin n = 9;  c = {8'hF3, 8'hA5, 8'h40, 8'hB9, 16'h0400, 8'hF3, 8'hAB, 8'h40}; end
      // JMP +2; (2 bytes); CALL 0120; MUL BX; INC AX; INT 8 (the handler ends
      // the run); 0120: PUSH AX; POP BX; LOCK RET (its read is locked to the
      // fetch at the target, no data cycle follows)
      4: begin n = 12; c = {8'hEB, 8'h02, 8'h90, 8'h90, 8'hE8, 16'h1900, 8'hF7, 8'hE3, 8'h40, 8'hCD, 8'h08}; end
      // MUL BX; SHL AX,5; INC; IN AX,DX; OUT DX,AL; ADD
      5: begin n = 13; c = {8'hF7, 8'hE3, 8'hC1, 8'hE0, 8'h05, 8'h41, 8'h42, 8'h4A, 8'hED, 8'hEE, 8'h01, 8'hC3, 8'h41}; end
      6: begin n = 2;  c = {8'h41, 8'hF4}; end
      // FLD qword [0401]; WAIT; FSTP dword [0410]; WAIT; MOV AX,[0410]
      default: begin n = 13; c = {8'hDD, 8'h06, 16'h0104, 8'h9B, 8'hD9, 8'h1E, 16'h1004, 8'h9B, 8'hA1, 16'h1004}; end
    endcase
    // the words of the constants above are written low byte first
    for (int i = 0; i < n; i++) mem[16'h0100 + i] = c[8 * (n - 1 - i) +: 8];
    mem[16'h0100 + n] = 8'hF4;
    mem[16'h0120] = 8'h50; mem[16'h0121] = 8'h5B; mem[16'h0122] = 8'hF0; mem[16'h0123] = 8'hC3;
  endtask

  // --------------------------------------------------------------- one run
  // HOLD rises at clock h_at for h_len clocks of HLDA; again: it rises again
  // each time HLDA has fallen. INTR rises at clock i_at.
  string cyc [$];
  string ref_cyc [$];
  logic [127:0] ref_regs;
  bit [7:0] ref_mem [0:8191];
  int run_len, n_data, max_data, ts_after;
  bit run_ok;
  task automatic run_one(input int p, input int h_at, input int h_len, input bit again, input int i_at);
    int left, since, low;
    bit seen, lk0, pk0;
    program_load(p);
    cyc.delete();
    hold <= 1'b0; intr <= 1'b0; run <= 1'b0; reset_n <= 1'b0; test_load <= 1'b0;
    repeat (3) wait_ce();
    reset_n <= 1'b1;
    wait_ce();
    test_load <= 1'b1;
    wait_ce();
    test_load <= 1'b0; run <= 1'b1;
    left = h_len; seen = 0; since = 0; max_data = 0; low = -1; run_ok = 0;
    for (ce = 0; ce < 6000; ce++) begin
      wait_ce();
      if (ce == i_at) intr <= 1'b1;
      if (inta_valid && inta_cycle) intr <= 1'b0;
      if (low >= 0) begin
        low++;
        if (bus_valid && bus_phase == 2'd1) begin
          if (low < ts_after) ts_after = low;
          low = -1;
        end
      end
      if (h_at >= 0 && ce == h_at) hold <= 1'b1;
      if (hold && hlda) begin
        seen = 1;
        if (since > max_data) max_data = since;
        since = 0;
        left--;
        if (left <= 0) begin hold <= 1'b0; left = h_len; low = -1; end
      end
      if (hlda && !hold && low < 0) low = 0;
      if (again && seen && !hold && !hlda && low != 0) hold <= 1'b1;
      if (bus_valid && bus_phase == 2'd1) begin lk0 = lock; pk0 = !peack_n; end
      if (bus_valid && bus_phase == 2'd2 && (ready || bus_kind >= 3'd5)) begin
        if (bus_kind != 3'd0) begin
          since++;
          cyc.push_back($sformatf("%0d %06h %0d %04h %0d %0d", bus_kind, bus_addr, bus_be,
                        (bus_kind == 3'd2 || bus_kind == 3'd4) ? bus_wdata : 16'h0, lk0, pk0));
        end
        if (bus_kind == 3'd2) begin
          if (bus_be[0]) mem[{bus_addr[12:1], 1'b0}] = bus_wdata[7:0];
          if (bus_be[1]) mem[{bus_addr[12:1], 1'b1}] = bus_wdata[15:8];
        end
      end
      if (halted && !hold && !hlda && !bus_valid && ce > h_at && (i_at < 0 || ip == 16'h0204)) begin run_ok = 1; break; end
    end
    run_len = ce; n_data = cyc.size();
  endtask

  function automatic bit same_as_ref();
    if (!run_ok || cyc.size() != ref_cyc.size() || regs != ref_regs) return 0;
    for (int i = 0; i < cyc.size(); i++) if (cyc[i] != ref_cyc[i]) return 0;
    for (int i = 0; i < 8192; i++) if (mem[i] != ref_mem[i]) return 0;
    return 1;
  endfunction

  initial begin
    int diff, n, g0, th0, f0, i_at, t_h, t_a;
    string first;
    repeat (4) wait_ce();
    ts_after = 1000;
    for (int p = 0; p < NP; p++) for (waits = 0; waits < 2; waits++) begin
      i_at = (p == 6) ? 40 : -1;
      run_one(p, -1, 0, 0, i_at);
      check(run_ok, $sformatf("%s, %0d wait: runs to HLT without HOLD (%0d clocks, %0d data cycles)", pname(p), waits, run_len, n_data));
      ref_cyc = cyc; ref_regs = regs; n = run_len;
      for (int i = 0; i < 8192; i++) ref_mem[i] = mem[i];
      diff = 0; f0 = agent.fails; g0 = agent.grants; first = "";
      for (int k = 0; k < n; k++) begin
        run_one(p, k, 1 + k % 4, 0, i_at);
        if (!same_as_ref()) begin diff++; if (first == "") first = $sformatf(", first at %0d", k); end
      end
      check(diff == 0 && agent.fails == f0 && agent.grants - g0 == n,
            $sformatf("%s, %0d wait: HOLD at each of %0d clocks: %0d grants, %0d runs differ%s, %0d rule errors",
                      pname(p), waits, n, agent.grants - g0, diff, first, agent.fails - f0));
      f0 = agent.fails; g0 = agent.grants; th0 = agent.th_retired;
      run_one(p, 0, 2, 1, i_at);
      check(same_as_ref() && agent.fails == f0,
            $sformatf("%s, %0d wait: HOLD always up again: %0d grants, %0d rule errors", pname(p), waits, agent.grants - g0, agent.fails - f0));
      // a repeated string gives the bus after each of its cycles
      if (p == 3) check(max_data == 1, $sformatf("REP MOVS, REP STOS: %0d data cycle between two grants", max_data));
      // the instructions of the queue run and retire in Th
      if (p == 5) check(agent.th_retired > th0, $sformatf("%0d instructions retired in Th", agent.th_retired - th0));
    end
    // seen at the clock edge that ends the Ts
    check(ts_after == 3, $sformatf("a waiting cycle starts its Ts %0d clocks after HOLD is sampled low", ts_after - 1));

    // idle bus (halt): the clocks of a grant and of a release
    waits = 0;
    run_one(6, -1, 0, 0, -1);
    repeat (5) wait_ce();
    hold <= 1'b1; t_h = 0;
    do begin wait_ce(); t_h++; end while (!hlda && t_h < 50);
    repeat (3) wait_ce();
    hold <= 1'b0; t_a = 0;
    do begin wait_ce(); t_a++; end while (hlda && t_a < 50);
    // counted to the clock edge that ends the first state with the new level
    check(t_h == 4 && t_a == 3, $sformatf("idle bus: HLDA %0d clocks after the sample of HOLD, low %0d clock after the sample of its fall", t_h - 2, t_a - 2));
    // withdrawn before HLDA: no grant
    repeat (5) wait_ce();
    g0 = agent.grants;
    hold <= 1'b1; wait_ce();
    hold <= 1'b0;
    repeat (10) wait_ce();
    check(agent.grants == g0 && halted, "HOLD withdrawn before HLDA: no grant");

    // HOLD and INTR around the same clock in halt: whichever goes first, the
    // INTA pair is whole and both are served (the checker)
    run_one(6, -1, 0, 0, 40);
    ref_cyc = cyc; ref_regs = regs;
    for (int i = 0; i < 8192; i++) ref_mem[i] = mem[i];
    diff = 0; f0 = agent.fails; g0 = agent.grants;
    for (int k = 30; k < 75; k++) begin
      run_one(6, k, 20, 0, 40);
      if (!same_as_ref()) diff++;
    end
    check(diff == 0 && agent.fails == f0 && agent.grants - g0 == 45,
          $sformatf("HOLD for 20 clocks around an INTR in halt: %0d grants, %0d runs differ, %0d rule errors", agent.grants - g0, diff, agent.fails - f0));
    check(agent.fails == 0, "hold rules");
    check(agent.lat_min == 2, $sformatf("shortest HOLD sample to HLDA: %0d clocks", agent.lat_min));
    $display("LATENCY min %0d max %0d, outside locked runs max %0d (0 and 1 wait state)", agent.lat_min, agent.lat_max, agent.free_max);
    $display("RESULT %s", fails == 0 ? "PASS" : "FAIL");
    $finish;
  end
endmodule

`default_nettype wire
