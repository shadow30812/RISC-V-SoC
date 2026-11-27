`timescale 1ns / 1ps

/*
 * Dual-Port Block RAM
 * Physical Main Memory- Harvard Architecture
 * Port A: L1 I-Cache (instruction RAM, read-only, loaded from INIT_HEX)
 * Port B: L1 D-Cache (data RAM, byte-write-enable, read-first, optionally
 *         loaded from DINIT_HEX)
 *
 * Instruction and data RAM are separate arrays: a load never reads the
 * instruction RAM, so program constants (.rodata, .data) need DINIT_HEX.
 */

module ram #(
    parameter ADDR_WIDTH = 10,  // 1024 words = 4 KB RAM (addr [11:2])
    parameter DATA_WIDTH = 32,
    parameter INIT_HEX = "imem.hex",  // program image, relative to the run directory, or "none"
    parameter DINIT_HEX = "none"      // data image, or "none" for an all-zero data RAM
) (
    // Control Signal
    input wire clk,

    // Port A: Instruction Cache Interface
    input wire ena,
    input wire [ADDR_WIDTH-1:0] addra,
    output reg [DATA_WIDTH-1:0] douta,
    output reg readya,

    // Port B: Data Cache Interface
    input wire enb,
    input wire web,
    input wire [DATA_WIDTH/8-1:0] beb,  // byte enables, used when web is high
    input wire [ADDR_WIDTH-1:0] addrb,
    input wire [DATA_WIDTH-1:0] dinb,
    output reg [DATA_WIDTH-1:0] doutb,
    output reg readyb
);

  // Block RAM init
  localparam RAM_DEPTH = 1 << ADDR_WIDTH;
  localparam NUM_BYTES = DATA_WIDTH / 8;
  (* ram_style = "block" *) reg [DATA_WIDTH-1:0] iram[0:RAM_DEPTH-1];
  (* ram_style = "block" *) reg [DATA_WIDTH-1:0] dram[0:RAM_DEPTH-1];

  integer i;
  initial begin
    for (i = 0; i < RAM_DEPTH; i = i + 1) begin
      iram[i] = {DATA_WIDTH{1'b0}};
      dram[i] = {DATA_WIDTH{1'b0}};
    end
    if (INIT_HEX != "none") $readmemh(INIT_HEX, iram);
    if (DINIT_HEX != "none") $readmemh(DINIT_HEX, dram);
  end

  // Port A: Sync Read
  always @(posedge clk) begin
    if (ena) begin
      douta  <= iram[addra];
      readya <= 1'b1;
    end else readya <= 1'b0;
  end

  // Port B: Sync Read/Write, byte-wide write enables (read-first)
  wire [NUM_BYTES-1:0] wen = {NUM_BYTES{web}} & beb;
  integer b;
  always @(posedge clk) begin
    if (enb) begin
      for (b = 0; b < NUM_BYTES; b = b + 1)
        if (wen[b]) dram[addrb][8*b+:8] <= dinb[8*b+:8];
      doutb  <= dram[addrb];
      readyb <= 1'b1;
    end else readyb <= 1'b0;
  end


endmodule
