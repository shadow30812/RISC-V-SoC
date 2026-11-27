// axi_lite_slave.sv -- generic AXI4-Lite slave front end.
//
// Converts the five AXI4-Lite channels into a simple register-bank request
// interface, so every slave (the FFT control block here, every SoC slave in
// Project 3) shares one verified protocol implementation.
//
// AXI side
//   * AW and W are accepted independently into holding registers; nothing
//     assumes they arrive together or in a particular order.
//   * A write request is issued to the bank once both are held and no B
//     response is pending; a read request once AR is held and no R response
//     is pending.  One write and one read can be in progress at once; each
//     channel pair completes in order (AXI4-Lite has no IDs).
//   * All outputs (xREADY, BVALID/BRESP, RVALID/RDATA/RRESP) come from flops.
//
// Register-bank side (wait states allowed)
//   wr_req  held high with wr_addr/wr_data/wr_strb stable until the bank
//           answers wr_ack = 1 (wr_err = 1 in that cycle -> SLVERR).
//   rd_req  held high with rd_addr stable until rd_ack = 1; rd_data and
//           rd_err are sampled in that cycle.
//   A request is acknowledged exactly once, so a bank may give a read side
//   effects (e.g. popping a FIFO) on rd_req && rd_ack.
//   A bank that answers combinationally (ack = req) gives the minimum
//   latency: B/R valid two cycles after the address/data handshakes.
//
// AWPROT/ARPROT are accepted and ignored (no protection checking).

`default_nettype none

module axi_lite_slave #(
  parameter int ADDR_W = 8,
  parameter int DATA_W = 32
) (
  input  wire logic                 clk,
  input  wire logic                 rst_n,
  // AXI4-Lite slave port
  input  wire logic [ADDR_W-1:0]    s_axil_awaddr,
  input  wire logic [2:0]           s_axil_awprot,
  input  wire logic                 s_axil_awvalid,
  output logic                      s_axil_awready,
  input  wire logic [DATA_W-1:0]    s_axil_wdata,
  input  wire logic [DATA_W/8-1:0]  s_axil_wstrb,
  input  wire logic                 s_axil_wvalid,
  output logic                      s_axil_wready,
  output logic [1:0]                s_axil_bresp,
  output logic                      s_axil_bvalid,
  input  wire logic                 s_axil_bready,
  input  wire logic [ADDR_W-1:0]    s_axil_araddr,
  input  wire logic [2:0]           s_axil_arprot,
  input  wire logic                 s_axil_arvalid,
  output logic                      s_axil_arready,
  output logic [DATA_W-1:0]         s_axil_rdata,
  output logic [1:0]                s_axil_rresp,
  output logic                      s_axil_rvalid,
  input  wire logic                 s_axil_rready,
  // register-bank interface
  output logic                      wr_req,
  output logic [ADDR_W-1:0]         wr_addr,
  output logic [DATA_W-1:0]         wr_data,
  output logic [DATA_W/8-1:0]       wr_strb,
  input  wire logic                 wr_ack,
  input  wire logic                 wr_err,
  output logic                      rd_req,
  output logic [ADDR_W-1:0]         rd_addr,
  input  wire logic                 rd_ack,
  input  wire logic [DATA_W-1:0]    rd_data,
  input  wire logic                 rd_err
);
  localparam logic [1:0] RESP_OKAY   = 2'b00;
  localparam logic [1:0] RESP_SLVERR = 2'b10;

  // ---------------- write path ----------------
  logic aw_full, w_full;

  assign s_axil_awready = !aw_full;
  assign s_axil_wready  = !w_full;
  assign wr_req         = aw_full && w_full && !s_axil_bvalid;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      aw_full       <= 1'b0;
      w_full        <= 1'b0;
      s_axil_bvalid <= 1'b0;
      s_axil_bresp  <= RESP_OKAY;
    end else begin
      if (s_axil_awvalid && s_axil_awready) aw_full <= 1'b1;
      if (s_axil_wvalid && s_axil_wready)   w_full  <= 1'b1;
      if (wr_req && wr_ack) begin
        aw_full       <= 1'b0;          // holding registers free for the next write
        w_full        <= 1'b0;
        s_axil_bvalid <= 1'b1;
        s_axil_bresp  <= wr_err ? RESP_SLVERR : RESP_OKAY;
      end else if (s_axil_bvalid && s_axil_bready) begin
        s_axil_bvalid <= 1'b0;
      end
    end
  end

  always_ff @(posedge clk) begin
    if (s_axil_awvalid && s_axil_awready) wr_addr <= s_axil_awaddr;
    if (s_axil_wvalid && s_axil_wready) begin
      wr_data <= s_axil_wdata;
      wr_strb <= s_axil_wstrb;
    end
  end

  // ---------------- read path ----------------
  logic ar_full;

  assign s_axil_arready = !ar_full;
  assign rd_req         = ar_full && !s_axil_rvalid;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      ar_full       <= 1'b0;
      s_axil_rvalid <= 1'b0;
      s_axil_rresp  <= RESP_OKAY;
    end else begin
      if (s_axil_arvalid && s_axil_arready) ar_full <= 1'b1;
      if (rd_req && rd_ack) begin
        ar_full       <= 1'b0;
        s_axil_rvalid <= 1'b1;
        s_axil_rresp  <= rd_err ? RESP_SLVERR : RESP_OKAY;
      end else if (s_axil_rvalid && s_axil_rready) begin
        s_axil_rvalid <= 1'b0;
      end
    end
  end

  always_ff @(posedge clk) begin
    if (s_axil_arvalid && s_axil_arready) rd_addr <= s_axil_araddr;
    if (rd_req && rd_ack) s_axil_rdata <= rd_err ? '0 : rd_data;
  end

  /* verilator lint_off UNUSEDSIGNAL */
  logic unused_prot;
  assign unused_prot = ^{s_axil_awprot, s_axil_arprot};
  /* verilator lint_on UNUSEDSIGNAL */
endmodule : axi_lite_slave

`default_nettype wire
