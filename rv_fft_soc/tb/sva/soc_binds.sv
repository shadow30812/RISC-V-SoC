// soc_binds.sv -- protocol checkers on soc_top's internal AXI4-Lite links (simulation only).
//
// The FIFOs (Project 1 fifo_binds.sv), the FFT's ports and internals (Project 2
// fft_binds.sv) and the bridge (tb/sva/mmio2axil_sva.sv) bind their own checkers;
// this file covers the bridge -> interconnect link and every interconnect slave port.
// The slaves that exist only in some builds (CLINT: PRECISE; intc and DMA: EN_DMA) get
// their checkers bound by module type, so they appear exactly where the block does.

`default_nettype none

bind soc_top axil_protocol_sva #(.ADDR_W(32), .MAX_OUTSTANDING(1), .NAME("soc.bridge")) u_sva_bridge (
    .clk(clk_cpu), .rst_n(cpu_rst_n),
    .awaddr(br_awaddr), .awprot(br_awprot), .awvalid(br_awvalid), .awready(br_awready),
    .wdata(br_wdata), .wstrb(br_wstrb), .wvalid(br_wvalid), .wready(br_wready),
    .bresp(br_bresp), .bvalid(br_bvalid), .bready(br_bready),
    .araddr(br_araddr), .arprot(br_arprot), .arvalid(br_arvalid), .arready(br_arready),
    .rdata(br_rdata), .rresp(br_rresp), .rvalid(br_rvalid), .rready(br_rready));

bind soc_top axil_protocol_sva #(.ADDR_W(32), .MAX_OUTSTANDING(1), .NAME("soc.slave0_spi")) u_sva_slave0 (
    .clk(clk_cpu), .rst_n(cpu_rst_n),
    .awaddr(s_awaddr[0]), .awprot(s_awprot[0]), .awvalid(s_awvalid[0]), .awready(s_awready[0]),
    .wdata(s_wdata[0]), .wstrb(s_wstrb[0]), .wvalid(s_wvalid[0]), .wready(s_wready[0]),
    .bresp(s_bresp[0]), .bvalid(s_bvalid[0]), .bready(s_bready[0]),
    .araddr(s_araddr[0]), .arprot(s_arprot[0]), .arvalid(s_arvalid[0]), .arready(s_arready[0]),
    .rdata(s_rdata[0]), .rresp(s_rresp[0]), .rvalid(s_rvalid[0]), .rready(s_rready[0]));

bind soc_top axil_protocol_sva #(.ADDR_W(32), .MAX_OUTSTANDING(1), .NAME("soc.slave1_fft_ctrl")) u_sva_slave1 (
    .clk(clk_cpu), .rst_n(cpu_rst_n),
    .awaddr(s_awaddr[1]), .awprot(s_awprot[1]), .awvalid(s_awvalid[1]), .awready(s_awready[1]),
    .wdata(s_wdata[1]), .wstrb(s_wstrb[1]), .wvalid(s_wvalid[1]), .wready(s_wready[1]),
    .bresp(s_bresp[1]), .bvalid(s_bvalid[1]), .bready(s_bready[1]),
    .araddr(s_araddr[1]), .arprot(s_arprot[1]), .arvalid(s_arvalid[1]), .arready(s_arready[1]),
    .rdata(s_rdata[1]), .rresp(s_rresp[1]), .rvalid(s_rvalid[1]), .rready(s_rready[1]));

bind soc_top axil_protocol_sva #(.ADDR_W(32), .MAX_OUTSTANDING(1), .NAME("soc.slave2_tx")) u_sva_slave2 (
    .clk(clk_cpu), .rst_n(cpu_rst_n),
    .awaddr(s_awaddr[2]), .awprot(s_awprot[2]), .awvalid(s_awvalid[2]), .awready(s_awready[2]),
    .wdata(s_wdata[2]), .wstrb(s_wstrb[2]), .wvalid(s_wvalid[2]), .wready(s_wready[2]),
    .bresp(s_bresp[2]), .bvalid(s_bvalid[2]), .bready(s_bready[2]),
    .araddr(s_araddr[2]), .arprot(s_arprot[2]), .arvalid(s_arvalid[2]), .arready(s_arready[2]),
    .rdata(s_rdata[2]), .rresp(s_rresp[2]), .rvalid(s_rvalid[2]), .rready(s_rready[2]));

bind soc_top axil_protocol_sva #(.ADDR_W(32), .MAX_OUTSTANDING(1), .NAME("soc.slave3_rx")) u_sva_slave3 (
    .clk(clk_cpu), .rst_n(cpu_rst_n),
    .awaddr(s_awaddr[3]), .awprot(s_awprot[3]), .awvalid(s_awvalid[3]), .awready(s_awready[3]),
    .wdata(s_wdata[3]), .wstrb(s_wstrb[3]), .wvalid(s_wvalid[3]), .wready(s_wready[3]),
    .bresp(s_bresp[3]), .bvalid(s_bvalid[3]), .bready(s_bready[3]),
    .araddr(s_araddr[3]), .arprot(s_arprot[3]), .arvalid(s_arvalid[3]), .arready(s_arready[3]),
    .rdata(s_rdata[3]), .rresp(s_rresp[3]), .rvalid(s_rvalid[3]), .rready(s_rready[3]));

bind soc_top axil_protocol_sva #(.ADDR_W(32), .MAX_OUTSTANDING(1), .NAME("soc.slave4_timer")) u_sva_slave4 (
    .clk(clk_cpu), .rst_n(cpu_rst_n),
    .awaddr(s_awaddr[4]), .awprot(s_awprot[4]), .awvalid(s_awvalid[4]), .awready(s_awready[4]),
    .wdata(s_wdata[4]), .wstrb(s_wstrb[4]), .wvalid(s_wvalid[4]), .wready(s_wready[4]),
    .bresp(s_bresp[4]), .bvalid(s_bvalid[4]), .bready(s_bready[4]),
    .araddr(s_araddr[4]), .arprot(s_arprot[4]), .arvalid(s_arvalid[4]), .arready(s_arready[4]),
    .rdata(s_rdata[4]), .rresp(s_rresp[4]), .rvalid(s_rvalid[4]), .rready(s_rready[4]));

bind axil_clint axil_protocol_sva #(.ADDR_W(16), .MAX_OUTSTANDING(1), .NAME("soc.clint")) u_sva_clint (
    .clk(clk), .rst_n(rst_n),
    .awaddr(s_axil_awaddr), .awprot(s_axil_awprot), .awvalid(s_axil_awvalid), .awready(s_axil_awready),
    .wdata(s_axil_wdata), .wstrb(s_axil_wstrb), .wvalid(s_axil_wvalid), .wready(s_axil_wready),
    .bresp(s_axil_bresp), .bvalid(s_axil_bvalid), .bready(s_axil_bready),
    .araddr(s_axil_araddr), .arprot(s_axil_arprot), .arvalid(s_axil_arvalid), .arready(s_axil_arready),
    .rdata(s_axil_rdata), .rresp(s_axil_rresp), .rvalid(s_axil_rvalid), .rready(s_axil_rready));

// ---- Project 5 (EN_DMA)
bind axil_intc axil_protocol_sva #(.ADDR_W(4), .MAX_OUTSTANDING(1), .NAME("soc.intc")) u_sva_intc (
    .clk(clk), .rst_n(rst_n),
    .awaddr(s_axil_awaddr), .awprot(s_axil_awprot), .awvalid(s_axil_awvalid), .awready(s_axil_awready),
    .wdata(s_axil_wdata), .wstrb(s_axil_wstrb), .wvalid(s_axil_wvalid), .wready(s_axil_wready),
    .bresp(s_axil_bresp), .bvalid(s_axil_bvalid), .bready(s_axil_bready),
    .araddr(s_axil_araddr), .arprot(s_axil_arprot), .arvalid(s_axil_arvalid), .arready(s_axil_arready),
    .rdata(s_axil_rdata), .rresp(s_axil_rresp), .rvalid(s_axil_rvalid), .rready(s_axil_rready));

bind axi4_dma axil_protocol_sva #(.ADDR_W(8), .MAX_OUTSTANDING(1), .NAME("soc.dma_regs")) u_sva_dma_regs (
    .clk(clk), .rst_n(rst_n),
    .awaddr(s_axil_awaddr), .awprot(s_axil_awprot), .awvalid(s_axil_awvalid), .awready(s_axil_awready),
    .wdata(s_axil_wdata), .wstrb(s_axil_wstrb), .wvalid(s_axil_wvalid), .wready(s_axil_wready),
    .bresp(s_axil_bresp), .bvalid(s_axil_bvalid), .bready(s_axil_bready),
    .araddr(s_axil_araddr), .arprot(s_axil_arprot), .arvalid(s_axil_arvalid), .arready(s_axil_arready),
    .rdata(s_axil_rdata), .rresp(s_axil_rresp), .rvalid(s_axil_rvalid), .rready(s_axil_rready));

// the DMA's AXI4 link to the core's data-RAM port (bursts, LAST, 4 KB, IDs, outstanding)
bind axi4_dma axi4_protocol_sva #(.ID_W(2), .MAX_READS(4), .MAX_WRITES(1), .NAME("soc.dma_axi4")) u_sva_dma_axi4 (
    .clk(clk), .rst_n(rst_n),
    .awid(m_axi_awid), .awaddr(m_axi_awaddr), .awlen(m_axi_awlen), .awsize(m_axi_awsize),
    .awburst(m_axi_awburst), .awvalid(m_axi_awvalid), .awready(m_axi_awready),
    .wdata(m_axi_wdata), .wstrb(m_axi_wstrb), .wlast(m_axi_wlast), .wvalid(m_axi_wvalid), .wready(m_axi_wready),
    .bid(m_axi_bid), .bresp(m_axi_bresp), .bvalid(m_axi_bvalid), .bready(m_axi_bready),
    .arid(m_axi_arid), .araddr(m_axi_araddr), .arlen(m_axi_arlen), .arsize(m_axi_arsize),
    .arburst(m_axi_arburst), .arvalid(m_axi_arvalid), .arready(m_axi_arready),
    .rid(m_axi_rid), .rdata(m_axi_rdata), .rresp(m_axi_rresp), .rlast(m_axi_rlast), .rvalid(m_axi_rvalid),
    .rready(m_axi_rready));

bind axi4_dma axis_protocol_sva #(.W(32), .NAME("soc.dma_mm2s")) u_sva_dma_mm2s (
    .clk(clk), .rst_n(rst_n), .tvalid(m_axis_tvalid), .tready(m_axis_tready), .tdata(m_axis_tdata),
    .tlast(m_axis_tlast));
bind axi4_dma axis_protocol_sva #(.W(32), .NAME("soc.dma_s2mm")) u_sva_dma_s2mm (
    .clk(clk), .rst_n(rst_n), .tvalid(s_axis_tvalid), .tready(s_axis_tready), .tdata(s_axis_tdata),
    .tlast(s_axis_tlast));

// ---- Project 6 (EN_KF): kf_accel's three slaves, its four stream links, and the plant
bind kf_subsys axil_protocol_sva #(.ADDR_W(14), .MAX_OUTSTANDING(1), .NAME("soc.kf_regs")) u_sva_kf_regs (
    .clk(clk), .rst_n(rst_n),
    .awaddr(s_kf_axil_awaddr), .awprot(s_kf_axil_awprot), .awvalid(s_kf_axil_awvalid), .awready(s_kf_axil_awready),
    .wdata(s_kf_axil_wdata), .wstrb(s_kf_axil_wstrb), .wvalid(s_kf_axil_wvalid), .wready(s_kf_axil_wready),
    .bresp(s_kf_axil_bresp), .bvalid(s_kf_axil_bvalid), .bready(s_kf_axil_bready),
    .araddr(s_kf_axil_araddr), .arprot(s_kf_axil_arprot), .arvalid(s_kf_axil_arvalid), .arready(s_kf_axil_arready),
    .rdata(s_kf_axil_rdata), .rresp(s_kf_axil_rresp), .rvalid(s_kf_axil_rvalid), .rready(s_kf_axil_rready));
bind kf_subsys axil_protocol_sva #(.ADDR_W(4), .MAX_OUTSTANDING(1), .NAME("soc.kf_tx_port")) u_sva_kf_tx (
    .clk(clk), .rst_n(rst_n),
    .awaddr(s_tx_axil_awaddr), .awprot(s_tx_axil_awprot), .awvalid(s_tx_axil_awvalid), .awready(s_tx_axil_awready),
    .wdata(s_tx_axil_wdata), .wstrb(s_tx_axil_wstrb), .wvalid(s_tx_axil_wvalid), .wready(s_tx_axil_wready),
    .bresp(s_tx_axil_bresp), .bvalid(s_tx_axil_bvalid), .bready(s_tx_axil_bready),
    .araddr(s_tx_axil_araddr), .arprot(s_tx_axil_arprot), .arvalid(s_tx_axil_arvalid), .arready(s_tx_axil_arready),
    .rdata(s_tx_axil_rdata), .rresp(s_tx_axil_rresp), .rvalid(s_tx_axil_rvalid), .rready(s_tx_axil_rready));
bind kf_subsys axil_protocol_sva #(.ADDR_W(4), .MAX_OUTSTANDING(1), .NAME("soc.kf_rx_port")) u_sva_kf_rx (
    .clk(clk), .rst_n(rst_n),
    .awaddr(s_rx_axil_awaddr), .awprot(s_rx_axil_awprot), .awvalid(s_rx_axil_awvalid), .awready(s_rx_axil_awready),
    .wdata(s_rx_axil_wdata), .wstrb(s_rx_axil_wstrb), .wvalid(s_rx_axil_wvalid), .wready(s_rx_axil_wready),
    .bresp(s_rx_axil_bresp), .bvalid(s_rx_axil_bvalid), .bready(s_rx_axil_bready),
    .araddr(s_rx_axil_araddr), .arprot(s_rx_axil_arprot), .arvalid(s_rx_axil_arvalid), .arready(s_rx_axil_arready),
    .rdata(s_rx_axil_rdata), .rresp(s_rx_axil_rresp), .rvalid(s_rx_axil_rvalid), .rready(s_rx_axil_rready));
bind kf_subsys axis_protocol_sva #(.W(32), .NAME("soc.kf_tx_to_fifo")) u_sva_kf_px (
    .clk(clk), .rst_n(rst_n), .tvalid(px_tvalid), .tready(px_tready), .tdata(px_tdata), .tlast(px_tlast));
bind kf_subsys axis_protocol_sva #(.W(32), .NAME("soc.kf_fifo_to_engine")) u_sva_kf_in (
    .clk(clk), .rst_n(rst_n), .tvalid(kin_tvalid), .tready(kin_tready), .tdata(kin_tdata), .tlast(kin_tlast));
bind kf_subsys axis_protocol_sva #(.W(32), .NAME("soc.kf_engine_to_fifo")) u_sva_kf_out (
    .clk(clk), .rst_n(rst_n), .tvalid(kout_tvalid), .tready(kout_tready), .tdata(kout_tdata), .tlast(kout_tlast));
bind kf_subsys axis_protocol_sva #(.W(32), .NAME("soc.kf_fifo_to_rx")) u_sva_kf_pr (
    .clk(clk), .rst_n(rst_n), .tvalid(pr_tvalid), .tready(pr_tready), .tdata(pr_tdata), .tlast(pr_tlast));
bind plant_io axil_protocol_sva #(.ADDR_W(16), .MAX_OUTSTANDING(1), .NAME("soc.plant_io")) u_sva_plant (
    .clk(clk), .rst_n(rst_n),
    .awaddr(s_axil_awaddr), .awprot(s_axil_awprot), .awvalid(s_axil_awvalid), .awready(s_axil_awready),
    .wdata(s_axil_wdata), .wstrb(s_axil_wstrb), .wvalid(s_axil_wvalid), .wready(s_axil_wready),
    .bresp(s_axil_bresp), .bvalid(s_axil_bvalid), .bready(s_axil_bready),
    .araddr(s_axil_araddr), .arprot(s_axil_arprot), .arvalid(s_axil_arvalid), .arready(s_axil_arready),
    .rdata(s_axil_rdata), .rresp(s_axil_rresp), .rvalid(s_axil_rvalid), .rready(s_axil_rready));


// v2.2 (EN_SDRAM): the CPU's window (AXI4-Lite in, single-beat AXI4 out), the crossbar's port to the core's
// data-RAM port (reached only by the DMA: at most 4 reads and 1 write open), and the SDRAM controller's AXI4
// port (both masters: 4 + 1 reads, 1 + 1 writes) and register port
bind axil2axi4 axil_protocol_sva #(.ADDR_W(32), .MAX_OUTSTANDING(1), .NAME("soc.sdram_window")) u_sva_win_l (
    .clk(clk), .rst_n(rst_n),
    .awaddr(s_axil_awaddr), .awprot(s_axil_awprot), .awvalid(s_axil_awvalid), .awready(s_axil_awready),
    .wdata(s_axil_wdata), .wstrb(s_axil_wstrb), .wvalid(s_axil_wvalid), .wready(s_axil_wready),
    .bresp(s_axil_bresp), .bvalid(s_axil_bvalid), .bready(s_axil_bready),
    .araddr(s_axil_araddr), .arprot(s_axil_arprot), .arvalid(s_axil_arvalid), .arready(s_axil_arready),
    .rdata(s_axil_rdata), .rresp(s_axil_rresp), .rvalid(s_axil_rvalid), .rready(s_axil_rready));

bind axil2axi4 axi4_protocol_sva #(.ID_W(1), .MAX_READS(1), .MAX_WRITES(1), .NAME("soc.window_axi4")) u_sva_win_a (
    .clk(clk), .rst_n(rst_n),
    .awid(m_axi_awid), .awaddr(m_axi_awaddr), .awlen(m_axi_awlen), .awsize(m_axi_awsize),
    .awburst(m_axi_awburst), .awvalid(m_axi_awvalid), .awready(m_axi_awready),
    .wdata(m_axi_wdata), .wstrb(m_axi_wstrb), .wlast(m_axi_wlast), .wvalid(m_axi_wvalid), .wready(m_axi_wready),
    .bid(m_axi_bid), .bresp(m_axi_bresp), .bvalid(m_axi_bvalid), .bready(m_axi_bready),
    .arid(m_axi_arid), .araddr(m_axi_araddr), .arlen(m_axi_arlen), .arsize(m_axi_arsize),
    .arburst(m_axi_arburst), .arvalid(m_axi_arvalid), .arready(m_axi_arready),
    .rid(m_axi_rid), .rdata(m_axi_rdata), .rresp(m_axi_rresp), .rlast(m_axi_rlast), .rvalid(m_axi_rvalid),
    .rready(m_axi_rready));

bind axi4_xbar axi4_protocol_sva #(.ID_W(2), .MAX_READS(4), .MAX_WRITES(1), .NAME("soc.xbar_to_ram_port")) u_sva_x0 (
    .clk(clk), .rst_n(rst_n),
    .awid(m_awid[0]), .awaddr(m_awaddr[0]), .awlen(m_awlen[0]), .awsize(m_awsize[0]),
    .awburst(m_awburst[0]), .awvalid(m_awvalid[0]), .awready(m_awready[0]),
    .wdata(m_wdata[0]), .wstrb(m_wstrb[0]), .wlast(m_wlast[0]), .wvalid(m_wvalid[0]), .wready(m_wready[0]),
    .bid(m_bid[0]), .bresp(m_bresp[0]), .bvalid(m_bvalid[0]), .bready(m_bready[0]),
    .arid(m_arid[0]), .araddr(m_araddr[0]), .arlen(m_arlen[0]), .arsize(m_arsize[0]),
    .arburst(m_arburst[0]), .arvalid(m_arvalid[0]), .arready(m_arready[0]),
    .rid(m_rid[0]), .rdata(m_rdata[0]), .rresp(m_rresp[0]), .rlast(m_rlast[0]), .rvalid(m_rvalid[0]),
    .rready(m_rready[0]));

bind sdram_ctrl_top axi4_protocol_sva #(.ID_W(ID_W), .MAX_READS(5), .MAX_WRITES(2), .NAME("soc.sdram_axi4")) u_sva_sd_a (
    .clk(clk), .rst_n(rst_n),
    .awid(s_axi_awid), .awaddr(s_axi_awaddr), .awlen(s_axi_awlen), .awsize(s_axi_awsize),
    .awburst(s_axi_awburst), .awvalid(s_axi_awvalid), .awready(s_axi_awready),
    .wdata(s_axi_wdata), .wstrb(s_axi_wstrb), .wlast(s_axi_wlast), .wvalid(s_axi_wvalid), .wready(s_axi_wready),
    .bid(s_axi_bid), .bresp(s_axi_bresp), .bvalid(s_axi_bvalid), .bready(s_axi_bready),
    .arid(s_axi_arid), .araddr(s_axi_araddr), .arlen(s_axi_arlen), .arsize(s_axi_arsize),
    .arburst(s_axi_arburst), .arvalid(s_axi_arvalid), .arready(s_axi_arready),
    .rid(s_axi_rid), .rdata(s_axi_rdata), .rresp(s_axi_rresp), .rlast(s_axi_rlast), .rvalid(s_axi_rvalid),
    .rready(s_axi_rready));

bind sdram_ctrl_top axil_protocol_sva #(.ADDR_W(8), .MAX_OUTSTANDING(1), .NAME("soc.sdram_regs")) u_sva_sd_l (
    .clk(clk), .rst_n(rst_n),
    .awaddr(s_axil_awaddr), .awprot(3'b000), .awvalid(s_axil_awvalid), .awready(s_axil_awready),
    .wdata(s_axil_wdata), .wstrb(s_axil_wstrb), .wvalid(s_axil_wvalid), .wready(s_axil_wready),
    .bresp(s_axil_bresp), .bvalid(s_axil_bvalid), .bready(s_axil_bready),
    .araddr(s_axil_araddr), .arprot(3'b000), .arvalid(s_axil_arvalid), .arready(s_axil_arready),
    .rdata(s_axil_rdata), .rresp(s_axil_rresp), .rvalid(s_axil_rvalid), .rready(s_axil_rready));

`default_nettype wire
