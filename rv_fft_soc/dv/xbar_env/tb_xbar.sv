// tb_xbar: UVM bench for axi4_xbar, 2 masters x 2 slaves as in rv_fft_soc v2.2 (dv/xbar_env/xbar_pkg.sv).
// The masters' IDs are 1 bit (ID_W) and the slaves see 2 (master index prepended). Project 5's AXI4 protocol
// checker sits on all four ports; its failures count in sva_pkg.
`timescale 1ns/1ps
// white-box taps on the crossbar for coverage only (xbar_pkg::xbar_cov)
interface xbar_probe_if (input logic clk);
    logic [1:0] aw_contend, ar_contend;   // per slave: both masters ask for it this cycle
    logic [1:0] aw_stall, ar_stall;       // per master: a valid request held by the same-ID rule
    logic [1:0] w_first;                  // per master: W valid with no accepted AW to route it
    logic       wq_full, r_held_other, b_both;
endinterface

module tb_xbar;
    import uvm_pkg::*;
    import xbar_pkg::*;

    logic clk = 0, rst_n = 0;
    always #4 clk = ~clk;
    initial begin
        repeat (8) @(posedge clk);
        rst_n <= 1;
    end

    axi4_if mif [2] (clk, rst_n);
    axi4_if sif [2] (clk, rst_n);

    // crossbar ports as arrays
    logic [0:0]  s_awid [2], s_bid [2], s_arid [2], s_rid [2];
    logic [31:0] s_awaddr [2], s_wdata [2], s_araddr [2], s_rdata [2];
    logic [7:0]  s_awlen [2], s_arlen [2];
    logic [2:0]  s_awsize [2], s_arsize [2];
    logic [1:0]  s_awburst [2], s_arburst [2], s_bresp [2], s_rresp [2];
    logic [3:0]  s_wstrb [2];
    logic        s_awvalid [2], s_awready [2], s_wlast [2], s_wvalid [2], s_wready [2], s_bvalid [2], s_bready [2];
    logic        s_arvalid [2], s_arready [2], s_rlast [2], s_rvalid [2], s_rready [2];
    logic [1:0]  m_awid [2], m_bid [2], m_arid [2], m_rid [2];
    logic [31:0] m_awaddr [2], m_wdata [2], m_araddr [2], m_rdata [2];
    logic [7:0]  m_awlen [2], m_arlen [2];
    logic [2:0]  m_awsize [2], m_arsize [2];
    logic [1:0]  m_awburst [2], m_arburst [2], m_bresp [2], m_rresp [2];
    logic [3:0]  m_wstrb [2];
    logic        m_awvalid [2], m_awready [2], m_wlast [2], m_wvalid [2], m_wready [2], m_bvalid [2], m_bready [2];
    logic        m_arvalid [2], m_arready [2], m_rlast [2], m_rvalid [2], m_rready [2];

    for (genvar i = 0; i < 2; i++) begin : g_port
        // master agents -> crossbar slave ports
        assign s_awid[i] = mif[i].awid[0];   assign s_awaddr[i] = mif[i].awaddr; assign s_awlen[i] = mif[i].awlen;
        assign s_awsize[i] = mif[i].awsize;  assign s_awburst[i] = mif[i].awburst; assign s_awvalid[i] = mif[i].awvalid;
        assign mif[i].awready = s_awready[i];
        assign s_wdata[i] = mif[i].wdata;    assign s_wstrb[i] = mif[i].wstrb; assign s_wlast[i] = mif[i].wlast;
        assign s_wvalid[i] = mif[i].wvalid;  assign mif[i].wready = s_wready[i];
        assign mif[i].bid = {7'b0, s_bid[i]}; assign mif[i].bresp = s_bresp[i]; assign mif[i].bvalid = s_bvalid[i];
        assign s_bready[i] = mif[i].bready;
        assign s_arid[i] = mif[i].arid[0];   assign s_araddr[i] = mif[i].araddr; assign s_arlen[i] = mif[i].arlen;
        assign s_arsize[i] = mif[i].arsize;  assign s_arburst[i] = mif[i].arburst; assign s_arvalid[i] = mif[i].arvalid;
        assign mif[i].arready = s_arready[i];
        assign mif[i].rid = {7'b0, s_rid[i]}; assign mif[i].rdata = s_rdata[i]; assign mif[i].rresp = s_rresp[i];
        assign mif[i].rlast = s_rlast[i];    assign mif[i].rvalid = s_rvalid[i]; assign s_rready[i] = mif[i].rready;
        // crossbar master ports -> reactive slave agents
        assign sif[i].awid = {6'b0, m_awid[i]}; assign sif[i].awaddr = m_awaddr[i]; assign sif[i].awlen = m_awlen[i];
        assign sif[i].awsize = m_awsize[i];  assign sif[i].awburst = m_awburst[i]; assign sif[i].awvalid = m_awvalid[i];
        assign m_awready[i] = sif[i].awready;
        assign sif[i].wdata = m_wdata[i];    assign sif[i].wstrb = m_wstrb[i]; assign sif[i].wlast = m_wlast[i];
        assign sif[i].wvalid = m_wvalid[i];  assign m_wready[i] = sif[i].wready;
        assign m_bid[i] = sif[i].bid[1:0];   assign m_bresp[i] = sif[i].bresp; assign m_bvalid[i] = sif[i].bvalid;
        assign sif[i].bready = m_bready[i];
        assign sif[i].arid = {6'b0, m_arid[i]}; assign sif[i].araddr = m_araddr[i]; assign sif[i].arlen = m_arlen[i];
        assign sif[i].arsize = m_arsize[i];  assign sif[i].arburst = m_arburst[i]; assign sif[i].arvalid = m_arvalid[i];
        assign m_arready[i] = sif[i].arready;
        assign m_rid[i] = sif[i].rid[1:0];   assign m_rdata[i] = sif[i].rdata; assign m_rresp[i] = sif[i].rresp;
        assign m_rlast[i] = sif[i].rlast;    assign m_rvalid[i] = sif[i].rvalid; assign sif[i].rready = m_rready[i];

        axi4_protocol_sva #(.ID_W(1), .MAX_READS(32), .MAX_WRITES(32), .NAME(i ? "xbar_s1" : "xbar_s0")) u_sva_s (
            .clk(clk), .rst_n(rst_n),
            .awid(s_awid[i]), .awaddr(s_awaddr[i]), .awlen(s_awlen[i]), .awsize(s_awsize[i]), .awburst(s_awburst[i]),
            .awvalid(s_awvalid[i]), .awready(s_awready[i]), .wdata(s_wdata[i]), .wstrb(s_wstrb[i]), .wlast(s_wlast[i]),
            .wvalid(s_wvalid[i]), .wready(s_wready[i]), .bid(s_bid[i]), .bresp(s_bresp[i]), .bvalid(s_bvalid[i]),
            .bready(s_bready[i]), .arid(s_arid[i]), .araddr(s_araddr[i]), .arlen(s_arlen[i]), .arsize(s_arsize[i]),
            .arburst(s_arburst[i]), .arvalid(s_arvalid[i]), .arready(s_arready[i]), .rid(s_rid[i]), .rdata(s_rdata[i]),
            .rresp(s_rresp[i]), .rlast(s_rlast[i]), .rvalid(s_rvalid[i]), .rready(s_rready[i]));
        axi4_protocol_sva #(.ID_W(2), .MAX_READS(32), .MAX_WRITES(32), .NAME(i ? "xbar_m1" : "xbar_m0")) u_sva_m (
            .clk(clk), .rst_n(rst_n),
            .awid(m_awid[i]), .awaddr(m_awaddr[i]), .awlen(m_awlen[i]), .awsize(m_awsize[i]), .awburst(m_awburst[i]),
            .awvalid(m_awvalid[i]), .awready(m_awready[i]), .wdata(m_wdata[i]), .wstrb(m_wstrb[i]), .wlast(m_wlast[i]),
            .wvalid(m_wvalid[i]), .wready(m_wready[i]), .bid(m_bid[i]), .bresp(m_bresp[i]), .bvalid(m_bvalid[i]),
            .bready(m_bready[i]), .arid(m_arid[i]), .araddr(m_araddr[i]), .arlen(m_arlen[i]), .arsize(m_arsize[i]),
            .arburst(m_arburst[i]), .arvalid(m_arvalid[i]), .arready(m_arready[i]), .rid(m_rid[i]), .rdata(m_rdata[i]),
            .rresp(m_rresp[i]), .rlast(m_rlast[i]), .rvalid(m_rvalid[i]), .rready(m_rready[i]));
    end

    axi4_xbar #(.NM(2), .NS(2), .ID_W(1),
                .SLV_BASE({32'h9000_0000, 32'h0001_0000}), .SLV_MASK({32'hF000_0000, 32'hFFFF_C000})) dut (
        .clk, .rst_n,
        .s_awid, .s_awaddr, .s_awlen, .s_awsize, .s_awburst, .s_awvalid, .s_awready,
        .s_wdata, .s_wstrb, .s_wlast, .s_wvalid, .s_wready, .s_bid, .s_bresp, .s_bvalid, .s_bready,
        .s_arid, .s_araddr, .s_arlen, .s_arsize, .s_arburst, .s_arvalid, .s_arready,
        .s_rid, .s_rdata, .s_rresp, .s_rlast, .s_rvalid, .s_rready,
        .m_awid, .m_awaddr, .m_awlen, .m_awsize, .m_awburst, .m_awvalid, .m_awready,
        .m_wdata, .m_wstrb, .m_wlast, .m_wvalid, .m_wready, .m_bid, .m_bresp, .m_bvalid, .m_bready,
        .m_arid, .m_araddr, .m_arlen, .m_arsize, .m_arburst, .m_arvalid, .m_arready,
        .m_rid, .m_rdata, .m_rresp, .m_rlast, .m_rvalid, .m_rready);

    xbar_probe_if probe (clk);
    for (genvar t = 0; t < 2; t++) begin : g_probe_t
        assign probe.aw_contend[t] = s_awvalid[0] && s_awvalid[1] && dut.aw_t[0] == 2'(t) && dut.aw_t[1] == 2'(t);
        assign probe.ar_contend[t] = s_arvalid[0] && s_arvalid[1] && dut.ar_t[0] == 2'(t) && dut.ar_t[1] == 2'(t);
    end
    for (genvar m = 0; m < 2; m++) begin : g_probe_m
        assign probe.aw_stall[m] = s_awvalid[m] && !dut.aw_ok[m];
        assign probe.ar_stall[m] = s_arvalid[m] && !dut.ar_ok[m];
        assign probe.w_first[m] = s_wvalid[m] && dut.wr_n[m] == 0;
    end
    assign probe.wq_full = (dut.wr_n[0] == 4) || (dut.wr_n[1] == 4);
    // master m's R grant held on one slave while the other slave has an R beat for m
    assign probe.r_held_other = (dut.r_lock[0] && m_rvalid[!dut.r_win[0][0]] && m_rid[!dut.r_win[0][0]][1] == 1'b0) ||
                                (dut.r_lock[1] && m_rvalid[!dut.r_win[1][0]] && m_rid[!dut.r_win[1][0]][1] == 1'b1);
    assign probe.b_both = m_bvalid[0] && m_bvalid[1] && m_bid[0][1] == m_bid[1][1];

    initial begin
        uvm_config_db #(virtual xbar_probe_if)::set(null, "uvm_test_top.env.cov", "vif", probe);
        uvm_config_db #(virtual axi4_if)::set(null, "uvm_test_top.env.m0*", "vif", mif[0]);
        uvm_config_db #(virtual axi4_if)::set(null, "uvm_test_top.env.m1*", "vif", mif[1]);
        uvm_config_db #(virtual axi4_if)::set(null, "uvm_test_top.env.s0*", "vif", sif[0]);
        uvm_config_db #(virtual axi4_if)::set(null, "uvm_test_top.env.s1*", "vif", sif[1]);
        run_test();
    end

    final $display("SVASTATS fail_count=%0d", sva_pkg::fail_count);
endmodule
