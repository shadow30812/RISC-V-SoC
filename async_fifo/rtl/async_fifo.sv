// Parameterised top-level asynchronous FIFO integrating dual-domain control,
// memory array, and multi-stage CDC synchronizers.


// async_fifo.sv Structural Netlist
//
//    ============================= WRITE DOMAIN ============================= | ============================== READ DOMAIN ==============================
//                                                                             |
//                    +---------------------------------------+                |                +---------------------------------------+
//    wclk ---------->|                                       |                |  rclk -------->|                                       |
//   wrst_n --------->|             u_wptr_full               |                | rrst_n ------->|             u_rptr_empty              |
//     winc --------->|                                       |                |   rinc ------->|                                       |
//                    |  wfull   waddr          wptr_gray     |                |                |  rempty   raddr          rptr_gray    |
//                    +----+-------+----------------+---------+                |                +----+--------+----------------+--------+
//                         |       |                |                          |                     |        |                |
//                         |       |                v                          |                     |        |                v
//                         |       |      +--------------------+               |                     |        |      +--------------------+
//                         |       |      |    u_sync_w2r      |               |                     |        |      |    u_sync_r2w      |
//                         |       |      |  (cdc_sync.sv)     |               |                     |        |      |  (cdc_sync.sv)     |
//                         |       |      |                    |               |                     |        |      |                    |
//                         |       |      | clk:    rclk       |               |                     |        |      | clk:    wclk       |
//                         |       |      | rst_n:  rrst_n     |               |                     |        |      | rst_n:  wrst_n     |
//                         |       |      | din:    wptr_gray  |               |                     |        |      | din:    rptr_gray  |
//                         |       |      | dout:wptr_gray_sync|---+           |                     |        |      | dout:rptr_gray_sync|---+
//                         |       |      +--------------------+   |           |                     |        |      +--------------------+   |
//                         |       |                               |           |                     |        |                               |
//                         |       |                               +----------------------------------------->|                               |
//                         |       |                                           |                     |        |                               |
//                         |       |   +-------------------------------------------------------------+        |                               |
//                         |       |   |                                       |                              |                               |
//                         |       |   |                                       |                              |                               |
//                         |       v   v                                       |                              v                               |
//                         |  +-----------------------------------------------------------------------------------+                           |
//    wdata --------------->  |                                    u_fifo_mem                                     |                           |
//                         |  |                                                                                   |------> rdata              |
//    wfull <--------------+  | Synchronous Write (wclk)                             Combinational Read (Async)   |                           |
//                            +-----------------------------------------------------------------------------------+                           |
//                                                                             |                                                              |
//                                                                             v                                                              v
//                                                                           rempty <---------------------------------------------------------+


