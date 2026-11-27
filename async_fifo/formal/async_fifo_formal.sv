// async_fifo_formal.sv -- formal properties for SymbiYosys (multiclock BMC)
//
// Attached to async_fifo with bind, so the RTL contains no formal code. Both
// clocks, both resets and every data/control input are free inputs of the
// top: in multiclock mode every solver step may toggle any of them, so the
// clocks have no frequency or phase relationship at all, which is a stronger
// statement than any simulation clock ratio.
//
// Assumptions (the only ones)
//   - both resets are asserted in the first step (the FIFO starts reset)
//   - once a reset is released it stays released (no mid-run reset; reset
//     during traffic is covered by simulation)
//
// Assertions
//   P1 no overflow / no underflow: the true occupancy wptr_bin - rptr_bin
//      (mod 2^(N+1)) never exceeds 2^N. An overflow drives it to 2^N + 1, an
//      underflow wraps it to 2^(N+1) - 1; both violate the bound.
//   P2 Gray one-bit change: each Gray pointer differs from its value at the
//      previous edge of its own clock in at most one bit.
//   P3 ordering (tracked word): f_ptr is an arbitrary constant pointer value.
//      The word written when wptr_bin == f_ptr is captured; when the reader
//      pops at rptr_bin == f_ptr, (a) that word must have been written and
//      not yet read, and (b) rdata must equal it. Because f_ptr is arbitrary,
//      this covers every position of the stream, i.e. no loss, duplication,
//      corruption or reordering.

`default_nettype none

module async_fifo_formal #(
    parameter int unsigned DATA_WIDTH = 4,
    parameter int unsigned ADDR_WIDTH = 2
) (
    input wire logic                  wclk,
    input wire logic                  wrst_n,
    input wire logic                  winc,
    input wire logic                  wfull,
    input wire logic [DATA_WIDTH-1:0] wdata,
    input wire logic [  ADDR_WIDTH:0] wptr_bin,
    input wire logic [  ADDR_WIDTH:0] wptr_gray,
    input wire logic                  rclk,
    input wire logic                  rrst_n,
    input wire logic                  rinc,
    input wire logic                  rempty,
    input wire logic [DATA_WIDTH-1:0] rdata,
    input wire logic [  ADDR_WIDTH:0] rptr_bin,
    input wire logic [  ADDR_WIDTH:0] rptr_gray
);
  localparam logic [ADDR_WIDTH:0] DEPTH = (ADDR_WIDTH + 1)'(1) << ADDR_WIDTH;

  // ------------------------------------------------------------ assumptions
  // Per-domain "before the first edge" flags: each reset is held asserted until
  // the first edge of its own clock, so every asynchronously reset flop starts
  // from its reset value (registers otherwise start arbitrary in the solver)
  logic f_winit = 1'b1, f_rinit = 1'b1;
  always @(posedge wclk) f_winit <= 1'b0;
  always @(posedge rclk) f_rinit <= 1'b0;
  always @(*) begin
    if (f_winit) assume (!wrst_n);
    if (f_rinit) assume (!rrst_n);
  end

  logic f_wrel = 1'b0, f_rrel = 1'b0;
  always @(posedge wclk) if (wrst_n) f_wrel <= 1'b1;
  always @(posedge rclk) if (rrst_n) f_rrel <= 1'b1;
  always @(*) begin
    if (f_wrel) assume (wrst_n);
    if (f_rrel) assume (rrst_n);
  end

  // ------------------------------------------- P1: occupancy (overflow/underflow)
  logic [ADDR_WIDTH:0] f_occ;
  assign f_occ = wptr_bin - rptr_bin;
  always @(*) if (wrst_n && rrst_n) p1_occupancy : assert (f_occ <= DEPTH);

  // ------------------------------------------------ P2: Gray one-bit change
  logic [ADDR_WIDTH:0] f_wg_prev = '0, f_rg_prev = '0;
  always @(posedge wclk) f_wg_prev <= wptr_gray;
  always @(posedge rclk) f_rg_prev <= rptr_gray;
  always @(*) begin
    p2_wgray_onebit : assert ($countones(wptr_gray ^ f_wg_prev) <= 1);
    p2_rgray_onebit : assert ($countones(rptr_gray ^ f_rg_prev) <= 1);
  end

  // ---------------------------------------------- P3: tracked-word ordering
  // Solver-chosen constant. The yosys-slang frontend honors neither the
  // (* anyconst *) attribute (it silently became a free per-step input, found
  // by a spurious counterexample) nor $anyconst, so the constant is built from
  // first principles: a register with no initializer that only reloads itself
  // starts at a value the solver picks and keeps it forever.
  logic [ADDR_WIDTH:0] f_ptr;
  always @(posedge wclk) f_ptr <= f_ptr;
  logic [DATA_WIDTH-1:0] f_data;
  logic f_wtog = 1'b0, f_rtog = 1'b0;  // toggles on each write / read of f_ptr
  logic f_held;                        // written and not yet read
  assign f_held = (f_wtog != f_rtog);

  always @(posedge wclk)
    if (wrst_n && winc && !wfull && wptr_bin == f_ptr) begin
      f_data <= wdata;
      f_wtog <= !f_wtog;
    end

  always @(posedge rclk)
    if (rrst_n && rinc && !rempty && rptr_bin == f_ptr) f_rtog <= !f_rtog;

  always @(*)
    if (wrst_n && rrst_n && rinc && !rempty && rptr_bin == f_ptr) begin
      p3_read_after_write : assert (f_held);
      p3_data_matches : assert (rdata == f_data);
    end

  // Reachability witnesses (sby cover): the FIFO can fill and empty again
  logic f_was_full = 1'b0;
  always @(posedge wclk) if (wrst_n && wfull) f_was_full <= 1'b1;
  always @(*) begin
    c_full : cover (wrst_n && wfull);
    c_full_then_empty : cover (f_was_full && rrst_n && rempty && f_occ == 0);
  end
endmodule : async_fifo_formal

bind async_fifo async_fifo_formal #(
    .DATA_WIDTH(DATA_WIDTH),
    .ADDR_WIDTH(ADDR_WIDTH)
) u_formal (.*);

`default_nettype wire
