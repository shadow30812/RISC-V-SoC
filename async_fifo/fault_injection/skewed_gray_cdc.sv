// Control for the fault experiments: the CORRECT async FIFO (same pointer
// engines, synchronizers and memory as rtl/async_fifo.sv) with the per-bit
// skew model inserted in front of each synchronizer (simulation only).


// Why it exists
//
//   "broken_binary_cdc fails under skew" only means something if the correct
//   Gray design, given exactly the same skew, does not. Gray pointers tolerate
//   any per-bit skew smaller than one SOURCE clock period: within that window
//   only one bit is in flight, so a destination sample is the old or the new
//   code. Larger skew lets two successive single-bit changes overlap, and even
//   a Gray bus can then be sampled as a code two steps away; this is why the
//   pointer paths carry set_max_delay -datapath_only (fpga/vivado/constraints.xdc)
//   instead of a blanket false path. run_cdc_faults.py sweeps the skew past
//   that bound on purpose, so the control's failure threshold is measured too.


`default_nettype none

module skewed_gray_cdc #(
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

  localparam int unsigned PW = ADDR_WIDTH + 1;

  logic [ADDR_WIDTH-1:0] waddr, raddr;
  logic [ADDR_WIDTH:0] wptr_bin, wptr_gray, wptr_gray_skewed, wptr_gray_sync;
  logic [ADDR_WIDTH:0] rptr_bin, rptr_gray, rptr_gray_skewed, rptr_gray_sync;

  wptr_full #(.ADDR_WIDTH(ADDR_WIDTH)) u_wptr_full (
      .wclk          (wclk),
      .wrst_n        (wrst_n),
      .winc          (winc),
      .wfull         (wfull),
      .waddr         (waddr),
      .wptr_bin      (wptr_bin),
      .wptr_gray     (wptr_gray),
      .rptr_gray_sync(rptr_gray_sync)
  );

  rptr_empty #(.ADDR_WIDTH(ADDR_WIDTH)) u_rptr_empty (
      .rclk          (rclk),
      .rrst_n        (rrst_n),
      .rinc          (rinc),
      .rempty        (rempty),
      .raddr         (raddr),
      .rptr_bin      (rptr_bin),
      .rptr_gray     (rptr_gray),
      .wptr_gray_sync(wptr_gray_sync)
  );

  cdc_skew_model #(.W(PW), .NAME("w2r_gray")) u_skew_w2r (.din(wptr_gray), .dout(wptr_gray_skewed));
  cdc_skew_model #(.W(PW), .NAME("r2w_gray")) u_skew_r2w (.din(rptr_gray), .dout(rptr_gray_skewed));

  cdc_sync #(.WIDTH(PW), .STAGES(SYNC_STAGES)) u_sync_w2r (
      .clk(rclk), .rst_n(rrst_n), .din(wptr_gray_skewed), .dout(wptr_gray_sync));
  cdc_sync #(.WIDTH(PW), .STAGES(SYNC_STAGES)) u_sync_r2w (
      .clk(wclk), .rst_n(wrst_n), .din(rptr_gray_skewed), .dout(rptr_gray_sync));

  fifo_mem #(.DATA_WIDTH(DATA_WIDTH), .ADDR_WIDTH(ADDR_WIDTH)) u_fifo_mem (
      .wclk (wclk),
      .winc (winc),
      .wfull(wfull),
      .waddr(waddr),
      .wdata(wdata),
      .raddr(raddr),
      .rdata(rdata)
  );

  generate
    if (EN_LEVEL == 1) begin : gen_level
      assign wr_level = wptr_bin - PW'(gray_pkg::gray2bin(gray_pkg::MAX_W'(rptr_gray_sync)));
      assign rd_level = PW'(gray_pkg::gray2bin(gray_pkg::MAX_W'(wptr_gray_sync))) - rptr_bin;
    end else begin : gen_no_level
      assign wr_level = '0;
      assign rd_level = '0;
    end
  endgenerate

endmodule

`default_nettype wire