`default_nettype none

module async_fifo #(
    parameter int unsigned DATA_WIDTH  = 32,
    parameter int unsigned ADDR_WIDTH  = 4,
    parameter int unsigned SYNC_STAGES = 2,   // Number of synchronizer flip-flop stages
                                              // as mentioned in cdc_sync
    parameter int unsigned EN_LEVEL    = 0    // 1: drive wr_level / rd_level, 0: tie to 0
) (
    // Write Domain Interface
    input  wire logic                  wclk,
    input  wire logic                  wrst_n,
    input  wire logic                  winc,
    input  wire logic [DATA_WIDTH-1:0] wdata,
    output      logic                  wfull,
    output      logic [  ADDR_WIDTH:0] wr_level,  // Conservative occupancy seen by the writer

    // Read Domain Interface
    input  wire logic                  rclk,
    input  wire logic                  rrst_n,
    input  wire logic                  rinc,
    output      logic [DATA_WIDTH-1:0] rdata,
    output      logic                  rempty,
    output      logic [  ADDR_WIDTH:0] rd_level   // Conservative occupancy seen by the reader
);

  // Pre-runtime checks
  initial begin
    if (DATA_WIDTH < 1)
      $fatal("[ASYNC_FIFO_ERR] DATA_WIDTH must be >= 1. Current: %0d", DATA_WIDTH);

    if (ADDR_WIDTH < 1)
      $fatal("[ASYNC_FIFO_ERR] ADDR_WIDTH must be >= 1. Current: %0d", ADDR_WIDTH);

    if (SYNC_STAGES < 2)
      $fatal("[ASYNC_FIFO_ERR] SYNC_STAGES must be >= 2. Current: %0d", SYNC_STAGES);

    if (EN_LEVEL > 1) $fatal("[ASYNC_FIFO_ERR] EN_LEVEL must be 0 or 1. Current: %0d", EN_LEVEL);
  end

  /// Interconnects

  // Memory addresses
  logic [ADDR_WIDTH-1:0] waddr;
  logic [ADDR_WIDTH-1:0] raddr;

  // Binary pointers (each used only in its own domain). With EN_LEVEL = 0 only
  // the bound SVA reads them, hence the lint waiver (listed in the README).
  /* verilator lint_off UNUSEDSIGNAL */
  logic [  ADDR_WIDTH:0] wptr_bin;
  logic [  ADDR_WIDTH:0] rptr_bin;
  /* verilator lint_on UNUSEDSIGNAL */

  // Gray Pointers
  logic [  ADDR_WIDTH:0] wptr_gray;
  logic [  ADDR_WIDTH:0] wptr_gray_sync;
  logic [  ADDR_WIDTH:0] rptr_gray;
  logic [  ADDR_WIDTH:0] rptr_gray_sync;

  // Write-Domain Controller
  wptr_full #(
      .ADDR_WIDTH(ADDR_WIDTH)
  ) u_wptr_full (
      .wclk          (wclk),
      .wrst_n        (wrst_n),
      .winc          (winc),
      .wfull         (wfull),
      .waddr         (waddr),
      .wptr_bin      (wptr_bin),
      .wptr_gray     (wptr_gray),
      .rptr_gray_sync(rptr_gray_sync)
  );

  // Read-Domain Controller
  rptr_empty #(
      .ADDR_WIDTH(ADDR_WIDTH)
  ) u_rptr_empty (
      .rclk          (rclk),
      .rrst_n        (rrst_n),
      .rinc          (rinc),
      .rempty        (rempty),
      .raddr         (raddr),
      .rptr_bin      (rptr_bin),
      .rptr_gray     (rptr_gray),
      .wptr_gray_sync(wptr_gray_sync)
  );

  // wptr: wclk -> rclk
  cdc_sync #(
      .WIDTH (ADDR_WIDTH + 1),
      .STAGES(SYNC_STAGES)
  ) u_sync_w2r (
      .clk  (rclk),
      .rst_n(rrst_n),
      .din  (wptr_gray),
      .dout (wptr_gray_sync)
  );

  // rptr: rclk -> wclk
  cdc_sync #(
      .WIDTH (ADDR_WIDTH + 1),
      .STAGES(SYNC_STAGES)
  ) u_sync_r2w (
      .clk  (wclk),
      .rst_n(wrst_n),
      .din  (rptr_gray),
      .dout (rptr_gray_sync)
  );

  // Storage Array
  fifo_mem #(
      .DATA_WIDTH(DATA_WIDTH),
      .ADDR_WIDTH(ADDR_WIDTH)
  ) u_fifo_mem (
      .wclk (wclk),
      .winc (winc),
      .wfull(wfull),
      .waddr(waddr),
      .wdata(wdata),
      .raddr(raddr),
      .rdata(rdata)
  );

  // Occupancy outputs
  //
  //   Each level is computed in its own domain from the local binary pointer and
  //   the synchronized remote Gray pointer decoded back to binary; the (N+1)-bit
  //   modular difference is the occupancy (0 .. 2^N). The remote pointer is up
  //   to SYNC_STAGES destination edges stale, and the remote side only ever
  //   moves its pointer in the direction that helps the local side, so:
  //     wr_level >= true occupancy  -> the writer never overstates free space
  //     rd_level <= true occupancy  -> the reader never overstates data
  //   Combinational on purpose: a registered level would be one edge older than
  //   the local pointer, and the local pointer moves in the unsafe direction.
  generate
    if (EN_LEVEL == 1) begin : gen_level
      assign wr_level = wptr_bin -
                        (ADDR_WIDTH + 1)'(gray_pkg::gray2bin(gray_pkg::MAX_W'(rptr_gray_sync)));
      assign rd_level = (ADDR_WIDTH + 1)'(gray_pkg::gray2bin(gray_pkg::MAX_W'(wptr_gray_sync))) -
                        rptr_bin;
    end else begin : gen_no_level
      assign wr_level = '0;
      assign rd_level = '0;
    end
  endgenerate

endmodule

`default_nettype wire
