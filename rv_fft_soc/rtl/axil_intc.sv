// axil_intc.sv -- small level-sensitive interrupt controller for irq_external
// (Project 5, docs/dma_design.md section 7). Base 0x8005_0000.
//
//   0x0 PENDING  R   RAW & ENABLE
//   0x4 ENABLE   RW  one bit per source
//   0x8 CLAIM    R   the lowest pending source number (1-based), 0 if none
//                W   "complete": accepted, no effect (the sources are levels:
//                    a source stays pending until the handler clears it at the
//                    device, so no gateway state is needed)
//   0xC RAW      R   the source lines
//   anything else, a write to PENDING / RAW, or WSTRB != 4'hF: SLVERR
//
// irq = |PENDING drives the core's irq_external. Sources (SoC v2.0):
// 1 MM2S done, 2 S2MM done, 3 DMA error, 4 reserved (kf_accel step_done in v2.1).
//
// Why not a PLIC: one hart and a handful of level sources. A PLIC's
// priorities, thresholds and gateways would add registers and tests and change
// nothing here; CLAIM still gives the handler one register to dispatch on.
// Front end: fft_amba's axi_lite_slave; the bank answers in the cycle of the request.

`default_nettype none

module axil_intc #(
  parameter int N_SRC = 4
) (
  input  wire logic             clk,
  input  wire logic             rst_n,
  input  wire logic [3:0]       s_axil_awaddr,
  input  wire logic [2:0]       s_axil_awprot,
  input  wire logic             s_axil_awvalid,
  output logic                  s_axil_awready,
  input  wire logic [31:0]      s_axil_wdata,
  input  wire logic [3:0]       s_axil_wstrb,
  input  wire logic             s_axil_wvalid,
  output logic                  s_axil_wready,
  output logic      [1:0]       s_axil_bresp,
  output logic                  s_axil_bvalid,
  input  wire logic             s_axil_bready,
  input  wire logic [3:0]       s_axil_araddr,
  input  wire logic [2:0]       s_axil_arprot,
  input  wire logic             s_axil_arvalid,
  output logic                  s_axil_arready,
  output logic      [31:0]      s_axil_rdata,
  output logic      [1:0]       s_axil_rresp,
  output logic                  s_axil_rvalid,
  input  wire logic             s_axil_rready,
  input  wire logic [N_SRC-1:0] src,
  output logic                  irq
);
  logic        wr_req, wr_ack, wr_err, rd_req, rd_ack, rd_err;
  logic [3:0]  wr_addr, rd_addr;
  logic [31:0] wr_data, rd_data;
  logic [3:0]  wr_strb;
  logic [N_SRC-1:0] enable;

  axi_lite_slave #(.ADDR_W(4), .DATA_W(32)) u_regs (
      .clk(clk), .rst_n(rst_n),
      .s_axil_awaddr(s_axil_awaddr), .s_axil_awprot(s_axil_awprot), .s_axil_awvalid(s_axil_awvalid),
      .s_axil_awready(s_axil_awready), .s_axil_wdata(s_axil_wdata), .s_axil_wstrb(s_axil_wstrb),
      .s_axil_wvalid(s_axil_wvalid), .s_axil_wready(s_axil_wready), .s_axil_bresp(s_axil_bresp),
      .s_axil_bvalid(s_axil_bvalid), .s_axil_bready(s_axil_bready), .s_axil_araddr(s_axil_araddr),
      .s_axil_arprot(s_axil_arprot), .s_axil_arvalid(s_axil_arvalid), .s_axil_arready(s_axil_arready),
      .s_axil_rdata(s_axil_rdata), .s_axil_rresp(s_axil_rresp), .s_axil_rvalid(s_axil_rvalid),
      .s_axil_rready(s_axil_rready),
      .wr_req(wr_req), .wr_addr(wr_addr), .wr_data(wr_data), .wr_strb(wr_strb), .wr_ack(wr_ack), .wr_err(wr_err),
      .rd_req(rd_req), .rd_addr(rd_addr), .rd_ack(rd_ack), .rd_data(rd_data), .rd_err(rd_err));

  wire [N_SRC-1:0] pending = src & enable;
  assign irq = |pending;

  // lowest pending source, 1-based
  logic [31:0] claim;
  always_comb begin
    claim = 32'd0;
    for (int i = N_SRC - 1; i >= 0; i--) if (pending[i]) claim = 32'(i + 1);
  end

  wire wr_ok = (wr_strb == 4'hF) && (wr_addr == 4'h4 || wr_addr == 4'h8);
  assign wr_ack = wr_req;
  assign wr_err = !wr_ok;
  assign rd_ack = rd_req;
  always_comb begin
    rd_err = 1'b0;
    case (rd_addr)
      4'h0: rd_data = 32'(pending);
      4'h4: rd_data = 32'(enable);
      4'h8: rd_data = claim;
      4'hC: rd_data = 32'(src);
      default: begin rd_data = 32'h0; rd_err = 1'b1; end
    endcase
  end

  always_ff @(posedge clk) begin
    if (!rst_n) enable <= '0;
    else if (wr_req && wr_ok && wr_addr == 4'h4) enable <= wr_data[N_SRC-1:0];
  end

  /* verilator lint_off UNUSEDSIGNAL */
  logic unused;
  assign unused = ^{wr_data[31:N_SRC]};
  /* verilator lint_on UNUSEDSIGNAL */
endmodule

`default_nettype wire
