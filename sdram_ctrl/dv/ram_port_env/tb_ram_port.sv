// tb_ram_port: validation bench for the AXI4 VIP (plan rule 3: validate the testbench on
// known-good IP first). The DUT is RV32I v2.1's axi4_ram_port (verified in Project 5) on a
// 16 KB RAM model; the AXI4 master agent drives it and the contract scoreboard checks it.
// Project 5's AXI4 protocol checker is bound to the link (its failures count in sva_pkg).
`timescale 1ns/1ps
module tb_ram_port;
    import uvm_pkg::*;
    import ram_port_pkg::*;

    localparam int AW = 12;                       // 4096 words = 16 KB
    localparam bit [31:0] BASE = 32'h0001_0000;

    logic clk = 0, rst_n = 0;
    always #4 clk = ~clk;                         // 125 MHz
    initial begin
        repeat (8) @(posedge clk);
        rst_n <= 1;
    end

    axi4_if bus (clk, rst_n);

    // the RAM behind the port: one-cycle read latency, byte enables
    logic          ram_en, ram_we;
    logic [3:0]    ram_be;
    logic [AW-1:0] ram_addr;
    logic [31:0]   ram_din, ram_dout;
    logic [31:0]   ram [0:(1 << AW) - 1];
    initial foreach (ram[i]) ram[i] = 32'h0;      // the scoreboard is told memory starts at zero
    always @(posedge clk)
        if (ram_en) begin
            if (ram_we) for (int b = 0; b < 4; b++) if (ram_be[b]) ram[ram_addr][8 * b +: 8] <= ram_din[8 * b +: 8];
            ram_dout <= ram[ram_addr];
        end

    wire [1:0] bid2, rid2;
    assign bus.bid = {6'b0, bid2};
    assign bus.rid = {6'b0, rid2};
    axi4_ram_port #(.ADDR_WIDTH(AW), .BASE_ADDR(BASE), .ID_WIDTH(2)) dut (
        .clk(clk), .rst_n(rst_n),
        .s_axi_awid(bus.awid[1:0]), .s_axi_awaddr(bus.awaddr), .s_axi_awlen(bus.awlen), .s_axi_awsize(bus.awsize),
        .s_axi_awburst(bus.awburst), .s_axi_awvalid(bus.awvalid), .s_axi_awready(bus.awready),
        .s_axi_wdata(bus.wdata), .s_axi_wstrb(bus.wstrb), .s_axi_wlast(bus.wlast), .s_axi_wvalid(bus.wvalid),
        .s_axi_wready(bus.wready), .s_axi_bid(bid2), .s_axi_bresp(bus.bresp), .s_axi_bvalid(bus.bvalid),
        .s_axi_bready(bus.bready), .s_axi_arid(bus.arid[1:0]), .s_axi_araddr(bus.araddr), .s_axi_arlen(bus.arlen),
        .s_axi_arsize(bus.arsize), .s_axi_arburst(bus.arburst), .s_axi_arvalid(bus.arvalid), .s_axi_arready(bus.arready),
        .s_axi_rid(rid2), .s_axi_rdata(bus.rdata), .s_axi_rresp(bus.rresp), .s_axi_rlast(bus.rlast),
        .s_axi_rvalid(bus.rvalid), .s_axi_rready(bus.rready),
        .ram_en(ram_en), .ram_we(ram_we), .ram_be(ram_be), .ram_addr(ram_addr), .ram_din(ram_din), .ram_dout(ram_dout),
        .snoop_valid(), .snoop_addr());

    axi4_protocol_sva #(.ID_W(2), .MAX_READS(8), .MAX_WRITES(8), .NAME("ram_port")) u_sva (
        .clk(clk), .rst_n(rst_n),
        .awid(bus.awid[1:0]), .awaddr(bus.awaddr), .awlen(bus.awlen), .awsize(bus.awsize), .awburst(bus.awburst),
        .awvalid(bus.awvalid), .awready(bus.awready), .wdata(bus.wdata), .wstrb(bus.wstrb), .wlast(bus.wlast),
        .wvalid(bus.wvalid), .wready(bus.wready), .bid(bid2), .bresp(bus.bresp), .bvalid(bus.bvalid),
        .bready(bus.bready), .arid(bus.arid[1:0]), .araddr(bus.araddr), .arlen(bus.arlen), .arsize(bus.arsize),
        .arburst(bus.arburst), .arvalid(bus.arvalid), .arready(bus.arready), .rid(rid2), .rdata(bus.rdata),
        .rresp(bus.rresp), .rlast(bus.rlast), .rvalid(bus.rvalid), .rready(bus.rready));

    initial begin
        uvm_config_db #(virtual axi4_if)::set(null, "uvm_test_top.env.agt*", "vif", bus);
        run_test();
    end

    final $display("SVASTATS fail_count=%0d", sva_pkg::fail_count);
endmodule
