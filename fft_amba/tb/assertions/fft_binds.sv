// fft_binds.sv -- attaches every checker to the RTL without touching it.

bind fft_top axis_protocol_sva #(.W(2 * W_IN), .NAME("s_axis")) u_sva_s_axis (
  .clk(clk), .rst_n(rst_n), .tvalid(s_axis_tvalid), .tready(s_axis_tready),
  .tdata(s_axis_tdata), .tlast(s_axis_tlast));

bind fft_top axis_protocol_sva #(.W(2 * OUT_W), .NAME("m_axis")) u_sva_m_axis (
  .clk(clk), .rst_n(rst_n), .tvalid(m_axis_tvalid), .tready(m_axis_tready),
  .tdata(m_axis_tdata), .tlast(m_axis_tlast));

bind fft_top axil_protocol_sva #(.ADDR_W(AXIL_ADDR_W), .DATA_W(32), .NAME("s_axil")) u_sva_s_axil (
  .clk(clk), .rst_n(rst_n),
  .awaddr(s_axil_awaddr), .awprot(s_axil_awprot), .awvalid(s_axil_awvalid), .awready(s_axil_awready),
  .wdata(s_axil_wdata), .wstrb(s_axil_wstrb), .wvalid(s_axil_wvalid), .wready(s_axil_wready),
  .bresp(s_axil_bresp), .bvalid(s_axil_bvalid), .bready(s_axil_bready),
  .araddr(s_axil_araddr), .arprot(s_axil_arprot), .arvalid(s_axil_arvalid), .arready(s_axil_arready),
  .rdata(s_axil_rdata), .rresp(s_axil_rresp), .rvalid(s_axil_rvalid), .rready(s_axil_rready));

bind fft_top fft_top_sva #(.LOG2_N(LOG2_N)) u_sva_top (
  .clk(clk), .rst_n(rst_n), .clr(clr), .sof_push(sof_push),
  .m_axis_tvalid(m_axis_tvalid), .m_axis_tready(m_axis_tready), .m_axis_tlast(m_axis_tlast),
  .cfg_full(cfg_full), .cfg_empty(cfg_empty), .cfg_pop(cfg_pop));

bind fft_stage fft_stage_sva #(.LOG2_D(LOG2_D)) u_sva_stage (
  .clk(clk), .rst_n(rst_n), .clr(clr), .adv(adv), .in_valid(in_valid),
  .out_valid(out_valid), .in_pos(in_pos), .out_pos(out_pos), .dbg_ovf(dbg_ovf));
