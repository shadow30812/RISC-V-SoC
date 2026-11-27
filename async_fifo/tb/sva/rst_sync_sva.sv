// rst_sync_sva.sv -- reset synchronizer checks (simulation only).
//
//   a_assert_async  when arst_n falls, rst_n is low in the same time step
//                   (no clock needed: asynchronous assertion)
//   a_release_sync  rst_n rises only at a rising edge of clk (synchronous
//                   release), and only after arst_n has been high for
//                   STAGES consecutive edges
// Implemented with event-driven immediate checks because both rules relate
// an asynchronous event to the clock, which a clocked SVA property cannot
// express directly. Counted in sva_stats_pkg like the concurrent properties.

`timescale 1ns / 100fs
`default_nettype none

module rst_sync_sva #(
    parameter int unsigned STAGES = 2
) (
    input logic clk,
    input logic arst_n,
    input logic rst_n
);
  realtime     t_last_edge;
  int unsigned edges_high;  // consecutive clk edges with arst_n high
  longint unsigned releases;

  initial begin
    t_last_edge = -1.0;
    edges_high  = 0;
    releases    = 0;
    sva_stats_pkg::add_props(2);
  end

  always @(posedge clk) begin
    t_last_edge = $realtime;
    if (arst_n) begin
      if (edges_high < STAGES + 1) edges_high = edges_high + 1;
    end else edges_high = 0;
  end

  always @(negedge arst_n) begin
    #0.1ps;  // let the asynchronous clear (a non-blocking update) land
    sva_stats_pkg::n_evals += 1;
    a_assert_async : assert (rst_n == 1'b0)
    else sva_pkg::report("rst_sync_sva", "rst_n still high after arst_n fell");
  end

  // Time 0 is power-up initialization of the chain by the testbench, not a
  // release, and is skipped
  always @(posedge rst_n)
    if ($realtime != 0) begin
      sva_stats_pkg::n_evals += 1;
      releases++;
      a_release_sync : assert ($realtime == t_last_edge && edges_high >= STAGES)
      else
        sva_pkg::report("rst_sync_sva", $sformatf(
                        "rst_n released at %0t, not %0d edges after arst_n release (last edge %0t)",
                        $realtime, STAGES, t_last_edge));
    end
endmodule : rst_sync_sva

`default_nettype wire
