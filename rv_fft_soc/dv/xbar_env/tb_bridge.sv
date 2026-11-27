// tb_bridge: UVM bench for axil2axi4 (dv/xbar_env/bridge_pkg.sv). Project 2's AXI4-Lite protocol checker on
// the bridge's slave side and Project 5's AXI4 protocol checker on its master side.
`timescale 1ns/1ps
module tb_bridge;
    import uvm_pkg::*;
    import bridge_pkg::*;

    logic clk = 0, rst_n = 0;
    always #4 clk = ~clk;
    initial begin
        repeat (8) @(posedge clk);
        rst_n <= 1;
    end

    axil_if lif (clk, rst_n);
    axi4_if aif (clk, rst_n);
    logic [0:0] awid, bid, arid, rid;
    assign aif.awid = {7'b0, awid};
    assign aif.arid = {7'b0, arid};
    assign bid = aif.bid[0];
    assign rid = aif.rid[0];

    axil2axi4 #(.ID_W(1)) dut (
        .clk, .rst_n,
        .s_axil_awaddr(lif.awaddr), .s_axil_awprot(3'b000), .s_axil_awvalid(lif.awvalid), .s_axil_awready(lif.awready),
        .s_axil_wdata(lif.wdata), .s_axil_wstrb(lif.wstrb), .s_axil_wvalid(lif.wvalid), .s_axil_wready(lif.wready),
        .s_axil_bresp(lif.bresp), .s_axil_bvalid(lif.bvalid), .s_axil_bready(lif.bready),
        .s_axil_araddr(lif.araddr), .s_axil_arprot(3'b000), .s_axil_arvalid(lif.arvalid), .s_axil_arready(lif.arready),
        .s_axil_rdata(lif.rdata), .s_axil_rresp(lif.rresp), .s_axil_rvalid(lif.rvalid), .s_axil_rready(lif.rready),
        .m_axi_awid(awid), .m_axi_awaddr(aif.awaddr), .m_axi_awlen(aif.awlen), .m_axi_awsize(aif.awsize),
        .m_axi_awburst(aif.awburst), .m_axi_awvalid(aif.awvalid), .m_axi_awready(aif.awready),
        .m_axi_wdata(aif.wdata), .m_axi_wstrb(aif.wstrb), .m_axi_wlast(aif.wlast), .m_axi_wvalid(aif.wvalid),
        .m_axi_wready(aif.wready), .m_axi_bid(bid), .m_axi_bresp(aif.bresp), .m_axi_bvalid(aif.bvalid),
        .m_axi_bready(aif.bready), .m_axi_arid(arid), .m_axi_araddr(aif.araddr), .m_axi_arlen(aif.arlen),
        .m_axi_arsize(aif.arsize), .m_axi_arburst(aif.arburst), .m_axi_arvalid(aif.arvalid), .m_axi_arready(aif.arready),
        .m_axi_rid(rid), .m_axi_rdata(aif.rdata), .m_axi_rresp(aif.rresp), .m_axi_rlast(aif.rlast),
        .m_axi_rvalid(aif.rvalid), .m_axi_rready(aif.rready));

    axil_protocol_sva #(.NAME("bridge_axil")) u_sva_lite (
        .clk, .rst_n, .awaddr(lif.awaddr), .awprot(3'b000), .awvalid(lif.awvalid), .awready(lif.awready),
        .wdata(lif.wdata), .wstrb(lif.wstrb), .wvalid(lif.wvalid), .wready(lif.wready), .bresp(lif.bresp),
        .bvalid(lif.bvalid), .bready(lif.bready), .araddr(lif.araddr), .arprot(3'b000), .arvalid(lif.arvalid),
        .arready(lif.arready), .rdata(lif.rdata), .rresp(lif.rresp), .rvalid(lif.rvalid), .rready(lif.rready));
    axi4_protocol_sva #(.ID_W(1), .MAX_READS(4), .MAX_WRITES(4), .NAME("bridge_axi4")) u_sva_full (
        .clk, .rst_n, .awid(awid), .awaddr(aif.awaddr), .awlen(aif.awlen), .awsize(aif.awsize), .awburst(aif.awburst),
        .awvalid(aif.awvalid), .awready(aif.awready), .wdata(aif.wdata), .wstrb(aif.wstrb), .wlast(aif.wlast),
        .wvalid(aif.wvalid), .wready(aif.wready), .bid(bid), .bresp(aif.bresp), .bvalid(aif.bvalid),
        .bready(aif.bready), .arid(arid), .araddr(aif.araddr), .arlen(aif.arlen), .arsize(aif.arsize),
        .arburst(aif.arburst), .arvalid(aif.arvalid), .arready(aif.arready), .rid(rid), .rdata(aif.rdata),
        .rresp(aif.rresp), .rlast(aif.rlast), .rvalid(aif.rvalid), .rready(aif.rready));

    initial begin
        uvm_config_db #(virtual axil_if)::set(null, "uvm_test_top.lagt*", "vif", lif);
        uvm_config_db #(virtual axi4_if)::set(null, "uvm_test_top.sagt*", "vif", aif);
        run_test();
    end

    final $display("SVASTATS fail_count=%0d", sva_pkg::fail_count);
endmodule
