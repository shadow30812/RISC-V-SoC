// axil_spi.sv -- the RV32I legacy SPI master behind an AXI4-Lite slave
// (docs/memory_map.md section 4).
//
// The register behaviour is RV32I's legacy system.v, unchanged, so programs
// written for the legacy top run as they are:
//   0x0 W  push wdata[7:0] into the SPI TX FIFO (no FULL check, as in system.v)
//   0x0 R  last received byte
//   0x4 W  [0] CPHA [1] CPOL
//   0x4 R  [0] CPHA [1] CPOL [2] TX_FULL [3] TX_EMPTY [4] BUSY [5] RX_VALID
//   0x8, 0xC  SLVERR (system.v answered 0 here; recorded change)
// WSTRB is ignored, as the legacy MMIO port had none. The SPI master
// (core.v / fifo.v / top.v, module `top`) is the copy imported into the RV32I
// Vivado project. One push per acknowledged DATA write: the bank answers in
// the request cycle and the front end acknowledges each request exactly once.

`default_nettype none

module axil_spi (
  input  wire logic        clk,
  input  wire logic        rst_n,
  // AXI4-Lite slave
  input  wire logic [ 3:0] s_axil_awaddr,
  input  wire logic [ 2:0] s_axil_awprot,
  input  wire logic        s_axil_awvalid,
  output logic             s_axil_awready,
  input  wire logic [31:0] s_axil_wdata,
  input  wire logic [ 3:0] s_axil_wstrb,
  input  wire logic        s_axil_wvalid,
  output logic             s_axil_wready,
  output logic      [ 1:0] s_axil_bresp,
  output logic             s_axil_bvalid,
  input  wire logic        s_axil_bready,
  input  wire logic [ 3:0] s_axil_araddr,
  input  wire logic [ 2:0] s_axil_arprot,
  input  wire logic        s_axil_arvalid,
  output logic             s_axil_arready,
  output logic      [31:0] s_axil_rdata,
  output logic      [ 1:0] s_axil_rresp,
  output logic             s_axil_rvalid,
  input  wire logic        s_axil_rready,
  // SPI bus
  input  wire logic        spi_miso,
  output logic             spi_mosi,
  output logic             spi_sclk,
  output logic             spi_cs_n
);
  logic [3:0]  wr_addr, rd_addr;
  logic [31:0] wr_data, rd_data;
  logic [3:0]  wr_strb;
  logic        wr_req, rd_req, wr_err, rd_err;

  axi_lite_slave #(.ADDR_W(4), .DATA_W(32)) u_axil (
      .clk(clk), .rst_n(rst_n),
      .s_axil_awaddr(s_axil_awaddr), .s_axil_awprot(s_axil_awprot), .s_axil_awvalid(s_axil_awvalid),
      .s_axil_awready(s_axil_awready), .s_axil_wdata(s_axil_wdata), .s_axil_wstrb(s_axil_wstrb),
      .s_axil_wvalid(s_axil_wvalid), .s_axil_wready(s_axil_wready), .s_axil_bresp(s_axil_bresp),
      .s_axil_bvalid(s_axil_bvalid), .s_axil_bready(s_axil_bready), .s_axil_araddr(s_axil_araddr),
      .s_axil_arprot(s_axil_arprot), .s_axil_arvalid(s_axil_arvalid), .s_axil_arready(s_axil_arready),
      .s_axil_rdata(s_axil_rdata), .s_axil_rresp(s_axil_rresp), .s_axil_rvalid(s_axil_rvalid),
      .s_axil_rready(s_axil_rready),
      .wr_req(wr_req), .wr_addr(wr_addr), .wr_data(wr_data), .wr_strb(wr_strb), .wr_ack(wr_req), .wr_err(wr_err),
      .rd_req(rd_req), .rd_addr(rd_addr), .rd_ack(rd_req), .rd_data(rd_data), .rd_err(rd_err));

  logic       spi_cpol, spi_cpha;
  logic       spi_full, spi_empty, spi_busy, spi_rx_valid;
  logic [7:0] spi_rx_data;

  assign wr_err = wr_addr[3];  // 0x8, 0xC
  assign rd_err = rd_addr[3];
  wire   spi_wr_en = wr_req && !wr_err && (wr_addr[2] == 1'b0);

  always_comb begin
    if (rd_addr[2] == 1'b0) rd_data = {24'h0, spi_rx_data};
    else rd_data = {26'h0, spi_rx_valid, spi_busy, spi_empty, spi_full, spi_cpol, spi_cpha};
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      spi_cpol <= 1'b0;
      spi_cpha <= 1'b0;
    end else if (wr_req && !wr_err && wr_addr[2]) begin
      spi_cpha <= wr_data[0];
      spi_cpol <= wr_data[1];
    end
  end

  top #(
      .DATA_WIDTH(8),
      .ADDR_WIDTH(3),
      .CLK_DIV   (4)
  ) u_spi (
      .clk     (clk),
      .rst_n   (rst_n),
      .wr_en   (spi_wr_en),
      .wr_data (wr_data[7:0]),
      .full    (spi_full),
      .empty   (spi_empty),
      .cpol    (spi_cpol),
      .cpha    (spi_cpha),
      .miso    (spi_miso),
      .sclk    (spi_sclk),
      .mosi    (spi_mosi),
      .cs_n    (spi_cs_n),
      .rx_data (spi_rx_data),
      .rx_valid(spi_rx_valid),
      .busy    (spi_busy)
  );

  /* verilator lint_off UNUSEDSIGNAL */
  logic unused;
  assign unused = ^{wr_strb, wr_addr[1:0], rd_addr[1:0], wr_data[31:8]};
  /* verilator lint_on UNUSEDSIGNAL */
endmodule

`default_nettype wire
