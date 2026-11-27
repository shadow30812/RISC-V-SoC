// sdram_if: the SDR SDRAM pins as the device sees them (Micron 256Mb SDR data sheet, Table 4).
// Up to 32 DQ bits (two x16 devices share every other pin). `clk` is the device clock; `cycle`
// counts its rising edges from time zero (power-up). The passive agent only samples; the pin
// driver (checker self-test only) drives the command pins and DQ through `drv_*`.
`timescale 1ns/1ps
interface sdram_if (input logic clk);
    logic        cke, cs_n, ras_n, cas_n, we_n;
    logic [1:0]  ba;
    logic [12:0] a;
    logic [3:0]  dqm;
    wire  [31:0] dq;
    // self-test pin driver only
    logic [31:0] drv_dq;
    logic        drv_dq_oe = 0;
    assign dq = drv_dq_oe ? drv_dq : 'z;

    longint unsigned cycle;
    initial cycle = 0;
    always @(posedge clk) cycle <= cycle + 1;
endinterface
