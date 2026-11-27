// axil_if: one AXI4-Lite link (32-bit address and data).
`timescale 1ns/1ps
interface axil_if (input logic clk, input logic rst_n);
    logic [31:0] awaddr; logic awvalid, awready;
    logic [31:0] wdata;  logic [3:0] wstrb; logic wvalid, wready;
    logic [1:0]  bresp;  logic bvalid, bready;
    logic [31:0] araddr; logic arvalid, arready;
    logic [31:0] rdata;  logic [1:0] rresp; logic rvalid, rready;
endinterface
