`timescale 1ns / 1ps

/*
 * Memory Stage with MMIO Decoding and L1 Cache
 *
 * Sub-word accesses: a store drives byte enables (cache_be) and its data
 * replicated on every byte lane; a load extracts and sign- or zero-extends its
 * byte or halfword here, before the MEM/WB register, so WB and the forwarding
 * network only ever see final register values.
 *
 * Alignment policy: halfword and word accesses must be naturally aligned. A
 * misaligned access is reported by a simulation assertion; the hardware does
 * not trap (no Zicsr) and performs the access at the aligned address, i.e. the
 * address bits below the access size are ignored.
 *
 * MMIO is word-only: mmio_wdata is the unmodified rs2 value and the port has
 * no byte strobes. A byte or halfword MMIO access is reported by a simulation
 * assertion.
 */

module memory #(
    parameter PC_WIDTH = 32,
    parameter MMIO_BASE_ADDR = 32'h8000_0000  // Top-half of RAM is reserved for
                                              // Memory-Mapped I/O device protocols
) (
    // Control Signals
    input wire clk,
    input wire rst_n,

    // EX/MEM Pipeline Registers
    input wire [PC_WIDTH-1:0] ex_mem_pc,
    input wire [31:0] ex_mem_alu_result,
    input wire [31:0] ex_mem_rs2_data,  // Data to be written (for stores)
    input wire [4:0] ex_mem_rd_addr,

    // Inter-stage signals (from EX)
    input wire ex_mem_read,
    input wire ex_mem_write,
    input wire [2:0] ex_mem_funct3,  // 000 B, 001 H, 010 W; bit 2 = unsigned load
    input wire ex_reg_write,
    input wire [1:0] ex_wb_sel,
    input wire ex_mem_halt,

    // Interfaces to L1 Data Cache
    output wire cache_req,
    output wire cache_wr_en,
    output wire [31:0] cache_addr,
    output wire [31:0] cache_wdata,
    output wire [3:0] cache_be,  // byte enables of a store
    input wire [31:0] cache_rdata,
    input wire cache_hit,  // High when Cache data is ready

    // Interfaces to MMIO Controller
    output wire mmio_req,
    output wire mmio_wr_en,
    output wire [31:0] mmio_addr,
    output wire [31:0] mmio_wdata,
    input wire [31:0] mmio_rdata,
    input wire mmio_ready,  // High when MMIO op completes

    // MEM/WB Pipeline Registers
    output reg [PC_WIDTH-1:0] mem_wb_pc,
    output reg [31:0] mem_wb_alu_result,
    output reg [31:0] mem_wb_read_data,
    output reg [4:0] mem_wb_rd_addr,

    // Inter-stage signals (from MEM)
    output reg mem_reg_write,
    output reg [1:0] mem_wb_sel,
    output reg mem_wb_halt,
    output wire stall_mem
);

  // Combinational Logic: Address Decoding and Routing
  wire is_mem_access = ex_mem_read || ex_mem_write;
  wire is_mmio = is_mem_access && ex_mem_alu_result[31];  // Only MSB differs for MMIO
  wire is_cache = is_mem_access && !is_mmio;

  // Access size and byte lane
  wire [1:0] size = ex_mem_funct3[1:0];  // 00 byte, 01 halfword, 10 word
  wire [1:0] lane = ex_mem_alu_result[1:0];
  wire is_byte = (size == 2'b00);
  wire is_half = (size == 2'b01);

  // Store: byte enables and data replicated on every lane, so the enabled
  // lanes carry the right bytes whatever the address offset
  assign cache_be = is_byte ? (4'b0001 << lane) :
                    is_half ? (lane[1] ? 4'b1100 : 4'b0011) : 4'b1111;
  wire [31:0] store_data = is_byte ? {4{ex_mem_rs2_data[7:0]}} :
                           is_half ? {2{ex_mem_rs2_data[15:0]}} : ex_mem_rs2_data;

  // Route to L1 Cache
  assign cache_req   = is_cache;
  assign cache_wr_en = is_cache ? ex_mem_write : 1'b0;  // Write-enable for Cache
  assign cache_addr  = ex_mem_alu_result;
  assign cache_wdata = store_data;

  // Route to MMIO Peripheral Controller
  assign mmio_req    = is_mmio;
  assign mmio_wr_en  = is_mmio ? ex_mem_write : 1'b0;   // Write-enable for MMIO
  assign mmio_addr   = ex_mem_alu_result;
  assign mmio_wdata  = ex_mem_rs2_data;

  wire [31:0] read_word = is_mmio ? mmio_rdata : cache_rdata;  // MUX for MMIO/Cache

  // Load: extract the addressed byte / halfword, then sign- or zero-extend
  wire [ 7:0] load_byte = (lane == 2'd0) ? read_word[ 7: 0] :
                          (lane == 2'd1) ? read_word[15: 8] :
                          (lane == 2'd2) ? read_word[23:16] : read_word[31:24];
  wire [15:0] load_half = lane[1] ? read_word[31:16] : read_word[15:0];
  wire        load_sext = !ex_mem_funct3[2];  // LB / LH sign-extend; LBU / LHU zero-extend
  wire [31:0] read_data_mux = is_byte ? {{24{load_sext && load_byte[7]}}, load_byte} :
                              is_half ? {{16{load_sext && load_half[15]}}, load_half} : read_word;

  // Stall Generation for Cache / MMIO Miss
  assign stall_mem = (is_cache && !cache_hit) || (is_mmio && !mmio_ready);

`ifndef SYNTHESIS
  // Simulation assertions: alignment and MMIO width (reported once per access)
  always @(posedge clk) begin
    if (rst_n && is_mem_access && !stall_mem) begin
      if ((is_half && lane[0]) || (size == 2'b10 && lane != 2'b00))
        $display("[ASSERT] t=%0t: misaligned %s at PC 0x%h, address 0x%h (performed aligned)",
                 $time, ex_mem_write ? "store" : "load", ex_mem_pc, ex_mem_alu_result);
      if (is_mmio && size != 2'b10)
        $display("[ASSERT] t=%0t: sub-word MMIO %s at PC 0x%h, address 0x%h (MMIO is word-only)",
                 $time, ex_mem_write ? "store" : "load", ex_mem_pc, ex_mem_alu_result);
    end
  end
`endif

  // Sequential Logic: MEM/WB Pipeline Registers
  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      mem_wb_pc         <= 32'h0;
      mem_wb_alu_result <= 32'h0;
      mem_wb_read_data  <= 32'h0;
      mem_wb_rd_addr    <= 5'h0;
      mem_reg_write     <= 1'b0;
      mem_wb_sel        <= 2'b00;
      mem_wb_halt       <= 1'b0;

    end else if (!stall_mem) begin
      mem_wb_pc         <= ex_mem_pc;
      mem_wb_alu_result <= ex_mem_alu_result;
      mem_wb_read_data  <= read_data_mux;
      mem_wb_rd_addr    <= ex_mem_rd_addr;
      mem_reg_write     <= ex_reg_write;
      mem_wb_sel        <= ex_wb_sel;
      mem_wb_halt       <= ex_mem_halt;
    end
  end

endmodule
