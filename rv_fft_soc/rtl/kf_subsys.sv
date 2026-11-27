// kf_subsys.sv -- kf_accel v1.0 with its two stream ports, for the v2.1 SoC (docs/kf_integration.md).
//
//   s_kf_axil  kf_top's 16 KB register window (0x8008_0000 in the SoC)
//   s_tx_axil  axil2axis_tx (0x8008_4000): DATA / DATA_LAST pushes -> TX FIFO -> kf_top.s_axis
//   s_rx_axil  axis2axil_rx (0x8008_4010): kf_top.m_axis -> RX FIFO -> DATA pops
//   irq        kf_top's DONE & IRQ_EN (axil_intc source 4)
//   dma_*      the DMA's streams (MM2S in, S2MM out) when dma_sel = 1 (DMA MODE = DMA with TARGET = kf_accel):
//              v2.0's axis_route_tx / axis_route_rx put the PIO port or the DMA in front of each FIFO, and
//              report idle (no packet open) so that MODE changes only between packets
//              (docs/kf_integration.md section 7)
//
// The FIFOs (Project 2's sync_fifo, FIFO_DEPTH x 33 bits, {TLAST, TDATA}, show-ahead) decouple the
// blocking PIO ports from the engine: the firmware can push a step's inputs before the step reaches
// its IN operations, and the outputs wait for it after the interrupt (kf_integration.md section 3).
// TLAST leaving a FIFO is gated by TVALID (Project 1's AXI4-Stream checker rule).
// Single clock (clk_cpu), no crossing.

