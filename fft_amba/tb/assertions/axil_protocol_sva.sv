// axil_protocol_sva.sv -- standalone AXI4-Lite protocol checker.
//
// Project 2 deliverable reused by Project 3 on every interconnect port.
// Bind it to either side of a link; it only observes.
//
// Checks (posedge clk, disabled while rst_n is low):
//   Handshake stability on all five channels:
//     xVALID stays high until xREADY, and the payload (AWADDR/AWPROT,
//     WDATA/WSTRB, BRESP, ARADDR/ARPROT, RDATA/RRESP) is stable meanwhile.
//   No X/Z on any VALID after reset (vacuous in 2-state simulators).
//   Response accounting ("one response per accepted request, none without
//   one"):
//     BVALID only while at least one accepted AW and one accepted W are
//       still unanswered;  RVALID only while an accepted AR is unanswered;
//     the number of unanswered requests never exceeds MAX_OUTSTANDING.
// Counters (accepted requests, responses) are exposed for the testbench.

module axil_protocol_sva #(
  parameter int    ADDR_W          = 32,
  parameter int    DATA_W          = 32,
  parameter int    MAX_OUTSTANDING = 16,
  parameter string NAME            = "axil"
) (
  input logic                clk,
  input logic                rst_n,
  input logic [ADDR_W-1:0]   awaddr,
  input logic [2:0]          awprot,
  input logic                awvalid,
  input logic                awready,
  input logic [DATA_W-1:0]   wdata,
  input logic [DATA_W/8-1:0] wstrb,
  input logic                wvalid,
  input logic                wready,
  input logic [1:0]          bresp,
  input logic                bvalid,
  input logic                bready,
  input logic [ADDR_W-1:0]   araddr,
  input logic [2:0]          arprot,
  input logic                arvalid,
  input logic                arready,
  input logic [DATA_W-1:0]   rdata,
  input logic [1:0]          rresp,
  input logic                rvalid,
  input logic                rready
);
  // ---------------- handshake stability ----------------
  a_aw_hold: assert property (@(posedge clk) disable iff (!rst_n)
      (awvalid && !awready) |=> (awvalid && $stable(awaddr) && $stable(awprot)))
    else sva_pkg::report(NAME, "AW: valid dropped or payload changed before AWREADY");
  a_w_hold: assert property (@(posedge clk) disable iff (!rst_n)
      (wvalid && !wready) |=> (wvalid && $stable(wdata) && $stable(wstrb)))
    else sva_pkg::report(NAME, "W: valid dropped or payload changed before WREADY");
  a_b_hold: assert property (@(posedge clk) disable iff (!rst_n)
      (bvalid && !bready) |=> (bvalid && $stable(bresp)))
    else sva_pkg::report(NAME, "B: valid dropped or payload changed before BREADY");
  a_ar_hold: assert property (@(posedge clk) disable iff (!rst_n)
      (arvalid && !arready) |=> (arvalid && $stable(araddr) && $stable(arprot)))
    else sva_pkg::report(NAME, "AR: valid dropped or payload changed before ARREADY");
  a_r_hold: assert property (@(posedge clk) disable iff (!rst_n)
      (rvalid && !rready) |=> (rvalid && $stable(rdata) && $stable(rresp)))
    else sva_pkg::report(NAME, "R: valid dropped or payload changed before RREADY");

  a_known: assert property (@(posedge clk) disable iff (!rst_n)
      !$isunknown({awvalid, wvalid, bvalid, arvalid, rvalid}))
    else sva_pkg::report(NAME, "VALID is X/Z after reset");

  // ---------------- response accounting ----------------
  // Unanswered accepted requests, counted from earlier edges.
  int aw_open, w_open, ar_open;
  int unsigned n_aw, n_w, n_b, n_ar, n_r;

  always @(posedge clk) begin
    if (!rst_n) begin
      aw_open <= 0; w_open <= 0; ar_open <= 0;
    end else begin
      aw_open <= aw_open + int'(awvalid && awready) - int'(bvalid && bready);
      w_open  <= w_open  + int'(wvalid && wready)   - int'(bvalid && bready);
      ar_open <= ar_open + int'(arvalid && arready) - int'(rvalid && rready);
      if (awvalid && awready) n_aw++;
      if (wvalid && wready)   n_w++;
      if (bvalid && bready)   n_b++;
      if (arvalid && arready) n_ar++;
      if (rvalid && rready)   n_r++;
    end
  end

  a_b_after_req: assert property (@(posedge clk) disable iff (!rst_n)
      bvalid |-> (aw_open > 0 && w_open > 0))
    else sva_pkg::report(NAME, "BVALID without an accepted, unanswered AW and W");
  a_r_after_req: assert property (@(posedge clk) disable iff (!rst_n)
      rvalid |-> (ar_open > 0))
    else sva_pkg::report(NAME, "RVALID without an accepted, unanswered AR");
  a_bound: assert property (@(posedge clk) disable iff (!rst_n)
      (aw_open <= MAX_OUTSTANDING && w_open <= MAX_OUTSTANDING &&
       ar_open <= MAX_OUTSTANDING && aw_open >= 0 && w_open >= 0 && ar_open >= 0))
    else sva_pkg::report(NAME, "outstanding-request count out of range");
endmodule : axil_protocol_sva
