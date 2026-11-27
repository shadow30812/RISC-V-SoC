// axis2axil_rx.sv -- result RX port: AXI4-Stream beats from the RX FIFO ->
// AXI4-Lite register reads (docs/memory_map.md section 7).
//
//   0x0 DATA    R  pop the head beat, return {imag, real}; its TLAST goes to
//                  STATUS.LAST_POPPED
//   0x4 STATUS  R  [15:0] LEVEL = rd_level, 0 when EMPTY (conservative: never
//                  more than the true occupancy) [16] EMPTY [17] HEAD_LAST (TLAST of the
//                  head beat, 0 when empty) [18] LAST_POPPED
//   anything else, and every write: SLVERR, no side effect
//
// Blocking: a DATA read is acknowledged to the front end (fft_amba's
// axi_lite_slave) only in the cycle a beat is handshaken:
//   s_axis_tready = rd_req && addr is DATA,  rd_ack = s_axis_tvalid
// so the R response is withheld while the FIFO is empty and the CPU's load
// stalls; exactly one pop per acknowledged read (the front end acknowledges
// each request once). A STATUS read never pops.

`default_nettype none

module axis2axil_rx #(
  parameter int LEVEL_W = 9  // width of the FIFO's rd_level (ADDR_WIDTH + 1), at most 16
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
  // AXI4-Stream slave, from the RX FIFO read side
  input  wire logic               s_axis_tvalid,
  output logic                    s_axis_tready,
  input  wire logic [31:0]        s_axis_tdata,
  input  wire logic               s_axis_tlast,
  input  wire logic [LEVEL_W-1:0] rd_level
);
  generate
    if (LEVEL_W > 16 || LEVEL_W < 1) begin : g_bad_level
      $fatal(1, "axis2axil_rx: LEVEL_W must fit the 16-bit LEVEL field");
    end
  endgenerate

  logic [3:0]  wr_addr, rd_addr;
  logic [31:0] wr_data, rd_data;
  logic [3:0]  wr_strb;
  logic        wr_req, rd_req, rd_ack, rd_err;
  logic        last_popped;

  axi_lite_slave #(.ADDR_W(4), .DATA_W(32)) u_axil (
      .clk(clk), .rst_n(rst_n),
      .s_axil_awaddr(s_axil_awaddr), .s_axil_awprot(s_axil_awprot), .s_axil_awvalid(s_axil_awvalid),
      .s_axil_awready(s_axil_awready), .s_axil_wdata(s_axil_wdata), .s_axil_wstrb(s_axil_wstrb),
      .s_axil_wvalid(s_axil_wvalid), .s_axil_wready(s_axil_wready), .s_axil_bresp(s_axil_bresp),
      .s_axil_bvalid(s_axil_bvalid), .s_axil_bready(s_axil_bready), .s_axil_araddr(s_axil_araddr),
      .s_axil_arprot(s_axil_arprot), .s_axil_arvalid(s_axil_arvalid), .s_axil_arready(s_axil_arready),
      .s_axil_rdata(s_axil_rdata), .s_axil_rresp(s_axil_rresp), .s_axil_rvalid(s_axil_rvalid),
      .s_axil_rready(s_axil_rready),
      .wr_req(wr_req), .wr_addr(wr_addr), .wr_data(wr_data), .wr_strb(wr_strb), .wr_ack(wr_req), .wr_err(1'b1),
      .rd_req(rd_req), .rd_addr(rd_addr), .rd_ack(rd_ack), .rd_data(rd_data), .rd_err(rd_err));

  // LEVEL = 0 whenever EMPTY: the FIFO's rempty is a flop and its rd_level is
  // combinational, so for a cycle after a write crosses they can disagree;
  // both are conservative, and STATUS reports the consistent (smaller) pair
  wire [15:0] level = s_axis_tvalid ? 16'(rd_level) : 16'h0;

  wire is_data   = (rd_addr[3:2] == 2'b00);
  wire is_status = (rd_addr[3:2] == 2'b01);

  assign s_axis_tready = rd_req && is_data;
  assign rd_ack        = is_data ? s_axis_tvalid : 1'b1;
  assign rd_err        = !(is_data || is_status);
  assign rd_data       = is_data ? s_axis_tdata
                                 : {13'h0, last_popped, s_axis_tvalid && s_axis_tlast, !s_axis_tvalid,
                                    level};

  always_ff @(posedge clk) begin
    if (!rst_n) last_popped <= 1'b0;
    else if (s_axis_tvalid && s_axis_tready) last_popped <= s_axis_tlast;
  end

  /* verilator lint_off UNUSEDSIGNAL */
  logic unused;
  assign unused = ^{wr_addr, wr_data, wr_strb, rd_addr[1:0]};
  /* verilator lint_on UNUSEDSIGNAL */
endmodule

`default_nettype wire
