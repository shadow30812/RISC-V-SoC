// Fault #1: async FIFO whose pointers cross the clock boundary in BINARY
// (simulation-only validation defect; never use in a design)


// What is wrong
//
//   Structurally this is the Cummings FIFO with one "simplification": the Gray
//   conversion is skipped and the registered binary pointers go straight into
//   the (correct, 2-stage) synchronizers; full and empty are plain binary
//   compares. It compiles, lints and passes a zero-delay simulation, because a
//   zero-delay simulator moves all pointer bits at exactly the same instant.
//
//   In hardware the bits of a bus never arrive together. A binary increment
//   such as 0111 -> 1000 flips four bits; if the destination flop samples while
//   some bits are new and some old, it captures a value that the source never
//   held (0000, 1111, 0101, ...). That value is then used as a real pointer:
//     - a too-large write pointer seen by the reader  -> empty drops early ->
//       the reader pops locations that were never written (stale data)
//     - a too-large read pointer seen by the writer   -> full drops early  ->
//       the writer overwrites unread data
//     - a too-small pointer                           -> pessimistic flags,
//       harmless on its own, or a deadlock if it persists
//
//   The testbench exposes this with the per-bit skew model (cdc_skew_model in
//   tb/tb_fault_injector.sv) placed between each source pointer register and
//   its synchronizer. +SKEW_PS=0 makes the model a plain wire, and this design
//   then passes, which is the point: the defect is architectural, and a
//   zero-delay simulation cannot see it.


`default_nettype none

module broken_binary_cdc #(
    parameter int unsigned DATA_WIDTH  = 32,
    parameter int unsigned ADDR_WIDTH  = 4,
    parameter int unsigned SYNC_STAGES = 2,
    parameter int unsigned EN_LEVEL    = 0
) (
    input  wire logic                  wclk,
    input  wire logic                  wrst_n,
    input  wire logic                  winc,
    input  wire logic [DATA_WIDTH-1:0] wdata,
    output      logic                  wfull,
    output      logic [  ADDR_WIDTH:0] wr_level,

    input  wire logic                  rclk,
    input  wire logic                  rrst_n,
    input  wire logic                  rinc,
    output      logic [DATA_WIDTH-1:0] rdata,
    output      logic                  rempty,
    output      logic [  ADDR_WIDTH:0] rd_level
);

  // Binary pointers (N+1 bits) and their crossings
  logic [ADDR_WIDTH:0] wptr_bin, wptr_bin_next, wptr_bin_skewed, wptr_bin_sync;
  logic [ADDR_WIDTH:0] rptr_bin, rptr_bin_next, rptr_bin_skewed, rptr_bin_sync;

  // ---------------------------------------------------------------- write side
  assign wptr_bin_next = wptr_bin + (ADDR_WIDTH + 1)'(winc && !wfull);

  always_ff @(posedge wclk or negedge wrst_n)
    if (!wrst_n) begin
      wptr_bin <= '0;
      wfull    <= 1'b0;
    end else begin
      wptr_bin <= wptr_bin_next;
      // Binary full: low N bits equal, MSBs differ
      wfull <= (wptr_bin_next[ADDR_WIDTH-1:0] == rptr_bin_sync[ADDR_WIDTH-1:0]) &&
               (wptr_bin_next[ADDR_WIDTH] != rptr_bin_sync[ADDR_WIDTH]);
    end

  // ----------------------------------------------------------------- read side
  assign rptr_bin_next = rptr_bin + (ADDR_WIDTH + 1)'(rinc && !rempty);

  always_ff @(posedge rclk or negedge rrst_n)
    if (!rrst_n) begin
      rptr_bin <= '0;
      rempty   <= 1'b1;
    end else begin
      rptr_bin <= rptr_bin_next;
      rempty   <= (rptr_bin_next == wptr_bin_sync);
    end

  // ------------------------------------------------- crossings (THE DEFECT)
  cdc_skew_model #(.W(ADDR_WIDTH + 1), .NAME("w2r_bin")) u_skew_w2r (
      .din(wptr_bin), .dout(wptr_bin_skewed));
  cdc_skew_model #(.W(ADDR_WIDTH + 1), .NAME("r2w_bin")) u_skew_r2w (
      .din(rptr_bin), .dout(rptr_bin_skewed));

  cdc_sync #(.WIDTH(ADDR_WIDTH + 1), .STAGES(SYNC_STAGES)) u_sync_w2r (
      .clk(rclk), .rst_n(rrst_n), .din(wptr_bin_skewed), .dout(wptr_bin_sync));
  cdc_sync #(.WIDTH(ADDR_WIDTH + 1), .STAGES(SYNC_STAGES)) u_sync_r2w (
      .clk(wclk), .rst_n(wrst_n), .din(rptr_bin_skewed), .dout(rptr_bin_sync));

  // ------------------------------------------------------------------- storage
  fifo_mem #(.DATA_WIDTH(DATA_WIDTH), .ADDR_WIDTH(ADDR_WIDTH)) u_fifo_mem (
      .wclk (wclk),
      .winc (winc),
      .wfull(wfull),
      .waddr(wptr_bin[ADDR_WIDTH-1:0]),
      .wdata(wdata),
      .raddr(rptr_bin[ADDR_WIDTH-1:0]),
      .rdata(rdata)
  );

  // ------------------------------------------------------------------- levels
  generate
    if (EN_LEVEL == 1) begin : gen_level
      assign wr_level = wptr_bin - rptr_bin_sync;
      assign rd_level = wptr_bin_sync - rptr_bin;
    end else begin : gen_no_level
      assign wr_level = '0;
      assign rd_level = '0;
    end
  endgenerate

endmodule

`default_nettype wire
