// Reset synchronizer: asynchronous assertion, STAGES-deep synchronous release


// rst_sync.sv Microarchitecture (STAGES >= 2)
//
//          1'b1
//           |
//           v
//      +-------+        +-------+                 +-------+
//      | D   Q |------->| D   Q |--- . . . ------>| D   Q |-----> rst_n
//      |   >   |        |   >   |                 |   >   |      (to the clk domain)
//      | CLR   |        | CLR   |                 | CLR   |
//      +---+---+        +---+---+                 +---+---+
//          |                |                         |
// clk  ----+----------------+--------------- . . . ---+
// arst_n --+----------------+--------------- . . . ---+   (asynchronous clear)
//
//   Assertion: arst_n low clears every flop at once, with no clock needed, so
//   the domain enters reset immediately even if its clock is stopped.
//   Release:   arst_n rising is an asynchronous event; a 1 is shifted in and
//   reaches rst_n after STAGES rising edges of clk. The first flop may go
//   metastable if arst_n rises inside its recovery/removal window; the
//   remaining stages give it time to resolve (same reasoning as cdc_sync).
//   rst_n therefore always rises just after a clk edge, so every flop it
//   resets sees removal timing that STA can check.
//
//   Use one instance per clock domain, all fed from the same external reset.


`default_nettype none

module rst_sync #(
    parameter int unsigned STAGES = 2  // Number of release flops (>= 2)
) (
    input  wire logic clk,     // Destination clock
    input  wire logic arst_n,  // Asynchronous active-low reset (any source)
    output      logic rst_n    // Async-asserted, sync-released reset for the clk domain
);

  // Pre-runtime check
  initial
    if (STAGES < 2)
      $fatal("[RST_SYNC_ERR] Reset synchronizer depth STAGES must be >= 2. Current: %0d", STAGES);

  (*ASYNC_REG = "TRUE" *)
  // Keep the chain together and out of SRLs
  (*dont_touch = "true" *)
  logic [STAGES-1:0] sync_chain;

  always_ff @(posedge clk or negedge arst_n) begin
    if (!arst_n) sync_chain <= '0;
    else sync_chain <= {sync_chain[STAGES-2:0], 1'b1};
  end

  assign rst_n = sync_chain[STAGES-1];

endmodule

`default_nettype wire
