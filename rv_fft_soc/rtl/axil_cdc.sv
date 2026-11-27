// axil_cdc.sv -- AXI4-Lite clock-domain crossing from five Project 1 FIFOs.
//
// Each AXI4-Lite channel is a valid/ready stream, so each crosses in one
// axis_async_fifo (HAS_TLAST 0):
//
//   AW  s -> m   {awprot, awaddr}   ADDR_W + 3 bits
//   W   s -> m   {wstrb, wdata}     36 bits
//   AR  s -> m   {arprot, araddr}   ADDR_W + 3 bits
//   B   m -> s   bresp              2 bits
//   R   m -> s   {rresp, rdata}     34 bits
//
// On each side the FIFO's stream port is the channel: xREADY = !wfull on the
// writing side, xVALID = !rempty on the reading side. Project 1's contract
// (VALID held until the handshake, head word stable) makes every channel
// AXI-compliant; nothing else crosses. Channels are independent, so AW and W
// may arrive at the slave in either order, which AXI4-Lite allows; responses
// return in request order per channel. With one transaction outstanding (the
// SoC interconnect) each FIFO holds at most one entry, so depth 2
// (FIFO_ADDR_W = 1) suffices. Both resets must come from rst_sync instances
// fed by the same external reset (Project 1 interface section 3).

