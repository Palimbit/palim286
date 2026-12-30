// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (c) 2026 rtzor (Palimbit)
//
// HOLD in the benches: with HOLD_TEST the source and checker of
// sim/hold_agent.sv on the CPU instance dut, else HOLD tied low and READY
// left alone (hold_ready = 1). Included before the instance; the bench
// names are those of the CPU contract. HOLD_PEACK: the PEACK# signal.
logic hold, hlda, hold_ready;
`ifdef HOLD_TEST
hold_agent u_hold (
  .clk(clk), .ce(cpu_ce), .rst(!reset_n), .run(run), .hold_x(1'b0), .hold(hold), .ready_o(hold_ready),
  .hlda(hlda), .bus_valid(bus_valid), .bus_phase(bus_phase), .bus_be(bus_be), .bus_kind(bus_kind),
  .bus_addr(bus_addr), .bus_wdata(bus_wdata), .lock(lock), .peack(!dut.peack_n_o), .ready(ready),
  .retired(retired), .inta_valid(inta_valid), .inta_ready(dut.inta_ready_i), .inta_cycle(inta_cycle),
  .split(dut.u_bus.c_split && !dut.u_bus.c_second && bus_valid), .ia_pend(dut.dc_hold), .flush(dut.flush)
);
`else
assign hold = 1'b0;
assign hold_ready = 1'b1;
`endif
