`timescale 1ns / 1ps

/*
 * Execute Stage with Integrated Forwarding Network MUXes
 */

module execute #(
    parameter PC_WIDTH = 32
) (
    // Control Signals
    input wire clk,
    input wire rst_n,

    // Pipeline Control (from Hazard Unit)
    input wire stall,
    input wire flush,

    // ID/EX Pipeline Registers
    input wire [PC_WIDTH-1:0] id_ex_pc,
    input wire [31:0] id_ex_rs1_data,
    input wire [31:0] id_ex_rs2_data,
    input wire [31:0] id_ex_imm,
    input wire [4:0] id_ex_rd_addr,

    // Inter-stage signals (from ID)
    input wire [3:0] id_alu_op,
    input wire id_alu_src,
    input wire id_alu_pc,
    input wire id_mem_read,
    input wire id_mem_write,
    input wire [2:0] id_mem_funct3,
    input wire id_reg_write,
    input wire [1:0] id_wb_sel,
    input wire id_ex_halt,

    // Forwarding Data (from MEM and WB stages)
    input wire [31:0] mem_fwd_data,
    input wire [31:0] wb_fwd_data,

    // Forwarding Control (from Hazard Unit)
    // 00 = Normal (from RegFile), 01 = Forward from WB, 10 = Forward from MEM
    input wire [1:0] fwd_a,
    input wire [1:0] fwd_b,

    // Outputs to EX/MEM Pipeline Register
    output reg [PC_WIDTH-1:0] ex_mem_pc,
    output reg [31:0] ex_mem_alu_result,
    output reg [31:0] ex_mem_rs2_data,  // for SW downstream
    output reg [4:0] ex_mem_rd_addr,

    // Inter-stage signals (from EX)
    output reg ex_mem_read,
    output reg ex_mem_write,
    output reg [2:0] ex_mem_funct3,
    output reg ex_reg_write,
    output reg [1:0] ex_wb_sel,
    output reg ex_mem_halt
);

  // Combinational Logic: Forwarding Multiplexers
  reg [31:0] fwd_rs1;
  reg [31:0] fwd_rs2;

  always @(*) begin
    case (fwd_a)
      2'b10:   fwd_rs1 = mem_fwd_data;  // Youngest older instruction
      2'b01:   fwd_rs1 = wb_fwd_data;  // Oldest older instruction
      default: fwd_rs1 = id_ex_rs1_data;
    endcase

    case (fwd_b)
      2'b10:   fwd_rs2 = mem_fwd_data;
      2'b01:   fwd_rs2 = wb_fwd_data;
      default: fwd_rs2 = id_ex_rs2_data;
    endcase
  end

  // ALU
  wire [31:0] alu_in1 = id_alu_pc ? id_ex_pc : fwd_rs1;  // PC for AUIPC
  wire [31:0] alu_in2 = id_alu_src ? id_ex_imm : fwd_rs2;
  wire [ 4:0] shamt = alu_in2[4:0];  // rs2[4:0] or imm[4:0]
  reg  [31:0] alu_out;

  localparam RV32I_NOA = 32'h0;

  // ALU operation codes (same table in decode.v)
  localparam ALU_ADD  = 4'b0000;
  localparam ALU_SUB  = 4'b0001;
  localparam ALU_AND  = 4'b0010;
  localparam ALU_OR   = 4'b0011;
  localparam ALU_XOR  = 4'b0100;
  localparam ALU_SLT  = 4'b0101;
  localparam ALU_SLTU = 4'b0110;
  localparam ALU_SLL  = 4'b0111;
  localparam ALU_SRL  = 4'b1000;
  localparam ALU_SRA  = 4'b1001;

  wire signed [31:0] s_alu_in1 = alu_in1;
  wire signed [31:0] s_alu_in2 = alu_in2;

  always @(*) begin
    case (id_alu_op)
      ALU_ADD:  alu_out = alu_in1 + alu_in2;
      ALU_SUB:  alu_out = alu_in1 - alu_in2;
      ALU_AND:  alu_out = alu_in1 & alu_in2;
      ALU_OR:   alu_out = alu_in1 | alu_in2;
      ALU_XOR:  alu_out = alu_in1 ^ alu_in2;
      ALU_SLT:  alu_out = (s_alu_in1 < s_alu_in2) ? 32'd1 : 32'd0;
      ALU_SLTU: alu_out = (alu_in1 < alu_in2) ? 32'd1 : 32'd0;
      ALU_SLL:  alu_out = alu_in1 << shamt;
      ALU_SRL:  alu_out = alu_in1 >> shamt;
      ALU_SRA:  alu_out = s_alu_in1 >>> shamt;
      default:  alu_out = RV32I_NOA;
    endcase
  end

  // Sequential Logic: EX/MEM Pipeline Register
  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      ex_mem_pc         <= RV32I_NOA;
      ex_mem_alu_result <= RV32I_NOA;
      ex_mem_rs2_data   <= RV32I_NOA;
      ex_mem_rd_addr    <= 5'h0;
      ex_mem_read       <= 1'b0;
      ex_mem_write      <= 1'b0;
      ex_mem_funct3     <= 3'b000;
      ex_reg_write      <= 1'b0;
      ex_wb_sel         <= 2'b00;
      ex_mem_halt       <= 1'b0;

    end else if (flush) begin
      ex_mem_pc         <= RV32I_NOA;
      ex_mem_alu_result <= RV32I_NOA;
      ex_mem_rs2_data   <= RV32I_NOA;
      ex_mem_rd_addr    <= 5'h0;
      ex_mem_read       <= 1'b0;
      ex_mem_write      <= 1'b0;
      ex_mem_funct3     <= 3'b000;
      ex_reg_write      <= 1'b0;
      ex_wb_sel         <= 2'b00;
      ex_mem_halt       <= 1'b0;

    end else if (!stall) begin
      ex_mem_pc         <= id_ex_pc;
      // JAL and JALR carry their link value (PC+4) in the result field so
      // MEM-stage forwarding hands dependents the correct rd value
      ex_mem_alu_result <= (id_wb_sel == 2'b10) ? id_ex_pc + 32'd4 : alu_out;
      ex_mem_rs2_data   <= fwd_rs2;
      ex_mem_rd_addr    <= id_ex_rd_addr;
      ex_mem_read       <= id_mem_read;
      ex_mem_write      <= id_mem_write;
      ex_mem_funct3     <= id_mem_funct3;
      ex_reg_write      <= id_reg_write;
      ex_wb_sel         <= id_wb_sel;
      ex_mem_halt       <= id_ex_halt;
    end
  end

endmodule
