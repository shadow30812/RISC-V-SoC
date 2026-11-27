// xpm_fifo_wrap.sv -- Xilinx xpm_fifo_async with async_fifo-shaped ports, for
// the vendor-IP comparison (scripts/compare_xpm.py). Not part of the design.
//
// Configuration chosen to match async_fifo as closely as XPM allows:
//   READ_MODE "fwft", FIFO_READ_LATENCY 0   first-word fall-through, like the
//                                          combinational read port
//   FIFO_MEMORY_TYPE "distributed"          LUTRAM, like async_fifo on Kintex-7
//   CDC_SYNC_STAGES = SYNC_STAGES           same synchronizer depth
//   USE_ADV_FEATURES "0000"                 no counts / programmable flags
// Differences that remain (and are reported, not hidden): XPM's reset is
// active-high and synchronous to wr_clk with reset-busy outputs, its minimum
// depth is 16, and FWFT mode adds an output stage, so its usable capacity is
// measured by the testbench instead of assumed.

`default_nettype none

module xpm_fifo_wrap #(
    parameter int unsigned DATA_WIDTH  = 32,
    parameter int unsigned DEPTH       = 16,
    parameter int unsigned SYNC_STAGES = 2
) (
    input  wire logic                  wclk,
    input  wire logic                  wrst_n,
    input  wire logic                  winc,
    input  wire logic [DATA_WIDTH-1:0] wdata,
    output      logic                  wfull,
    output      logic                  wbusy,   // wr_rst_busy
    input  wire logic                  rclk,
    input  wire logic                  rinc,
    output      logic [DATA_WIDTH-1:0] rdata,
    output      logic                  rempty,
    output      logic                  rbusy    // rd_rst_busy
);

  xpm_fifo_async #(
      .CASCADE_HEIGHT     (0),
      .CDC_SYNC_STAGES    (SYNC_STAGES),
      .DOUT_RESET_VALUE   ("0"),
      .ECC_MODE           ("no_ecc"),
      .FIFO_MEMORY_TYPE   ("distributed"),
      .FIFO_READ_LATENCY  (0),
      .FIFO_WRITE_DEPTH   (DEPTH),
      .FULL_RESET_VALUE   (0),
      .PROG_EMPTY_THRESH  (10),
      .PROG_FULL_THRESH   (10),
      .RD_DATA_COUNT_WIDTH(1),
      .READ_DATA_WIDTH    (DATA_WIDTH),
      .READ_MODE          ("fwft"),
      .RELATED_CLOCKS     (0),
      .SIM_ASSERT_CHK     (0),
      .USE_ADV_FEATURES   ("0000"),
      .WAKEUP_TIME        (0),
      .WRITE_DATA_WIDTH   (DATA_WIDTH),
      .WR_DATA_COUNT_WIDTH(1)
  ) u_xpm (
      .almost_empty (),
      .almost_full  (),
      .data_valid   (),
      .dbiterr      (),
      .dout         (rdata),
      .empty        (rempty),
      .full         (wfull),
      .overflow     (),
      .prog_empty   (),
      .prog_full    (),
      .rd_data_count(),
      .rd_rst_busy  (rbusy),
      .sbiterr      (),
      .underflow    (),
      .wr_ack       (),
      .wr_data_count(),
      .wr_rst_busy  (wbusy),
      .din          (wdata),
      .injectdbiterr(1'b0),
      .injectsbiterr(1'b0),
      .rd_clk       (rclk),
      .rd_en        (rinc),
      .rst          (!wrst_n),
      .sleep        (1'b0),
      .wr_clk       (wclk),
      .wr_en        (winc)
  );

endmodule

`default_nettype wire
