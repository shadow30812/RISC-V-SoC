// axis_protocol_sva.sv -- AXI4-Stream protocol checker.
//
// Specification owner: Project 1 (async_fifo, tb/sva/axis_protocol_sva.sv).
// Project 1 has not delivered this file yet, and this workspace may not
// modify that repository, so it is implemented here to Project 1's
// published specification and must move to Project 1 unchanged (Project 2
// then takes it from Project 1's v1.0 tag; see docs/verification.md).
//
// Rules checked (sampled on posedge clk, disabled while rst_n is low):
//   1. payload stable while TVALID && !TREADY  (TDATA, TLAST)
//   2. TVALID not withdrawn before the handshake
//   3. no X/Z on TVALID after reset  (meaningful in 4-state simulators;
//      vacuous in 2-state ones)
//   4. TLAST only with TVALID
// Failures increment sva_pkg::fail_count.

module axis_protocol_sva #(
  parameter int    W    = 32,
  parameter string NAME = "axis"
) (
  input logic         clk,
  input logic         rst_n,
  input logic         tvalid,
  input logic         tready,
  input logic [W-1:0] tdata,
  input logic         tlast
);
  a_stable: assert property (@(posedge clk) disable iff (!rst_n)
      (tvalid && !tready) |=> ($stable(tdata) && $stable(tlast)))
    else sva_pkg::report(NAME, "payload changed while TVALID && !TREADY");

  a_hold: assert property (@(posedge clk) disable iff (!rst_n)
      (tvalid && !tready) |=> tvalid)
    else sva_pkg::report(NAME, "TVALID withdrawn before handshake");

  a_known: assert property (@(posedge clk) disable iff (!rst_n)
      !$isunknown(tvalid))
    else sva_pkg::report(NAME, "TVALID is X/Z after reset");

  a_last: assert property (@(posedge clk) disable iff (!rst_n)
      tlast |-> tvalid)
    else sva_pkg::report(NAME, "TLAST asserted without TVALID");

  // handshake counter (coverage / sanity)
  int unsigned beats = 0;
  always @(posedge clk) if (rst_n && tvalid && tready) beats++;
endmodule : axis_protocol_sva
