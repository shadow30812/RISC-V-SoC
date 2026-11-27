// axil2axis_tx.sv -- sample TX port: AXI4-Lite register writes -> AXI4-Stream
// beats into the TX FIFO (docs/memory_map.md section 6).
//
//   0x0 DATA       W  push {imag, real} with TLAST = 0
//   0x4 DATA_LAST  W  push with TLAST = 1
//   0x8 STATUS     R  [15:0] FREE = DEPTH - wr_level, 0 when FULL (wr_level is
//                     conservative, so FREE never exceeds the true free space)
//                     [16] FULL
//   anything else: SLVERR, as is a read of DATA / DATA_LAST, a write of STATUS,
//   or a DATA / DATA_LAST write with WSTRB != 4'hF (nothing is pushed)
//
// Blocking: a DATA / DATA_LAST write is acknowledged to the front end
// (fft_amba's axi_lite_slave) only in the cycle its beat is handshaken:
//   m_axis_tvalid = wr_req && push-able,  wr_ack = m_axis_tready
// so the B response is withheld while the FIFO is full and the CPU's store
// stalls; exactly one beat per acknowledged write. TVALID depends only on
// flops (wr_req, the held address / strobe), never on TREADY, and it stays up
// with stable TDATA / TLAST until the handshake because wr_req is held until
// wr_ack. TLAST is gated by TVALID (Project 1's AXI4-Stream checker rule).

`default_nettype none

module axil2axis_tx #(
  parameter int DEPTH   = 16,  // TX FIFO depth (for FREE)
  parameter int LEVEL_W = 5    // width of the FIFO's wr_level (ADDR_WIDTH + 1)
) (
  input  wire logic               clk,
  input  wire logic               rst_n,
  // AXI4-Lite slave
  input  wire logic [ 3:0]        s_axil_awaddr,
  input  wire logic [ 2:0]        s_axil_awprot,
  input  wire logic               s_axil_awvalid,
  output logic                    s_axil_awready,
  input  wire logic [31:0]        s_axil_wdata,
  input  wire logic [ 3:0]        s_axil_wstrb,
  input  wire logic               s_axil_wvalid,
  output logic                    s_axil_wready,
  output logic      [ 1:0]        s_axil_bresp,
  output logic                    s_axil_bvalid,
  input  wire logic               s_axil_bready,
  input  wire logic [ 3:0]        s_axil_araddr,
  input  wire logic [ 2:0]        s_axil_arprot,
  input  wire logic               s_axil_arvalid,
  output logic                    s_axil_arready,
  output logic      [31:0]        s_axil_rdata,
  output logic      [ 1:0]        s_axil_rresp,
  output logic                    s_axil_rvalid,
  input  wire logic               s_axil_rready,
  // AXI4-Stream master, to the TX FIFO write side
  output logic                    m_axis_tvalid,
  input  wire logic               m_axis_tready,
  output logic      [31:0]        m_axis_tdata,
  output logic                    m_axis_tlast,
  input  wire logic [LEVEL_W-1:0] wr_level
);
  generate
    if (DEPTH > 65535 || DEPTH < 1) begin : g_bad_depth
      $fatal(1, "axil2axis_tx: DEPTH must fit the 16-bit FREE field");
    end
  endgenerate

  logic [3:0]  wr_addr, rd_addr;
  logic [31:0] wr_data, rd_data;
  logic [3:0]  wr_strb;
  logic        wr_req, rd_req, wr_ack, wr_err, rd_err;

  axi_lite_slave #(.ADDR_W(4), .DATA_W(32)) u_axil (
      .clk(clk), .rst_n(rst_n),
      .s_axil_awaddr(s_axil_awaddr), .s_axil_awprot(s_axil_awprot), .s_axil_awvalid(s_axil_awvalid),
      .s_axil_awready(s_axil_awready), .s_axil_wdata(s_axil_wdata), .s_axil_wstrb(s_axil_wstrb),
      .s_axil_wvalid(s_axil_wvalid), .s_axil_wready(s_axil_wready), .s_axil_bresp(s_axil_bresp),
      .s_axil_bvalid(s_axil_bvalid), .s_axil_bready(s_axil_bready), .s_axil_araddr(s_axil_araddr),
      .s_axil_arprot(s_axil_arprot), .s_axil_arvalid(s_axil_arvalid), .s_axil_arready(s_axil_arready),
      .s_axil_rdata(s_axil_rdata), .s_axil_rresp(s_axil_rresp), .s_axil_rvalid(s_axil_rvalid),
      .s_axil_rready(s_axil_rready),
      .wr_req(wr_req), .wr_addr(wr_addr), .wr_data(wr_data), .wr_strb(wr_strb), .wr_ack(wr_ack), .wr_err(wr_err),
      .rd_req(rd_req), .rd_addr(rd_addr), .rd_ack(rd_req), .rd_data(rd_data), .rd_err(rd_err));

  // write side: DATA (0x0) and DATA_LAST (0x4) push, with a full strobe
  wire push_ok = (wr_addr[3] == 1'b0) && (wr_strb == 4'hF);

  assign m_axis_tvalid = wr_req && push_ok;
  assign m_axis_tdata  = wr_data;
  assign m_axis_tlast  = m_axis_tvalid && wr_addr[2];  // never high without TVALID (Project 1 contract)
  assign wr_ack        = push_ok ? m_axis_tready : 1'b1;  // errors answer at once
  assign wr_err        = !push_ok;

  // read side: STATUS (0x8) only
  // FREE = 0 whenever FULL: the FIFO's wfull is a flop and its wr_level is
  // combinational, so for a cycle after a read crosses they can disagree;
  // both are conservative, and STATUS reports the consistent (smaller) pair
  wire        full = !m_axis_tready;
  wire [16:0] free = full ? 17'd0 : 17'(DEPTH) - 17'(wr_level);
  assign rd_err  = (rd_addr[3:2] != 2'b10);
  assign rd_data = {15'h0, full, free[15:0]};

  /* verilator lint_off UNUSEDSIGNAL */
  logic unused;
  assign unused = ^{wr_addr[1:0], rd_addr[1:0], rd_req, free[16]};
  /* verilator lint_on UNUSEDSIGNAL */
endmodule

`default_nettype wire