`default_nettype none

module kf_subsys #(
  parameter int W          = 18,
  parameter int LANES      = 4,
  parameter int DEPTH      = 256,
  parameter int FIFO_DEPTH = 16
) (
  input  wire logic        clk,
  input  wire logic        rst_n,
  // kf_top registers
  input  wire logic [13:0] s_kf_axil_awaddr,
  input  wire logic [2:0]  s_kf_axil_awprot,
  input  wire logic        s_kf_axil_awvalid,
  output logic             s_kf_axil_awready,
  input  wire logic [31:0] s_kf_axil_wdata,
  input  wire logic [3:0]  s_kf_axil_wstrb,
  input  wire logic        s_kf_axil_wvalid,
  output logic             s_kf_axil_wready,
  output logic [1:0]       s_kf_axil_bresp,
  output logic             s_kf_axil_bvalid,
  input  wire logic        s_kf_axil_bready,
  input  wire logic [13:0] s_kf_axil_araddr,
  input  wire logic [2:0]  s_kf_axil_arprot,
  input  wire logic        s_kf_axil_arvalid,
  output logic             s_kf_axil_arready,
  output logic [31:0]      s_kf_axil_rdata,
  output logic [1:0]       s_kf_axil_rresp,
  output logic             s_kf_axil_rvalid,
  input  wire logic        s_kf_axil_rready,
  // TX port (inputs u, z)
  input  wire logic [3:0]  s_tx_axil_awaddr,
  input  wire logic [2:0]  s_tx_axil_awprot,
  input  wire logic        s_tx_axil_awvalid,
  output logic             s_tx_axil_awready,
  input  wire logic [31:0] s_tx_axil_wdata,
  input  wire logic [3:0]  s_tx_axil_wstrb,
  input  wire logic        s_tx_axil_wvalid,
  output logic             s_tx_axil_wready,
  output logic [1:0]       s_tx_axil_bresp,
  output logic             s_tx_axil_bvalid,
  input  wire logic        s_tx_axil_bready,
  input  wire logic [3:0]  s_tx_axil_araddr,
  input  wire logic [2:0]  s_tx_axil_arprot,
  input  wire logic        s_tx_axil_arvalid,
  output logic             s_tx_axil_arready,
  output logic [31:0]      s_tx_axil_rdata,
  output logic [1:0]       s_tx_axil_rresp,
  output logic             s_tx_axil_rvalid,
  input  wire logic        s_tx_axil_rready,
  // RX port (estimate x)
  input  wire logic [3:0]  s_rx_axil_awaddr,
  input  wire logic [2:0]  s_rx_axil_awprot,
  input  wire logic        s_rx_axil_awvalid,
  output logic             s_rx_axil_awready,
  input  wire logic [31:0] s_rx_axil_wdata,
  input  wire logic [3:0]  s_rx_axil_wstrb,
  input  wire logic        s_rx_axil_wvalid,
  output logic             s_rx_axil_wready,
  output logic [1:0]       s_rx_axil_bresp,
  output logic             s_rx_axil_bvalid,
  input  wire logic        s_rx_axil_bready,
  input  wire logic [3:0]  s_rx_axil_araddr,
  input  wire logic [2:0]  s_rx_axil_arprot,
  input  wire logic        s_rx_axil_arvalid,
  output logic             s_rx_axil_arready,
  output logic [31:0]      s_rx_axil_rdata,
  output logic [1:0]       s_rx_axil_rresp,
  output logic             s_rx_axil_rvalid,
  input  wire logic        s_rx_axil_rready,
  // DMA streams (batch mode)
  input  wire logic        dma_sel,
  input  wire logic [31:0] s_dma_tdata,
  input  wire logic        s_dma_tlast,
  input  wire logic        s_dma_tvalid,
  output logic             s_dma_tready,
  output logic [31:0]      m_dma_tdata,
  output logic             m_dma_tlast,
  output logic             m_dma_tvalid,
  input  wire logic        m_dma_tready,
  output logic             dma_idle,
  output logic             irq
);
  localparam int AW = $clog2(FIFO_DEPTH);

  // ---------------------------------------------------------------- TX: port -> FIFO -> engine
  logic        px_tvalid, px_tready, px_tlast;   // the PIO TX port's stream
  logic [31:0] px_tdata;
  logic        tq_tvalid, tq_tready, tq_tlast;   // the router's output: the TX FIFO's input
  logic [31:0] tq_tdata;
  logic        tx_idle, rx_idle;
  logic        tf_full, tf_empty;
  logic [32:0] tf_head;
  logic [AW:0] tf_count;
  logic        kin_tvalid, kin_tready, kin_tlast;
  logic [31:0] kin_tdata;

  axil2axis_tx #(.DEPTH(FIFO_DEPTH), .LEVEL_W(AW + 1)) u_tx (
      .clk, .rst_n,
      .s_axil_awaddr(s_tx_axil_awaddr), .s_axil_awprot(s_tx_axil_awprot), .s_axil_awvalid(s_tx_axil_awvalid),
      .s_axil_awready(s_tx_axil_awready), .s_axil_wdata(s_tx_axil_wdata), .s_axil_wstrb(s_tx_axil_wstrb),
      .s_axil_wvalid(s_tx_axil_wvalid), .s_axil_wready(s_tx_axil_wready), .s_axil_bresp(s_tx_axil_bresp),
      .s_axil_bvalid(s_tx_axil_bvalid), .s_axil_bready(s_tx_axil_bready), .s_axil_araddr(s_tx_axil_araddr),
      .s_axil_arprot(s_tx_axil_arprot), .s_axil_arvalid(s_tx_axil_arvalid), .s_axil_arready(s_tx_axil_arready),
      .s_axil_rdata(s_tx_axil_rdata), .s_axil_rresp(s_tx_axil_rresp), .s_axil_rvalid(s_tx_axil_rvalid),
      .s_axil_rready(s_tx_axil_rready),
      .m_axis_tvalid(px_tvalid), .m_axis_tready(px_tready), .m_axis_tdata(px_tdata), .m_axis_tlast(px_tlast),
      .wr_level(dma_sel ? (AW + 1)'(FIFO_DEPTH) : tf_count));   // FREE 0 while the DMA owns the FIFO

  axis_route_tx u_route_tx (
      .clk, .rst_n, .sel(dma_sel),
      .s0_tdata(px_tdata), .s0_tlast(px_tlast), .s0_tvalid(px_tvalid), .s0_tready(px_tready),
      .s1_tdata(s_dma_tdata), .s1_tlast(s_dma_tlast), .s1_tvalid(s_dma_tvalid), .s1_tready(s_dma_tready),
      .m_tdata(tq_tdata), .m_tlast(tq_tlast), .m_tvalid(tq_tvalid), .m_tready(tq_tready), .idle(tx_idle));

  assign tq_tready = !tf_full;
  sync_fifo #(.DEPTH(FIFO_DEPTH), .W(33)) u_tx_fifo (
      .clk, .rst_n, .clr(1'b0),
      .push(tq_tvalid && !tf_full), .wr_data({tq_tlast, tq_tdata}),
      .pop(kin_tvalid && kin_tready), .rd_data(tf_head),
      .full(tf_full), .empty(tf_empty), .count(tf_count));
  assign kin_tvalid = !tf_empty;
  assign kin_tdata  = tf_head[31:0];
  assign kin_tlast  = !tf_empty && tf_head[32];

  // ---------------------------------------------------------------- the engine
  logic        kout_tvalid, kout_tready, kout_tlast;
  logic [31:0] kout_tdata;

  kf_top #(.W(W), .LANES(LANES), .DEPTH(DEPTH)) u_kf (
      .clk, .rst_n,
      .s_axil_awaddr(s_kf_axil_awaddr), .s_axil_awprot(s_kf_axil_awprot), .s_axil_awvalid(s_kf_axil_awvalid),
      .s_axil_awready(s_kf_axil_awready), .s_axil_wdata(s_kf_axil_wdata), .s_axil_wstrb(s_kf_axil_wstrb),
      .s_axil_wvalid(s_kf_axil_wvalid), .s_axil_wready(s_kf_axil_wready), .s_axil_bresp(s_kf_axil_bresp),
      .s_axil_bvalid(s_kf_axil_bvalid), .s_axil_bready(s_kf_axil_bready), .s_axil_araddr(s_kf_axil_araddr),
      .s_axil_arprot(s_kf_axil_arprot), .s_axil_arvalid(s_kf_axil_arvalid), .s_axil_arready(s_kf_axil_arready),
      .s_axil_rdata(s_kf_axil_rdata), .s_axil_rresp(s_kf_axil_rresp), .s_axil_rvalid(s_kf_axil_rvalid),
      .s_axil_rready(s_kf_axil_rready),
      .s_axis_tdata(kin_tdata), .s_axis_tvalid(kin_tvalid), .s_axis_tlast(kin_tlast), .s_axis_tready(kin_tready),
      .m_axis_tdata(kout_tdata), .m_axis_tvalid(kout_tvalid), .m_axis_tlast(kout_tlast), .m_axis_tready(kout_tready),
      .irq);

  // ---------------------------------------------------------------- RX: engine -> FIFO -> port
  logic        rf_full, rf_empty;
  logic [32:0] rf_head;
  logic [AW:0] rf_count;
  logic        rq_tvalid, rq_tready, rq_tlast;   // the RX FIFO's output, into the router
  logic [31:0] rq_tdata;
  logic        pr_tvalid, pr_tready, pr_tlast;   // the PIO RX port's stream
  logic [31:0] pr_tdata;

  assign kout_tready = !rf_full;
  sync_fifo #(.DEPTH(FIFO_DEPTH), .W(33)) u_rx_fifo (
      .clk, .rst_n, .clr(1'b0),
      .push(kout_tvalid && !rf_full), .wr_data({kout_tlast, kout_tdata}),
      .pop(rq_tvalid && rq_tready), .rd_data(rf_head),
      .full(rf_full), .empty(rf_empty), .count(rf_count));
  assign rq_tvalid = !rf_empty;
  assign rq_tdata  = rf_head[31:0];
  assign rq_tlast  = !rf_empty && rf_head[32];

  axis_route_rx u_route_rx (
      .clk, .rst_n, .sel(dma_sel),
      .s_tdata(rq_tdata), .s_tlast(rq_tlast), .s_tvalid(rq_tvalid), .s_tready(rq_tready),
      .m0_tdata(pr_tdata), .m0_tlast(pr_tlast), .m0_tvalid(pr_tvalid), .m0_tready(pr_tready),
      .m1_tdata(m_dma_tdata), .m1_tlast(m_dma_tlast), .m1_tvalid(m_dma_tvalid), .m1_tready(m_dma_tready),
      .idle(rx_idle));
  assign dma_idle = tx_idle && rx_idle;

  axis2axil_rx #(.LEVEL_W(AW + 1)) u_rx (
      .clk, .rst_n,
      .s_axil_awaddr(s_rx_axil_awaddr), .s_axil_awprot(s_rx_axil_awprot), .s_axil_awvalid(s_rx_axil_awvalid),
      .s_axil_awready(s_rx_axil_awready), .s_axil_wdata(s_rx_axil_wdata), .s_axil_wstrb(s_rx_axil_wstrb),
      .s_axil_wvalid(s_rx_axil_wvalid), .s_axil_wready(s_rx_axil_wready), .s_axil_bresp(s_rx_axil_bresp),
      .s_axil_bvalid(s_rx_axil_bvalid), .s_axil_bready(s_rx_axil_bready), .s_axil_araddr(s_rx_axil_araddr),
      .s_axil_arprot(s_rx_axil_arprot), .s_axil_arvalid(s_rx_axil_arvalid), .s_axil_arready(s_rx_axil_arready),
      .s_axil_rdata(s_rx_axil_rdata), .s_axil_rresp(s_rx_axil_rresp), .s_axil_rvalid(s_rx_axil_rvalid),
      .s_axil_rready(s_rx_axil_rready),
      .s_axis_tvalid(pr_tvalid), .s_axis_tready(pr_tready), .s_axis_tdata(pr_tdata), .s_axis_tlast(pr_tlast),
      .rd_level(dma_sel ? '0 : rf_count));                      // LEVEL 0 while the DMA owns the FIFO
endmodule

`default_nettype wire
