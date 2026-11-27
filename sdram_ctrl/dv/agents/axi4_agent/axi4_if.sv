// axi4_if: one AXI4 link (32-bit data, 32-bit address, up to 8-bit IDs).
//
// Every signal is at its widest so one non-parameterized virtual interface serves every
// environment; tb_top connects narrower DUT IDs to the low bits (and ties the rest to 0).
// `cycle` counts clock edges since reset release; monitors stamp transactions with it.
`timescale 1ns/1ps
interface axi4_if (input logic clk, input logic rst_n);
    logic [7:0]  awid;    logic [31:0] awaddr;  logic [7:0] awlen;  logic [2:0] awsize;
    logic [1:0]  awburst; logic        awvalid; logic       awready;
    logic [31:0] wdata;   logic [3:0]  wstrb;   logic       wlast;  logic       wvalid; logic wready;
    logic [7:0]  bid;     logic [1:0]  bresp;   logic       bvalid; logic       bready;
    logic [7:0]  arid;    logic [31:0] araddr;  logic [7:0] arlen;  logic [2:0] arsize;
    logic [1:0]  arburst; logic        arvalid; logic       arready;
    logic [7:0]  rid;     logic [31:0] rdata;   logic [1:0] rresp;  logic       rlast;
    logic        rvalid;  logic        rready;

    longint unsigned cycle;
    always @(posedge clk or negedge rst_n)
        if (!rst_n) cycle <= 0;
        else        cycle <= cycle + 1;
endinterface
