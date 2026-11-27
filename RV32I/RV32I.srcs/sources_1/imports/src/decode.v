`timescale 1ns / 1ps

/*
 * Decode Stage with Dynamic Mispredict Detection
 *
 * Decodes all 40 RV32I base instructions (37 computational / memory / control
 * instructions plus FENCE, ECALL and EBREAK). Every other encoding is illegal.
 *
 * Halting: ECALL, EBREAK, an illegal encoding, and a taken control transfer to
 * a target that is not 4-byte aligned stop the hart. The instruction itself
 * leaves ID as a bubble carrying a halt flag (id_ex_halt), which the core turns
 * into `halted` once it reaches WB, i.e. after every older instruction has
 * completed. From the cycle it leaves ID, decode treats IF/ID as empty and the
 * core freezes fetch, so no younger instruction ever enters the pipeline.
 * Precise traps would need Zicsr and are future work.
 */

module decode #(
    parameter PC_WIDTH = 32
) (
    // Control Signals
    input wire clk,
    input wire rst_n,

    // Pipeline Control (from Hazard Unit)
    input wire stall,
    input wire flush,
    input wire hold,   // ID hazard stall: operands not ready, do not resolve yet

    // IF/ID Pipeline Registers
    input wire [PC_WIDTH-1:0] if_id_pc,
    input wire [31:0] if_id_inst,
    input wire if_id_pred_taken,
    input wire [PC_WIDTH-1:0] if_id_pred_target,

    // Forwarded Register Data (from Hazard Unit)
    // Actual data redirected from Execute Stage directly
    input wire [31:0] rs1_data_fwd,
    input wire [31:0] rs2_data_fwd,

    // Register Numbers
    output wire [4:0] rs1_addr,
    output wire [4:0] rs2_addr,

    // Branch Resolution (to Fetch Stage)
    output wire id_is_ctrl,           // Raw: branch, JAL or JALR sits in ID (to Hazard Unit)
    output wire actual_branch_valid,  // Resolved this cycle (once per branch)
    output wire actual_branch_taken,
    output wire [PC_WIDTH-1:0] actual_target,
    output wire [PC_WIDTH-1:0] actual_pc,
    output wire actual_mispredict,

    // Halt (to core): set when the halting instruction leaves ID
    output reg         halt_req,
    output reg  [ 3:0] halt_cause,  // mcause encoding: 0 fetch misaligned, 2 illegal, 3 EBREAK, 11 ECALL
    output reg  [31:0] halt_pc,
    output reg  [31:0] halt_inst,

    // ID/EX Pipeline Registers
    output reg [PC_WIDTH-1:0] id_ex_pc,
    output reg [31:0] id_ex_rs1_data,
    output reg [31:0] id_ex_rs2_data,
    output reg [31:0] id_ex_imm,
    output reg [4:0] id_ex_rd_addr,
    output reg [4:0] id_ex_rs1_addr,
    output reg [4:0] id_ex_rs2_addr,

    // Inter-stage signals (from ID)
    output reg [3:0] id_alu_op,     // ALU operation code
    output reg       id_alu_src,    // 0 = Reg, 1 = Imm for second ALU operand
    output reg       id_alu_pc,     // 1 = PC for first ALU operand (AUIPC)
    output reg       id_mem_read,   // Read from memory?
    output reg       id_mem_write,  // Write to memory?
    output reg [2:0] id_mem_funct3, // Access size / sign: funct3 of the load or store
    output reg       id_reg_write,  // Update register?
    output reg [1:0] id_wb_sel,     // Writeback source
                                    // 00 = ALU Result, 01 = Memory Data, 10 = PC+4
    output reg       id_ex_halt     // Halting instruction (bubble) travelling to WB
);

  // Instruction Unpacking
  //  31         25 24    20 19    15 14    12 11      7 6      0
  // +-------------+--------+--------+--------+---------+--------+
  // |   funct7    |  rs2   |  rs1   | funct3 |   rd    | opcode |
  // +-------------+--------+--------+--------+---------+--------+
  // |   7 bits    | 5 bits | 5 bits | 3 bits | 5 bits  | 7 bits |
  // +-------------+--------+--------+--------+---------+--------+
  //
  // or replaced by imm[11:0] within if_id_inst[31:20] if I-type

  wire [6:0] opcode = if_id_inst[6:0];
  wire [2:0] funct3 = if_id_inst[14:12];
  wire [6:0] funct7 = if_id_inst[31:25];

  // Major opcodes (RV32I base, inst[1:0] = 11)
  localparam OP_LUI    = 7'b0110111;
  localparam OP_AUIPC  = 7'b0010111;
  localparam OP_JAL    = 7'b1101111;
  localparam OP_JALR   = 7'b1100111;
  localparam OP_BRANCH = 7'b1100011;
  localparam OP_LOAD   = 7'b0000011;
  localparam OP_STORE  = 7'b0100011;
  localparam OP_IMM    = 7'b0010011;
  localparam OP_REG    = 7'b0110011;
  localparam OP_FENCE  = 7'b0001111;
  localparam OP_SYSTEM = 7'b1110011;

  localparam INST_ECALL  = 32'h0000_0073;
  localparam INST_EBREAK = 32'h0010_0073;

  // ALU operation codes (same table in execute.v)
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

  // Halt causes (mcause values)
  localparam CAUSE_FETCH_MISALIGNED = 4'd0;
  localparam CAUSE_ILLEGAL          = 4'd2;
  localparam CAUSE_EBREAK           = 4'd3;
  localparam CAUSE_ECALL            = 4'd11;

  // After the halting instruction has left ID, IF/ID content is never executed
  wire id_valid = !halt_req;

  // Only report source registers the instruction actually reads, so immediate
  // bits in the rs1/rs2 fields never create false hazards or forwarding
  wire uses_rs1 = id_valid && ((opcode == OP_REG) || (opcode == OP_IMM) || (opcode == OP_LOAD) ||
                               (opcode == OP_STORE) || (opcode == OP_BRANCH) || (opcode == OP_JALR));
  wire uses_rs2 = id_valid && ((opcode == OP_REG) || (opcode == OP_STORE) || (opcode == OP_BRANCH));
  assign rs1_addr = uses_rs1 ? if_id_inst[19:15] : 5'b0;
  assign rs2_addr = uses_rs2 ? if_id_inst[24:20] : 5'b0;
  wire [ 4:0] rd_addr = if_id_inst[11:7];

  // Combinational Logic: Immediate Generation
  reg  [31:0] imm_val;
  localparam RV32I_NOA = 32'h0000_0000;

  always @(*) begin
    case (opcode)
      OP_LUI, OP_AUIPC:  // U-Type
      imm_val = {if_id_inst[31:12], 12'b0};
      OP_IMM, OP_LOAD, OP_JALR:  // I-Type
      imm_val = {{20{if_id_inst[31]}}, if_id_inst[31:20]};
      OP_STORE:  // S-Type
      imm_val = {{20{if_id_inst[31]}}, if_id_inst[31:25], if_id_inst[11:7]};
      OP_BRANCH:  // B-Type
      imm_val = {{20{if_id_inst[31]}}, if_id_inst[7], if_id_inst[30:25], if_id_inst[11:8], 1'b0};
      OP_JAL:  // J-Type
      imm_val = {{12{if_id_inst[31]}}, if_id_inst[19:12], if_id_inst[20], if_id_inst[30:21], 1'b0};
      default:  // Failsafe
      imm_val = RV32I_NOA;
    endcase
  end

  // Combinational Logic: Control Unit
  // Stores decoded instructions before passing to Execute Stage @(posedge clk)
  reg ctrl_alu_src;
  reg ctrl_alu_pc;
  reg ctrl_mem_read;
  reg ctrl_mem_write;
  reg ctrl_reg_write;
  reg [1:0] ctrl_wb_sel;
  reg [3:0] ctrl_alu_op;
  reg ctrl_legal;     // encoding is one of the 40 RV32I instructions
  reg ctrl_ecall;
  reg ctrl_ebreak;

  // funct7 of R-type and shift-immediate encodings: 0000000, or 0100000 for SUB / SRA / SRAI
  wire f7_zero = (funct7 == 7'b0000000);
  wire f7_alt  = (funct7 == 7'b0100000);

  always @(*) begin
    ctrl_alu_src   = 1'b0;
    ctrl_alu_pc    = 1'b0;
    ctrl_mem_read  = 1'b0;
    ctrl_mem_write = 1'b0;
    ctrl_reg_write = 1'b0;
    ctrl_wb_sel    = 2'b00;
    ctrl_alu_op    = ALU_ADD;
    ctrl_legal     = 1'b0;
    ctrl_ecall     = 1'b0;
    ctrl_ebreak    = 1'b0;

    case (opcode)
      OP_REG: begin  // R-Type (Register-Register)
        ctrl_reg_write = 1'b1;
        ctrl_legal     = f7_zero || (f7_alt && (funct3 == 3'b000 || funct3 == 3'b101));
        case (funct3)
          3'b000:  ctrl_alu_op = funct7[5] ? ALU_SUB : ALU_ADD;
          3'b001:  ctrl_alu_op = ALU_SLL;
          3'b010:  ctrl_alu_op = ALU_SLT;
          3'b011:  ctrl_alu_op = ALU_SLTU;
          3'b100:  ctrl_alu_op = ALU_XOR;
          3'b101:  ctrl_alu_op = funct7[5] ? ALU_SRA : ALU_SRL;
          3'b110:  ctrl_alu_op = ALU_OR;
          default: ctrl_alu_op = ALU_AND;  // 3'b111
        endcase
      end

      OP_IMM: begin  // I-Type (Register-Immediate)
        ctrl_reg_write = 1'b1;
        ctrl_alu_src   = 1'b1;
        // Shift amounts are imm[4:0]; imm[11:5] is funct7 and must be legal
        ctrl_legal     = (funct3 == 3'b001) ? f7_zero :
                         (funct3 == 3'b101) ? (f7_zero || f7_alt) : 1'b1;
        case (funct3)
          3'b000:  ctrl_alu_op = ALU_ADD;
          3'b001:  ctrl_alu_op = ALU_SLL;
          3'b010:  ctrl_alu_op = ALU_SLT;
          3'b011:  ctrl_alu_op = ALU_SLTU;
          3'b100:  ctrl_alu_op = ALU_XOR;
          3'b101:  ctrl_alu_op = funct7[5] ? ALU_SRA : ALU_SRL;
          3'b110:  ctrl_alu_op = ALU_OR;
          default: ctrl_alu_op = ALU_AND;  // 3'b111
        endcase
      end

      OP_LOAD: begin  // LB, LH, LW, LBU, LHU
        ctrl_reg_write = 1'b1;
        ctrl_alu_src   = 1'b1;
        ctrl_mem_read  = 1'b1;
        ctrl_wb_sel    = 2'b01;
        ctrl_alu_op    = ALU_ADD;  // Calculate address using ADD
        ctrl_legal     = (funct3 != 3'b011) && (funct3 != 3'b110) && (funct3 != 3'b111);
      end

      OP_STORE: begin  // SB, SH, SW
        ctrl_alu_src   = 1'b1;
        ctrl_mem_write = 1'b1;
        ctrl_alu_op    = ALU_ADD;  // Calculate address using ADD
        ctrl_legal     = (funct3 == 3'b000) || (funct3 == 3'b001) || (funct3 == 3'b010);
      end

      OP_JAL: begin  // JAL (Jump and Link)
        ctrl_reg_write = 1'b1;
        ctrl_wb_sel    = 2'b10;
        ctrl_legal     = 1'b1;
      end

      OP_JALR: begin  // JALR: target resolved in ID, link value PC+4 as for JAL
        ctrl_reg_write = 1'b1;
        ctrl_wb_sel    = 2'b10;
        ctrl_legal     = (funct3 == 3'b000);
      end

      OP_BRANCH: begin  // B-Type (BEQ, BNE, BLT, BGE, BLTU, BGEU)
                        // Branch comparisons are evaluated independently
        ctrl_legal     = (funct3 != 3'b010) && (funct3 != 3'b011);
      end

      OP_LUI: begin  // LUI (Load Upper Immediate)
        ctrl_reg_write = 1'b1;
        ctrl_alu_src   = 1'b1;     // Use immediate
        ctrl_alu_op    = ALU_ADD;  // ADD (x0 + imm)
        ctrl_legal     = 1'b1;
      end

      OP_AUIPC: begin  // AUIPC (Add Upper Immediate to PC)
        ctrl_reg_write = 1'b1;
        ctrl_alu_src   = 1'b1;     // Use immediate
        ctrl_alu_pc    = 1'b1;     // PC as operand A
        ctrl_alu_op    = ALU_ADD;
        ctrl_legal     = 1'b1;
      end

      OP_FENCE: begin  // FENCE: architectural no-op on this hart (see README)
        // fm, pred, succ, rs1 and rd are ignored as the base ISA requires
        // (FENCE.TSO is a FENCE); funct3 = 001 is FENCE.I (Zifencei): illegal here
        ctrl_legal     = (funct3 == 3'b000);
      end

      OP_SYSTEM: begin  // Only ECALL and EBREAK; CSR instructions are Zicsr
        ctrl_ecall     = (if_id_inst == INST_ECALL);
        ctrl_ebreak    = (if_id_inst == INST_EBREAK);
        ctrl_legal     = ctrl_ecall || ctrl_ebreak;
      end

      default: ctrl_legal = 1'b0;
    endcase
  end

  // 1-cycle branch resolution logic
  wire is_branch = id_valid && (opcode == OP_BRANCH);
  wire is_jal    = id_valid && (opcode == OP_JAL);
  wire is_jalr   = id_valid && (opcode == OP_JALR);

  wire eq = (rs1_data_fwd == rs2_data_fwd);
  wire neq = !eq;

  // Signed comparisons for BLT/BGE, unsigned for BLTU/BGEU
  wire signed [31:0] s_rs1 = rs1_data_fwd;
  wire signed [31:0] s_rs2 = rs2_data_fwd;
  wire lt  = (s_rs1 < s_rs2);
  wire ge  = !lt;
  wire ltu = (rs1_data_fwd < rs2_data_fwd);
  wire geu = !ltu;

  wire branch_condition_met = (funct3 == 3'b000) ? eq :  // BEQ
  (funct3 == 3'b001) ? neq :  // BNE
  (funct3 == 3'b100) ? lt :  // BLT
  (funct3 == 3'b101) ? ge :  // BGE
  (funct3 == 3'b110) ? ltu :  // BLTU
  (funct3 == 3'b111) ? geu :  // BGEU
  1'b0;  // Default (illegal encodings 010, 011)

  // JALR target: (rs1 + imm) with bit 0 cleared; all others are PC-relative
  wire [31:0] jalr_sum = rs1_data_fwd + imm_val;

  // Resolve only when operands are final and the branch leaves ID this cycle:
  // never on stale data during a hazard stall, and exactly once per branch
  assign id_is_ctrl          = (is_branch && ctrl_legal) || is_jal || (is_jalr && ctrl_legal);
  assign actual_branch_valid = id_is_ctrl && !stall && !hold;
  assign actual_branch_taken = (is_branch && branch_condition_met) || is_jal || is_jalr;
  assign actual_target = is_jalr ? {jalr_sum[31:1], 1'b0} : if_id_pc + imm_val;
  assign actual_pc = if_id_pc;
  // B-Type and JAL targets are PC-relative constants, so for them a correct
  // direction plus the BTB's full-PC tag guarantee the right target. A JALR
  // target depends on rs1, so a predicted-taken JALR is also checked on target
  assign actual_mispredict = actual_branch_valid &&
                             ((if_id_pred_taken != actual_branch_taken) ||
                              (is_jalr && (if_id_pred_target != actual_target)));

  // Halting instructions
  wire fetch_misaligned = actual_branch_taken && actual_target[1];
  wire id_halt   = id_valid && (!ctrl_legal || ctrl_ecall || ctrl_ebreak ||
                                (id_is_ctrl && fetch_misaligned));
  wire id_leaves = !stall && !flush;  // instruction moves ID -> EX this cycle

  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      halt_req   <= 1'b0;
      halt_cause <= 4'd0;
      halt_pc    <= 32'h0;
      halt_inst  <= 32'h0;
    end else if (id_halt && id_leaves) begin
      halt_req   <= 1'b1;
      halt_cause <= !ctrl_legal ? CAUSE_ILLEGAL :
                    ctrl_ecall  ? CAUSE_ECALL :
                    ctrl_ebreak ? CAUSE_EBREAK : CAUSE_FETCH_MISALIGNED;
      halt_pc    <= if_id_pc;
      halt_inst  <= if_id_inst;
    end
  end

`ifndef SYNTHESIS
  // Simulation assertions: report every halt cause that is not a requested stop
  always @(posedge clk) begin
    if (rst_n && id_halt && id_leaves) begin
      if (!ctrl_legal)
        $display("[ASSERT] t=%0t: illegal instruction 0x%h at PC 0x%h, hart halted",
                 $time, if_id_inst, if_id_pc);
      else if (!ctrl_ecall && !ctrl_ebreak)
        $display("[ASSERT] t=%0t: control transfer at PC 0x%h to misaligned target 0x%h, hart halted",
                 $time, if_id_pc, actual_target);
    end
  end