`default_nettype none

module axil_cdc #(
  parameter int ADDR_W      = 8,
  parameter int FIFO_ADDR_W = 1,
  parameter int SYNC_STAGES = 2
) (
  // slave side (the master's domain: clk_cpu in the SoC)
  input  wire logic              s_clk,
  input  wire logic              s_rst_n,
  input  wire logic [ADDR_W-1:0] s_axil_awaddr,
  input  wire logic [       2:0] s_axil_awprot,
  input  wire logic              s_axil_awvalid,
  output logic                   s_axil_awready,
  input  wire logic [      31:0] s_axil_wdata,
  input  wire logic [       3:0] s_axil_wstrb,
  input  wire logic              s_axil_wvalid,
  output logic                   s_axil_wready,
  output logic      [       1:0] s_axil_bresp,
  output logic                   s_axil_bvalid,
  input  wire logic              s_axil_bready,
  input  wire logic [ADDR_W-1:0] s_axil_araddr,
  input  wire logic [       2:0] s_axil_arprot,
  input  wire logic              s_axil_arvalid,
  output logic                   s_axil_arready,
  output logic      [      31:0] s_axil_rdata,
  output logic      [       1:0] s_axil_rresp,
  output logic                   s_axil_rvalid,
  input  wire logic              s_axil_rready,
  // master side (the slave's domain: clk_dsp in the SoC)
  input  wire logic              m_clk,
  input  wire logic              m_rst_n,
  output logic      [ADDR_W-1:0] m_axil_awaddr,
  output logic      [       2:0] m_axil_awprot,
  output logic                   m_axil_awvalid,
  input  wire logic              m_axil_awready,
  output logic      [      31:0] m_axil_wdata,
  output logic      [       3:0] m_axil_wstrb,
  output logic                   m_axil_wvalid,
  input  wire logic              m_axil_wready,
  input  wire logic [       1:0] m_axil_bresp,
  input  wire logic              m_axil_bvalid,
  output logic                   m_axil_bready,
  output logic      [ADDR_W-1:0] m_axil_araddr,
  output logic      [       2:0] m_axil_arprot,
  output logic                   m_axil_arvalid,
  input  wire logic              m_axil_arready,
  input  wire logic [      31:0] m_axil_rdata,
  input  wire logic [       1:0] m_axil_rresp,
  input  wire logic              m_axil_rvalid,
  output logic                   m_axil_rready
);
  localparam int AW_BITS = ADDR_W + 3;

  /* verilator lint_off PINCONNECTEMPTY */
  axis_async_fifo #(.DATA_WIDTH(AW_BITS), .ADDR_WIDTH(FIFO_ADDR_W), .SYNC_STAGES(SYNC_STAGES), .HAS_TLAST(0),
                    .EN_LEVEL(0)) u_aw (
      .wr_clk(s_clk), .wr_rst_n(s_rst_n), .s_axis_tvalid(s_axil_awvalid), .s_axis_tready(s_axil_awready),
      .s_axis_tdata({s_axil_awprot, s_axil_awaddr}), .s_axis_tlast(1'b0), .wr_level(),
      .rd_clk(m_clk), .rd_rst_n(m_rst_n), .m_axis_tvalid(m_axil_awvalid), .m_axis_tready(m_axil_awready),
      .m_axis_tdata({m_axil_awprot, m_axil_awaddr}), .m_axis_tlast(), .rd_level());

  axis_async_fifo #(.DATA_WIDTH(36), .ADDR_WIDTH(FIFO_ADDR_W), .SYNC_STAGES(SYNC_STAGES), .HAS_TLAST(0),
                    .EN_LEVEL(0)) u_w (
      .wr_clk(s_clk), .wr_rst_n(s_rst_n), .s_axis_tvalid(s_axil_wvalid), .s_axis_tready(s_axil_wready),
      .s_axis_tdata({s_axil_wstrb, s_axil_wdata}), .s_axis_tlast(1'b0), .wr_level(),
      .rd_clk(m_clk), .rd_rst_n(m_rst_n), .m_axis_tvalid(m_axil_wvalid), .m_axis_tready(m_axil_wready),
      .m_axis_tdata({m_axil_wstrb, m_axil_wdata}), .m_axis_tlast(), .rd_level());

  axis_async_fifo #(.DATA_WIDTH(AW_BITS), .ADDR_WIDTH(FIFO_ADDR_W), .SYNC_STAGES(SYNC_STAGES), .HAS_TLAST(0),
                    .EN_LEVEL(0)) u_ar (
      .wr_clk(s_clk), .wr_rst_n(s_rst_n), .s_axis_tvalid(s_axil_arvalid), .s_axis_tready(s_axil_arready),
      .s_axis_tdata({s_axil_arprot, s_axil_araddr}), .s_axis_tlast(1'b0), .wr_level(),
      .rd_clk(m_clk), .rd_rst_n(m_rst_n), .m_axis_tvalid(m_axil_arvalid), .m_axis_tready(m_axil_arready),
      .m_axis_tdata({m_axil_arprot, m_axil_araddr}), .m_axis_tlast(), .rd_level());

  axis_async_fifo #(.DATA_WIDTH(2), .ADDR_WIDTH(FIFO_ADDR_W), .SYNC_STAGES(SYNC_STAGES), .HAS_TLAST(0),
                    .EN_LEVEL(0)) u_b (
      .wr_clk(m_clk), .wr_rst_n(m_rst_n), .s_axis_tvalid(m_axil_bvalid), .s_axis_tready(m_axil_bready),
      .s_axis_tdata(m_axil_bresp), .s_axis_tlast(1'b0), .wr_level(),
      .rd_clk(s_clk), .rd_rst_n(s_rst_n), .m_axis_tvalid(s_axil_bvalid), .m_axis_tready(s_axil_bready),
      .m_axis_tdata(s_axil_bresp), .m_axis_tlast(), .rd_level());

  axis_async_fifo #(.DATA_WIDTH(34), .ADDR_WIDTH(FIFO_ADDR_W), .SYNC_STAGES(SYNC_STAGES), .HAS_TLAST(0),
                    .EN_LEVEL(0)) u_r (
      .wr_clk(m_clk), .wr_rst_n(m_rst_n), .s_axis_tvalid(m_axil_rvalid), .s_axis_tready(m_axil_rready),
      .s_axis_tdata({m_axil_rresp, m_axil_rdata}), .s_axis_tlast(1'b0), .wr_level(),
      .rd_clk(s_clk), .rd_rst_n(s_rst_n), .m_axis_tvalid(s_axil_rvalid), .m_axis_tready(s_axil_rready),
      .m_axis_tdata({s_axil_rresp, s_axil_rdata}), .m_axis_tlast(), .rd_level());
  /* verilator lint_on PINCONNECTEMPTY */
endmodule

`default_nettype wire
