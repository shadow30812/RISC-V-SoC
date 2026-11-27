// AXI4-Stream dual-clock FIFO: async_fifo with valid/ready ports and TLAST
// carried as an extra data bit


// axis_async_fifo.sv Port Mapping
//
//    ====== WRITE (wr_clk) ======          |          ====== READ (rd_clk) ======
//                                          |
//   s_axis_tvalid --+                      |
//                   +--[AND]-- winc  --->  async_fifo  --- rinc --[AND]--+
//   s_axis_tready <-+-- !wfull             |   (DATA_WIDTH+1)      +---- m_axis_tvalid = !rempty
//   {s_axis_tlast, s_axis_tdata} -> wdata  |   rdata -> {m_axis_tlast, m_axis_tdata}
//                                          |                       m_axis_tready ---+
//
//   Write: s_axis_tready = !wfull, winc = s_axis_tvalid && s_axis_tready.
//   Read:  m_axis_tvalid = !rempty, m_axis_tdata = rdata, rinc = m_axis_tvalid && m_axis_tready.
//
//   AXI4-Stream compliance follows from the FIFO's flag behaviour:
//   - m_axis_tvalid only falls through a handshake: rempty can only become 1
//     after a read (the write side never moves rptr), so a beat that is shown
//     stays shown until it is taken.
//   - The payload is stable while waiting: rdata = mem[raddr], raddr only moves
//     on a read, and the head location is never rewritten while unread (wfull
//     protects it).
//   - s_axis_tready may fall without a handshake (it is !wfull); AXI4-Stream
//     allows TREADY to change freely, and TVALID never depends on TREADY here.
//
//   The read port is combinational (first-word fall-through), which is what lets
//   this wrapper be (almost) pure wiring; the one gate is m_axis_tlast, held low
//   while empty because the stale head location may carry TLAST = 1. TDATA is
//   left ungated (its value is a don't-care while TVALID is low). HAS_TLAST = 0 drops the extra bit for streams
//   with no packet boundary (for example the AXI4-Lite channel FIFOs of the SoC).


`default_nettype none

module axis_async_fifo #(
    parameter int unsigned DATA_WIDTH  = 32,  // TDATA width
    parameter int unsigned ADDR_WIDTH  = 4,   // Depth = 2^ADDR_WIDTH beats
    parameter int unsigned SYNC_STAGES = 2,   // Pointer synchronizer depth
    parameter int unsigned HAS_TLAST   = 1,   // 1: store TLAST, 0: m_axis_tlast = 0
    parameter int unsigned EN_LEVEL    = 0    // 1: drive wr_level / rd_level
) (
    // Write side (slave stream, wr_clk domain)
    input  wire logic                  wr_clk,
    input  wire logic                  wr_rst_n,
    input  wire logic                  s_axis_tvalid,
    output      logic                  s_axis_tready,
    input  wire logic [DATA_WIDTH-1:0] s_axis_tdata,
    input  wire logic                  s_axis_tlast,
    output      logic [  ADDR_WIDTH:0] wr_level,

    // Read side (master stream, rd_clk domain)
    input  wire logic                  rd_clk,
    input  wire logic                  rd_rst_n,
    output      logic                  m_axis_tvalid,
    input  wire logic                  m_axis_tready,
    output      logic [DATA_WIDTH-1:0] m_axis_tdata,
    output      logic                  m_axis_tlast,
    output      logic [  ADDR_WIDTH:0] rd_level
);

  // Pre-runtime check (the other parameters are checked inside async_fifo)
  initial
    if (HAS_TLAST > 1)
      $fatal("[AXIS_ASYNC_FIFO_ERR] HAS_TLAST must be 0 or 1. Current: %0d", HAS_TLAST);

  localparam int unsigned FIFO_W = DATA_WIDTH + HAS_TLAST;

  logic              wfull;
  logic              rempty;
  logic              winc;
  logic              rinc;
  logic [FIFO_W-1:0] wdata;
  logic [FIFO_W-1:0] rdata;

  // Write side handshake
  assign s_axis_tready = !wfull;
  assign winc          = s_axis_tvalid && s_axis_tready;

  // Read side handshake
  assign m_axis_tvalid = !rempty;
  assign rinc          = m_axis_tvalid && m_axis_tready;

  // TLAST rides as the MSB of the stored word
  generate
    if (HAS_TLAST == 1) begin : gen_tlast
      assign wdata        = {s_axis_tlast, s_axis_tdata};
      assign m_axis_tdata = rdata[DATA_WIDTH-1:0];
      // Gated: while empty, mem[raddr] is a stale word whose TLAST bit may be 1,
      // and TLAST must not be asserted without TVALID (docs/bug_postmortem.md, B1)
      assign m_axis_tlast = rdata[DATA_WIDTH] && !rempty;
    end else begin : gen_no_tlast
      // s_axis_tlast is intentionally ignored in this configuration
      /* verilator lint_off UNUSEDSIGNAL */
      logic unused_tlast;
      assign unused_tlast = s_axis_tlast;
      /* verilator lint_on UNUSEDSIGNAL */
      assign wdata        = s_axis_tdata;
      assign m_axis_tdata = rdata;
      assign m_axis_tlast = 1'b0;
    end
  endgenerate

  async_fifo #(
      .DATA_WIDTH (FIFO_W),
      .ADDR_WIDTH (ADDR_WIDTH),
      .SYNC_STAGES(SYNC_STAGES),
      .EN_LEVEL   (EN_LEVEL)
  ) u_fifo (
      .wclk    (wr_clk),
      .wrst_n  (wr_rst_n),
      .winc    (winc),
      .wdata   (wdata),
      .wfull   (wfull),
      .wr_level(wr_level),
      .rclk    (rd_clk),
      .rrst_n  (rd_rst_n),
      .rinc    (rinc),
      .rdata   (rdata),
      .rempty  (rempty),
      .rd_level(rd_level)
  );

endmodule

`default_nettype wire