`endif

  // An instruction becomes a bubble in EX when it halts or when nothing valid is in ID
  wire issue = id_valid && !id_halt;

  // Sequential Logic: ID/EX Pipeline Register Update
  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      id_ex_pc       <= 0;
      id_ex_rs1_data <= 0;
      id_ex_rs2_data <= 0;
      id_ex_imm      <= 0;
      id_ex_rd_addr  <= 0;
      id_ex_rs1_addr <= 0;
      id_ex_rs2_addr <= 0;
      id_alu_op      <= 0;
      id_alu_src     <= 0;
      id_alu_pc      <= 0;
      id_mem_read    <= 0;
      id_mem_write   <= 0;
      id_mem_funct3  <= 0;
      id_reg_write   <= 0;
      id_wb_sel      <= 0;
      id_ex_halt     <= 0;

    end else if (flush) begin
      // Insert NOP (Bubble) for flushing or misprediction
      id_ex_pc       <= 0;
      id_ex_rs1_data <= 0;
      id_ex_rs2_data <= 0;
      id_ex_imm      <= 0;
      id_ex_rd_addr  <= 0;
      id_ex_rs1_addr <= 0;
      id_ex_rs2_addr <= 0;
      id_alu_op      <= 0;
      id_alu_src     <= 0;
      id_alu_pc      <= 0;
      id_mem_read    <= 0;
      id_mem_write   <= 0;
      id_mem_funct3  <= 0;
      id_reg_write   <= 0;
      id_wb_sel      <= 0;
      id_ex_halt     <= 0;

    end else if (!stall) begin
      // Normal pipeline advance
      id_ex_pc       <= if_id_pc;
      id_ex_rs1_data <= rs1_data_fwd;
      id_ex_rs2_data <= rs2_data_fwd;
      id_ex_imm      <= imm_val;
      id_ex_rd_addr  <= rd_addr;
      id_ex_rs1_addr <= rs1_addr;
      id_ex_rs2_addr <= rs2_addr;
      id_alu_op      <= ctrl_alu_op;
      id_alu_src     <= ctrl_alu_src;
      id_alu_pc      <= ctrl_alu_pc;
      id_mem_read    <= ctrl_mem_read && issue;
      id_mem_write   <= ctrl_mem_write && issue;
      id_mem_funct3  <= funct3;
      id_reg_write   <= ctrl_reg_write && issue;
      id_wb_sel      <= ctrl_wb_sel;
      id_ex_halt     <= id_halt;
    end
  end

endmodule
