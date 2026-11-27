// mmio2axil_sva.sv -- checks of the MMIO contract at the bridge (simulation only).
//
// Bound into every mmio2axil instance. It checks the requester's side of the
// contract the bridge relies on (docs/architecture.md section 4), so the same
// checks run against the behavioural driver in the unit bench and against
// rv32i_core in the SoC:
//   C1  while a transaction is in progress (bridge state != IDLE) mmio_req
//       stays high and address, direction and store data stay unchanged
//   and the bridge's own promise:
//       mmio_ready is a single-cycle pulse, and it is high only in DONE.
// The exactly-once count (one AR, or one AW + one W, per instruction) needs
// to know when an instruction retires, so it is checked by the benches.

`default_nettype none

module mmio2axil_sva (
  input wire logic        clk,
  input wire logic        rst_n,
  input wire logic        mmio_req,
  input wire logic        mmio_wr_en,
  input wire logic [31:0] mmio_addr,
  input wire logic [31:0] mmio_wdata,
  input wire logic        mmio_ready,
  input wire logic [ 1:0] state,
  input wire logic [31:0] addr_q,
  input wire logic        write_q,
  input wire logic [31:0] wdata_q
);
  localparam logic [1:0] IDLE = 2'd0, DONE = 2'd3;

  a_req_held: assert property (@(posedge clk) disable iff (!rst_n)
      (state != IDLE) |-> mmio_req)
    else sva_pkg::report("mmio2axil_sva", "mmio_req dropped before mmio_ready (C1)");

  a_req_stable: assert property (@(posedge clk) disable iff (!rst_n)
      (state != IDLE) |-> (mmio_addr == addr_q && mmio_wr_en == write_q))
    else sva_pkg::report("mmio2axil_sva", "MMIO address or direction changed during a transaction (C1)");

  a_wdata_stable: assert property (@(posedge clk) disable iff (!rst_n)
      (state != IDLE && write_q) |-> (mmio_wdata == wdata_q))
    else sva_pkg::report("mmio2axil_sva", "MMIO store data changed during a transaction (C1)");

  a_ready_pulse: assert property (@(posedge clk) disable iff (!rst_n)
      mmio_ready |=> !mmio_ready)
    else sva_pkg::report("mmio2axil_sva", "mmio_ready high for more than one cycle");

  a_ready_in_done: assert property (@(posedge clk) disable iff (!rst_n)
      mmio_ready |-> (state == DONE))
    else sva_pkg::report("mmio2axil_sva", "mmio_ready outside DONE");
endmodule

bind mmio2axil mmio2axil_sva u_mmio2axil_sva (
    .clk(clk), .rst_n(rst_n), .mmio_req(mmio_req), .mmio_wr_en(mmio_wr_en), .mmio_addr(mmio_addr),
    .mmio_wdata(mmio_wdata), .mmio_ready(mmio_ready), .state(state), .addr_q(addr_q),
    .write_q(write_q), .wdata_q(m_axil_wdata));

`default_nettype wire
