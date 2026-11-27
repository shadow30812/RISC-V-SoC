// axis_route.sv -- stream routers between the FFT's clk_cpu-side FIFO ports and
// either the programmed-I/O ports (v1.0) or the DMA (Project 5,
// docs/dma_design.md section 5.6). sel = 0: PIO (the reset mode), 1: DMA.
//
//   axis_route_tx  two sources (PIO TX port, DMA MM2S) -> the TX FIFO
//   axis_route_rx  the RX FIFO -> two sinks (PIO RX port, DMA S2MM)
//
// The unselected side sees TREADY = 0 (TX) or TVALID = 0 (RX). Each router
// tracks frames (TLAST-delimited) through it and reports idle: no frame open
// and no beat waiting on any of its inputs. The DMA's MODE register changes
// sel only when both routers are idle; an assertion here reports a change
// that is not (it would split a frame between two owners).
// The TX router and the RX router's PIO side are combinational (no added latency); the RX
// router's DMA side has a one-entry register slice (see axis_route_rx).

`default_nettype none
/* verilator lint_off DECLFILENAME */   // both routers live in this one file

module axis_route_tx (
  input  wire logic        clk,
  input  wire logic        rst_n,
  input  wire logic        sel,
  input  wire logic [31:0] s0_tdata,
  input  wire logic        s0_tlast,
  input  wire logic        s0_tvalid,
  output logic             s0_tready,
  input  wire logic [31:0] s1_tdata,
  input  wire logic        s1_tlast,
  input  wire logic        s1_tvalid,
  output logic             s1_tready,
  output logic [31:0]      m_tdata,
  output logic             m_tlast,
  output logic             m_tvalid,
  input  wire logic        m_tready,
  output logic             idle
);
  logic in_frame;
  assign m_tdata   = sel ? s1_tdata : s0_tdata;
  assign m_tlast   = sel ? s1_tlast : s0_tlast;
  assign m_tvalid  = sel ? s1_tvalid : s0_tvalid;
  assign s0_tready = !sel && m_tready;
  assign s1_tready = sel && m_tready;
  assign idle      = !in_frame && !s0_tvalid && !s1_tvalid;

  always_ff @(posedge clk) begin
    if (!rst_n) in_frame <= 1'b0;
    else if (m_tvalid && m_tready) in_frame <= !m_tlast;
  end

`ifndef SYNTHESIS
  logic sel_q;
  always_ff @(posedge clk) begin
    sel_q <= sel;
    if (rst_n && sel != sel_q && in_frame)
      $display("[ASSERT] t=%0t: axis_route_tx: mode changed inside a frame", $time);
  end
`endif
endmodule

module axis_route_rx (
  input  wire logic        clk,
  input  wire logic        rst_n,
  input  wire logic        sel,
  input  wire logic [31:0] s_tdata,
  input  wire logic        s_tlast,
  input  wire logic        s_tvalid,
  output logic             s_tready,
  output logic [31:0]      m0_tdata,
  output logic             m0_tlast,
  output logic             m0_tvalid,
  input  wire logic        m0_tready,
  output logic [31:0]      m1_tdata,
  output logic             m1_tlast,
  output logic             m1_tvalid,
  input  wire logic        m1_tready,
  output logic             idle
);
  // The DMA side gets a one-entry register slice. The RX FIFO's read data is its memory
  // (written in clk_dsp) read combinationally; on the PIO side it lands in flip-flops, and the
  // CDC sign-off relies on that (Vivado CDC-13: a crossing into a non-flip-flop). Straight into
  // the DMA it would reach LUT-RAM write enables. The slice keeps the FIFO -> flip-flop pattern
  // (docs/v2_findings.md P16); it costs one cycle of latency and none of the rate:
  // s_tready = !full || m1_tready.
  logic        in_frame, r_valid, r_last;
  logic [31:0] r_data;
  wire         take1 = sel && s_tvalid && (!r_valid || m1_tready);

  assign m0_tdata  = s_tdata;
  assign m0_tlast  = !sel && s_tlast && s_tvalid;
  assign m0_tvalid = !sel && s_tvalid;
  assign m1_tdata  = r_data;
  assign m1_tlast  = r_last && r_valid;
  assign m1_tvalid = r_valid;
  assign s_tready  = sel ? (!r_valid || m1_tready) : m0_tready;
  assign idle      = !in_frame && !s_tvalid && !r_valid;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      in_frame <= 1'b0;
      r_valid <= 1'b0; r_last <= 1'b0; r_data <= '0;
    end else begin
      if (s_tvalid && s_tready) in_frame <= !s_tlast;
      if (take1) begin
        r_valid <= 1'b1; r_last <= s_tlast; r_data <= s_tdata;
      end else if (m1_tready) r_valid <= 1'b0;
    end
  end

`ifndef SYNTHESIS
  logic sel_q;
  always_ff @(posedge clk) begin
    sel_q <= sel;
    if (rst_n && sel != sel_q && (in_frame || r_valid))
      $display("[ASSERT] t=%0t: axis_route_rx: mode changed inside a frame", $time);
  end
`endif
endmodule

`default_nettype wire
