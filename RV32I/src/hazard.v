`timescale 1ns / 1ps

/*
 * Hazard Detection & Forwarding Unit with 1-cycle stall for interlocking
 *
 * "Late" results are produced in MEM rather than EX: load data and, in v2.0,
 * CSR read values and multiply products. They can be forwarded from WB only,
 * so an instruction that needs one right behind its producer waits one cycle
 * (the classic load-use interlock, generalised), and an ID-stage branch waits
 * until the producer has left MEM.
 *
 * v2.0 stalls:
 *   div_busy   the divider holds EX: IF and ID freeze (ID/EX keeps the divide),
 *              EX/MEM receives bubbles (execute.v), MEM and WB drain
 *   wfi_stall  a WFI waits in ID for an interrupt, or an instruction waits in
 *              ID behind a CSR write while an interrupt is pending (core:
 *              wfi_stall || irq_wait): like a hazard stall
 */

module hazard (
    // Global Memory Control
    input wire stall_mem,    // High when Cache or MMIO is busy
    input wire stall_icache, // High on I-Cache miss
    input wire div_busy,     // divider running in EX
    input wire wfi_stall,    // WFI in ID, no interrupt pending

    // ID Stage Inputs
    input wire [ 4:0] id_ex_rs1_addr,
    input wire [ 4:0] id_ex_rs2_addr,
    input wire        id_is_branch,     // From Decode (act_branch_valid)
    input wire [31:0] id_rs1_data_reg,  // Raw data from Register File
    input wire [31:0] id_rs2_data_reg,

    // EX Stage Inputs
    input wire [4:0] ex_mem_rs1_addr,
    input wire [4:0] ex_mem_rs2_addr,
    input wire [4:0] ex_mem_rd_addr,
    input wire ex_mem_read,          // EX instruction produces a late result (load, CSR, multiply)
    input wire ex_reg_write,
    input wire [31:0] ex_alu_result,

    // MEM Stage Inputs
    input wire [4:0] mem_wb_rd_addr,
    input wire mem_reg_write,
    input wire mem_mem_read,         // MEM instruction produces a late result
    input wire [31:0] mem_fwd_data,  // Data from MEM stage (ALU or Read Data)

    // WB Stage Inputs
    input wire [4:0] wb_rd_addr,
    input wire wb_reg_write,
    input wire [31:0] wb_fwd_data,  // Final writeback data

    // Forwarding to EX Stage (ALU)
    output reg [1:0] fwd_a,
    output reg [1:0] fwd_b,

    // Forwarding directly to ID Stage (Branch Condition Logic)
    output reg [31:0] rs1_data_fwd,
    output reg [31:0] rs2_data_fwd,

    // Pipeline Stalls & Flushes
    output wire stall_if,
    output wire stall_id,
    output wire stall_ex,
    output wire flush_ex,
    output wire id_hazard_stall,  // To Decode: hold branch resolution
    output wire data_hazard       // load-use or branch-operand interlock (performance counter)
);

  // Forwarding to EX Stage (ALU Operands)
  // 00 = RegFile (No Hazard), 01 = WB Stage, 10 = MEM Stage
  always @(*) begin
    // Forward A (rs1)
    if (mem_reg_write && (mem_wb_rd_addr != 0) && (mem_wb_rd_addr == ex_mem_rs1_addr))
      fwd_a = 2'b10;
    else if (wb_reg_write && (wb_rd_addr != 0) && (wb_rd_addr == ex_mem_rs1_addr)) fwd_a = 2'b01;
    else fwd_a = 2'b00;

    // Forward B (rs2)
    if (mem_reg_write && (mem_wb_rd_addr != 0) && (mem_wb_rd_addr == ex_mem_rs2_addr))
      fwd_b = 2'b10;
    else if (wb_reg_write && (wb_rd_addr != 0) && (wb_rd_addr == ex_mem_rs2_addr)) fwd_b = 2'b01;
    else fwd_b = 2'b00;
  end

  // Forwarding to ID Stage (Branch Resolution)
  always @(*) begin
    // Forward rs1
    if (mem_reg_write && (mem_wb_rd_addr != 0) && (mem_wb_rd_addr == id_ex_rs1_addr))
      rs1_data_fwd = mem_fwd_data;
    else if (wb_reg_write && (wb_rd_addr != 0) && (wb_rd_addr == id_ex_rs1_addr))
      rs1_data_fwd = wb_fwd_data;
    else rs1_data_fwd = id_rs1_data_reg;

    // Forward rs2
    if (mem_reg_write && (mem_wb_rd_addr != 0) && (mem_wb_rd_addr == id_ex_rs2_addr))
      rs2_data_fwd = mem_fwd_data;
    else if (wb_reg_write && (wb_rd_addr != 0) && (wb_rd_addr == id_ex_rs2_addr))
      rs2_data_fwd = wb_fwd_data;
    else rs2_data_fwd = id_rs2_data_reg;
  end

  // Interlocking (Stalls and Flushes)
  // A. Standard Load-Use Hazard (any late result)
  wire load_use_stall = ex_mem_read && (ex_mem_rd_addr != 0) &&
    ((ex_mem_rd_addr == id_ex_rs1_addr) || (ex_mem_rd_addr == id_ex_rs2_addr));

  // B. Branch Data Hazard
  // ID -> EX is not possible combinationally for branches, wait till MEM
  // Load from MEM is not allowed, wait till WB
  wire branch_stall = id_is_branch && (
    (ex_reg_write && (ex_mem_rd_addr != 0) && ((ex_mem_rd_addr == id_ex_rs1_addr) ||
        (ex_mem_rd_addr == id_ex_rs2_addr))) ||
    (mem_mem_read && (mem_wb_rd_addr != 0) && ((mem_wb_rd_addr == id_ex_rs1_addr) ||
        (mem_wb_rd_addr == id_ex_rs2_addr)))
    );

  assign data_hazard     = load_use_stall || branch_stall;
  assign id_hazard_stall = data_hazard || wfi_stall;  // Stall for either hazard

  // Global Control Line Assignments
  assign stall_if = stall_mem || stall_icache || id_hazard_stall || div_busy;
  assign stall_id = stall_mem || stall_icache || div_busy;
  assign stall_ex = stall_mem;
  assign flush_ex = (id_hazard_stall || stall_icache) && !stall_mem && !div_busy;

endmodule
