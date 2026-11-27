// axis_fault_fifo.sv -- FAULT-INJECTION wrapper (simulation only; never in a design).
//
// Same ports and parameters as Project 1's axis_async_fifo, but the FIFO core
// is one of Project 1's fault-injection variants (deps/async_fifo/
// fault_injection/), chosen by KIND:
//   0  broken_binary_cdc  pointers cross in binary (multi-bit skew hazard)
//   1  broken_sync_cdc    pointers cross through one flop, from combinational
//                         next-state logic
//   2  skewed_gray_cdc    the correct Gray design with the same per-bit skew
//                         model: the control, which must pass
// The per-bit skew comes from Project 1's cdc_skew_model (+SKEW_PS=<ps>).
// soc_top uses this module for the RX (result) FIFO only when it is compiled
// with +define+SOC_RX_FIFO_FAULT=<KIND> (scripts/run_system.py, suite faults).
// The TLAST handling mirrors axis_async_fifo (TLAST rides as the MSB, gated
// by TVALID).

`default_nettype none

module axis_fault_fifo #(
    parameter int unsigned DATA_WIDTH  = 32,
    parameter int unsigned ADDR_WIDTH  = 4,
    parameter int unsigned SYNC_STAGES = 2,
    parameter int unsigned HAS_TLAST   = 1,
    parameter int unsigned EN_LEVEL    = 0,
    parameter int unsigned KIND        = 0
) (
    input  wire logic                  wr_clk,
    input  wire logic                  wr_rst_n,
    input  wire logic                  s_axis_tvalid,
    output      logic                  s_axis_tready,
    input  wire logic [DATA_WIDTH-1:0] s_axis_tdata,
    input  wire logic                  s_axis_tlast,
    output      logic [  ADDR_WIDTH:0] wr_level,
    input  wire logic                  rd_clk,
    input  wire logic                  rd_rst_n,
    output      logic                  m_axis_tvalid,
    input  wire logic                  m_axis_tready,
    output      logic [DATA_WIDTH-1:0] m_axis_tdata,
    output      logic                  m_axis_tlast,
    output      logic [  ADDR_WIDTH:0] rd_level
);
  localparam int unsigned FIFO_W = DATA_WIDTH + HAS_TLAST;

  logic              wfull, rempty, winc, rinc;
  logic [FIFO_W-1:0] wdata, rdata;

  assign s_axis_tready = !wfull;
  assign winc          = s_axis_tvalid && s_axis_tready;
  assign m_axis_tvalid = !rempty;
  assign rinc          = m_axis_tvalid && m_axis_tready;

  generate
    if (HAS_TLAST == 1) begin : gen_tlast
      assign wdata        = {s_axis_tlast, s_axis_tdata};
      assign m_axis_tdata = rdata[DATA_WIDTH-1:0];
      assign m_axis_tlast = rdata[DATA_WIDTH] && !rempty;
    end else begin : gen_no_tlast
      assign wdata        = s_axis_tdata;
      assign m_axis_tdata = rdata;
      assign m_axis_tlast = 1'b0;
    end

    if (KIND == 0) begin : g_binary
      broken_binary_cdc #(.DATA_WIDTH(FIFO_W), .ADDR_WIDTH(ADDR_WIDTH), .SYNC_STAGES(SYNC_STAGES),
                          .EN_LEVEL(EN_LEVEL)) u_fifo (
          .wclk(wr_clk), .wrst_n(wr_rst_n), .winc(winc), .wdata(wdata), .wfull(wfull), .wr_level(wr_level),
          .rclk(rd_clk), .rrst_n(rd_rst_n), .rinc(rinc), .rdata(rdata), .rempty(rempty), .rd_level(rd_level));
    end else if (KIND == 1) begin : g_sync
      broken_sync_cdc #(.DATA_WIDTH(FIFO_W), .ADDR_WIDTH(ADDR_WIDTH), .SYNC_STAGES(SYNC_STAGES),
                        .EN_LEVEL(EN_LEVEL)) u_fifo (
          .wclk(wr_clk), .wrst_n(wr_rst_n), .winc(winc), .wdata(wdata), .wfull(wfull), .wr_level(wr_level),
          .rclk(rd_clk), .rrst_n(rd_rst_n), .rinc(rinc), .rdata(rdata), .rempty(rempty), .rd_level(rd_level));
    end else begin : g_control
      skewed_gray_cdc #(.DATA_WIDTH(FIFO_W), .ADDR_WIDTH(ADDR_WIDTH), .SYNC_STAGES(SYNC_STAGES),
                        .EN_LEVEL(EN_LEVEL)) u_fifo (
          .wclk(wr_clk), .wrst_n(wr_rst_n), .winc(winc), .wdata(wdata), .wfull(wfull), .wr_level(wr_level),
          .rclk(rd_clk), .rrst_n(rd_rst_n), .rinc(rinc), .rdata(rdata), .rempty(rempty), .rd_level(rd_level));
    end
  endgenerate
endmodule

`default_nettype wire
