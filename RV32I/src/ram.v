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
 *
 * v2.1: with EN_DMA_PORT the data RAM's second BRAM port (port C here) is
 * brought out for a DMA engine (axi4_ram_port.v). Same timing as port B:
 * synchronous, byte write enables, read-first. A 7-series BRAM gives undefined
 * read data when its two ports access one address in the same cycle and at
 * least one writes; the firmware rule is that the CPU leaves a buffer alone
 * while a DMA on it is active, and a simulation assertion reports every such
 * collision (rv_fft_soc docs/dma_design.md section 4.4).
 *
 * v2.2: with EN_DEBUG the instruction array's second BRAM port (port D) is
 * brought out for the debug module's system bus access (rv_debug spec 9.4):
 * synchronous, byte write enables, read-first. It is the free port of the
 * same RAMB36s, so it costs no BRAM.
 */

module ram #(
    parameter ADDR_WIDTH = 10,  // 1024 words = 4 KB RAM (addr [11:2])
    parameter DATA_WIDTH = 32,
    parameter INIT_HEX = "imem.hex",  // program image, relative to the run directory, or "none"
    parameter DINIT_HEX = "none",     // data image, or "none" for an all-zero data RAM
    parameter EN_DMA_PORT = 0,        // v2.1: port C on the data RAM
    parameter EN_DEBUG = 0            // v2.2: port D on the instruction RAM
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
    output reg readyb,

    // Port C: DMA (data RAM, EN_DMA_PORT only; ignored otherwise)
    input wire enc,
    input wire wec,
    input wire [DATA_WIDTH/8-1:0] bec,
    input wire [ADDR_WIDTH-1:0] addrc,
    input wire [DATA_WIDTH-1:0] dinc,
    output reg [DATA_WIDTH-1:0] doutc,

    // Port D: debug access to the instruction RAM (EN_DEBUG only; ignored otherwise)
    input wire end_,
    input wire wed,
    input wire [DATA_WIDTH/8-1:0] bed,
    input wire [ADDR_WIDTH-1:0] addrd,
    input wire [DATA_WIDTH-1:0] dind,
    output reg [DATA_WIDTH-1:0] doutd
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

  generate
    if (EN_DMA_PORT != 0) begin : g_dma_port
      // Port C: Sync Read/Write, byte-wide write enables (read-first)
      wire [NUM_BYTES-1:0] wenc = {NUM_BYTES{wec}} & bec;
      integer c;
      always @(posedge clk) begin
        if (enc) begin
          for (c = 0; c < NUM_BYTES; c = c + 1)
            if (wenc[c]) dram[addrc][8*c+:8] <= dinc[8*c+:8];
          doutc <= dram[addrc];
        end
      end
`ifndef SYNTHESIS
      integer collisions;   // read by testbenches (u_ram.g_dma_port.collisions)
      initial collisions = 0;
      always @(posedge clk) begin
        if (enb && enc && addrb == addrc && (web || wec)) begin
          collisions = collisions + 1;
          if (!$test$plusargs("allow_collisions"))   // a bench that provokes them on purpose
            $display("[ASSERT] t=%0t: ram: CPU and DMA access data word 0x%h in the same cycle (%s/%s)",
                   $time, addrb, web ? "write" : "read", wec ? "write" : "read");
        end
      end
`endif
    end else begin : g_no_dma_port
      always @(posedge clk) doutc <= {DATA_WIDTH{1'b0}};
      /* verilator lint_off UNUSEDSIGNAL */
      wire unused_port_c = &{1'b0, enc, wec, bec, addrc, dinc};
      /* verilator lint_on UNUSEDSIGNAL */
    end
  endgenerate

  generate
    if (EN_DEBUG != 0) begin : g_dbg_port
      // Port D: Sync Read/Write, byte-wide write enables (read-first)
      wire [NUM_BYTES-1:0] wend = {NUM_BYTES{wed}} & bed;
      integer d;
      always @(posedge clk) begin
        if (end_) begin
          for (d = 0; d < NUM_BYTES; d = d + 1)
            if (wend[d]) iram[addrd][8*d+:8] <= dind[8*d+:8];
          doutd <= iram[addrd];
        end
      end
    end else begin : g_no_dbg_port
      always @(posedge clk) doutd <= {DATA_WIDTH{1'b0}};
      /* verilator lint_off UNUSEDSIGNAL */
      wire unused_port_d = &{1'b0, end_, wed, bed, addrd, dind};
      /* verilator lint_on UNUSEDSIGNAL */
    end
  endgenerate


endmodule
