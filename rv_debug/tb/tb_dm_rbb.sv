// tb_dm_rbb.sv -- rv_debug_top with the stub hart and memory models, for OpenOCD over remote_bitbang
// (Phases 2-3). The pins and clocks are driven from C++ (tb/rbb_main.cpp).
//   instruction RAM  16 KB at 0x0000_0000 (behind the debug port)
//   data RAM         16 KB at 0x0001_0000 (an AXI4 single-beat slave; outside -> SLVERR)
//   MMIO             64 words at 0x8000_0000 (an AXI4-Lite slave; elsewhere -> DECERR; offset 0xFC -> SLVERR)
`default_nettype none

module tb_dm_rbb #(parameter int HART_REG_LAT = 2, parameter int MMIO_LAT = 0) (
  input wire logic clk,
  input wire logic ext_rst_n,
  input wire logic tck,
  input wire logic tms,
  input wire logic tdi,
  input wire logic trst_n,
  output logic     tdo,
  output logic     ndmreset_o,
  output logic     halted_o
);
  logic rst_n, hart_rst_n;
  rst_sync #(.STAGES(2)) u_rs (.clk(clk), .arst_n(ext_rst_n), .rst_n(rst_n));

  logic halt_req, resume_req, hart_halted, hart_resume_ack, reg_req, reg_we, reg_ack, reg_err, ndmreset;
  logic [15:0] reg_no;
  logic [31:0] reg_wdata, reg_rdata;
  logic imem_en, imem_we;
  logic [3:0] imem_be;
  logic [11:0] imem_addr;
  logic [31:0] imem_wdata, imem_rdata;
  logic [31:0] awaddr, wdata, araddr, rdata, l_awaddr, l_wdata, l_araddr, l_rdata;
  logic [3:0] wstrb, l_wstrb;
  logic [1:0] bresp, rresp, l_bresp, l_rresp;
  logic awvalid, awready, wvalid, wready, bvalid, bready, arvalid, arready, rvalid, rready;
  logic l_awvalid, l_awready, l_wvalid, l_wready, l_bvalid, l_bready, l_arvalid, l_arready, l_rvalid, l_rready;

  rst_sync #(.STAGES(2)) u_rh (.clk(clk), .arst_n(ext_rst_n & !ndmreset), .rst_n(hart_rst_n));

  rv_debug_top #(.RAM_ADDR_WIDTH(12)) dut (
      .tck(tck), .tms(tms), .tdi(tdi), .trst_n(trst_n), .tdo(tdo),
      .ext_rst_n(ext_rst_n), .clk(clk), .rst_n(rst_n),
      .halt_req(halt_req), .resume_req(resume_req), .hart_halted(hart_halted),
      .hart_resume_ack(hart_resume_ack), .hart_unavail(!hart_rst_n),
      .reg_req(reg_req), .reg_we(reg_we), .reg_no(reg_no), .reg_wdata(reg_wdata), .reg_ack(reg_ack),
      .reg_err(reg_err), .reg_rdata(reg_rdata), .ndmreset(ndmreset),
      .imem_en(imem_en), .imem_we(imem_we), .imem_be(imem_be), .imem_addr(imem_addr),
      .imem_wdata(imem_wdata), .imem_rdata(imem_rdata),
      .m_axi_awaddr(awaddr), .m_axi_awvalid(awvalid), .m_axi_awready(awready), .m_axi_wdata(wdata),
      .m_axi_wstrb(wstrb), .m_axi_wvalid(wvalid), .m_axi_wready(wready), .m_axi_bresp(bresp),
      .m_axi_bvalid(bvalid), .m_axi_bready(bready), .m_axi_araddr(araddr), .m_axi_arvalid(arvalid),
      .m_axi_arready(arready), .m_axi_rdata(rdata), .m_axi_rresp(rresp), .m_axi_rvalid(rvalid),
      .m_axi_rready(rready),
      .m_axil_awaddr(l_awaddr), .m_axil_awvalid(l_awvalid), .m_axil_awready(l_awready), .m_axil_wdata(l_wdata),
      .m_axil_wstrb(l_wstrb), .m_axil_wvalid(l_wvalid), .m_axil_wready(l_wready), .m_axil_bresp(l_bresp),
      .m_axil_bvalid(l_bvalid), .m_axil_bready(l_bready), .m_axil_araddr(l_araddr), .m_axil_arvalid(l_arvalid),
      .m_axil_arready(l_arready), .m_axil_rdata(l_rdata), .m_axil_rresp(l_rresp), .m_axil_rvalid(l_rvalid),
      .m_axil_rready(l_rready));

  hart_stub #(.REG_LAT(HART_REG_LAT)) u_hart (
      .clk(clk), .rst_n(hart_rst_n), .halt_req(halt_req), .resume_req(resume_req), .halted(hart_halted),
      .resume_ack(hart_resume_ack), .reg_req(reg_req), .reg_we(reg_we), .reg_no(reg_no), .reg_wdata(reg_wdata),
      .reg_ack(reg_ack), .reg_err(reg_err), .reg_rdata(reg_rdata));

  assign ndmreset_o = ndmreset;
  assign halted_o   = hart_halted;

  // ---------------- instruction RAM (synchronous, byte enables)
  logic [31:0] imem [4096];
  always_ff @(posedge clk)
    if (imem_en) begin
      for (int b = 0; b < 4; b++) if (imem_we && imem_be[b]) imem[imem_addr][8*b +: 8] <= imem_wdata[8*b +: 8];
      imem_rdata <= imem[imem_addr];
    end

  // ---------------- data RAM: AXI4 single-beat slave (AW and W may come in any order)
  logic [31:0] dmem [4096];
  logic aw_got, w_got;
  logic [31:0] aw_q, w_q;
  logic [3:0] ws_q;
  wire logic [31:0] wa = aw_got ? aw_q : awaddr;
  wire logic in_d_w = wa >= 32'h1_0000 && wa < 32'h1_4000;
  assign awready = !aw_got && !bvalid;
  assign wready  = !w_got && !bvalid;
  always_ff @(posedge clk or negedge rst_n)
    if (!rst_n) begin aw_got <= 0; w_got <= 0; bvalid <= 0; bresp <= 0; aw_q <= 0; w_q <= 0; ws_q <= 0; end
    else begin
      if (awvalid && awready) begin aw_got <= 1; aw_q <= awaddr; end
      if (wvalid && wready) begin w_got <= 1; w_q <= wdata; ws_q <= wstrb; end
      if (aw_got && w_got && !bvalid) begin
        bvalid <= 1; bresp <= (aw_q >= 32'h1_0000 && aw_q < 32'h1_4000) ? 2'b00 : 2'b10;
        if (aw_q >= 32'h1_0000 && aw_q < 32'h1_4000)
          for (int b = 0; b < 4; b++) if (ws_q[b]) dmem[aw_q[13:2]][8*b +: 8] <= w_q[8*b +: 8];
        aw_got <= 0; w_got <= 0;
      end
      if (bvalid && bready) bvalid <= 0;
    end
  assign arready = !rvalid;
  always_ff @(posedge clk or negedge rst_n)
    if (!rst_n) begin rvalid <= 0; rresp <= 0; rdata <= 0; end
    else begin
      if (arvalid && arready) begin
        rvalid <= 1;
        rresp  <= (araddr >= 32'h1_0000 && araddr < 32'h1_4000) ? 2'b00 : 2'b10;
        rdata  <= (araddr >= 32'h1_0000 && araddr < 32'h1_4000) ? dmem[araddr[13:2]] : 32'b0;
      end else if (rvalid && rready) rvalid <= 0;
    end

  // ---------------- MMIO: AXI4-Lite slave, 64 words at 0x8000_0000
  logic [31:0] mmio [64];
  logic l_aw_got, l_w_got;
  logic [31:0] l_aw_q, l_w_q;
  assign l_awready = !l_aw_got && !l_bvalid;
  assign l_wready  = !l_w_got && !l_bvalid;
  function automatic logic [1:0] l_resp(input logic [31:0] a);
    l_resp = (a[31:8] != 24'h80_0000) ? 2'b11 : (a[7:0] == 8'hFC) ? 2'b10 : 2'b00;
  endfunction
  always_ff @(posedge clk or negedge rst_n)
    if (!rst_n) begin l_aw_got <= 0; l_w_got <= 0; l_bvalid <= 0; l_bresp <= 0; l_aw_q <= 0; l_w_q <= 0; end
    else begin
      if (l_awvalid && l_awready) begin l_aw_got <= 1; l_aw_q <= l_awaddr; end
      if (l_wvalid && l_wready) begin l_w_got <= 1; l_w_q <= l_wdata; end
      if (l_aw_got && l_w_got && !l_bvalid) begin
        l_bvalid <= 1; l_bresp <= l_resp(l_aw_q);
        if (l_resp(l_aw_q) == 2'b00) mmio[l_aw_q[7:2]] <= l_w_q;
        l_aw_got <= 0; l_w_got <= 0;
      end
      if (l_bvalid && l_bready) l_bvalid <= 0;
    end
  // reads answer MMIO_LAT cycles late (a slow slave, for the sbbusyerror tests)
  logic [15:0] l_dly;
  logic        l_rpend;
  logic [31:0] l_ar_q;
  assign l_arready = !l_rvalid && !l_rpend;
  always_ff @(posedge clk or negedge rst_n)
    if (!rst_n) begin l_rvalid <= 0; l_rresp <= 0; l_rdata <= 0; l_dly <= 0; l_rpend <= 0; l_ar_q <= 0; end
    else begin
      if (l_arvalid && l_arready) begin l_rpend <= 1; l_ar_q <= l_araddr; l_dly <= 16'(MMIO_LAT); end
      else if (l_rpend && l_dly != 0) l_dly <= l_dly - 1;
      else if (l_rpend) begin
        l_rpend <= 0; l_rvalid <= 1; l_rresp <= l_resp(l_ar_q);
        l_rdata <= l_resp(l_ar_q) == 2'b00 ? mmio[l_ar_q[7:2]] : 32'b0;
      end else if (l_rvalid && l_rready) l_rvalid <= 0;
    end

  initial for (int i = 0; i < 64; i++) mmio[i] = 32'h8000_0000 | 32'(i);
  initial for (int i = 0; i < 4096; i++) begin imem[i] = 32'h0000_0013; dmem[i] = 32'(i); end

  wire logic unused = &{1'b0, l_wstrb, in_d_w};
endmodule

`default_nettype wire
