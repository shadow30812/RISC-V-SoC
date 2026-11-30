`timescale 1ns / 1ps

/*
 * Execute Stage with Integrated Forwarding Network MUXes
 *
 * v2.0 additions (all inactive in the default v1.1 configuration):
 *   - M extension (EN_M): multiply partial products for MEM (mul_pp), the
 *     iterative divider (div_unit) that holds EX while it runs (div_busy);
 *   - precise traps (PRECISE): misaligned load/store detection (the access is
 *     cancelled and the instruction carries cause 4 / 6 to the commit point),
 *     the exception, CSR and MRET fields carried to MEM;
 *   - the link value of a jump is PC + 2 for a compressed jump (id_ex_len).
 *
 * v2.2 debug (EN_DEBUG in the core; rv_debug/docs/spec.md 10.6): ex_addr is the load / store address,
 * and the core's trigger compare answers ls_dbg_hit / ls_bp_hit in the same cycle. A hit cancels the
 * access as a misaligned one is cancelled (it has priority over misalignment, as an address breakpoint
 * has in the privileged spec): action 1 marks the instruction debug-tagged (ex_mem_dbg, cause 2),
 * action 0 raises a breakpoint exception (cause 3, mtval = the address). The debug tag of ID passes
 * through (id_ex_dbg). Both inputs are 0 without EN_DEBUG.
 */

module execute #(
    parameter PC_WIDTH = 32,
    parameter EN_M     = 0,
    parameter PRECISE  = 0
) (
    // Control Signals
    input wire clk,
    input wire rst_n,

    // Pipeline Control (from Hazard Unit)
    input wire stall,
    input wire flush,       // trap / MRET redirect: EX/MEM becomes a bubble
    input wire bubble,      // EX holds a running divide: EX/MEM becomes a bubble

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
    input wire        id_ex_valid,
    input wire        id_ex_exc,
    input wire        id_ex_intr,
    input wire [ 3:0] id_ex_cause,
    input wire [31:0] id_ex_tval,
    input wire        id_ex_csr,
    input wire        id_ex_csr_imm,   // CSRRxI: source is zimm (rs1 field), else rs1
    input wire [ 4:0] id_ex_zimm,
    input wire        id_ex_mret,
    input wire        id_ex_fence_inv,
    input wire        id_ex_mul,
    input wire        id_ex_div,
    input wire [ 2:0] id_ex_reason,
    input wire        id_ex_len2,      // compressed instruction (link = PC + 2)

    // Forwarding Data (from MEM and WB stages)
    input wire [31:0] mem_fwd_data,
    input wire [31:0] wb_fwd_data,

    // Forwarding Control (from Hazard Unit)
    // 00 = Normal (from RegFile), 01 = Forward from WB, 10 = Forward from MEM
    input wire [1:0] fwd_a,
    input wire [1:0] fwd_b,

    // Divider status (to Hazard Unit)
    output wire div_busy,

    // Outputs to EX/MEM Pipeline Register
    output reg [PC_WIDTH-1:0] ex_mem_pc,
    output reg [31:0] ex_mem_alu_result,
    output reg [31:0] ex_mem_rs2_data,  // for SW downstream; CSR source value for CSR instructions
    output reg [4:0] ex_mem_rd_addr,

    // Inter-stage signals (from EX)
    output reg ex_mem_read,
    output reg ex_mem_write,
    output reg [2:0] ex_mem_funct3,
    output reg ex_reg_write,
    output reg [1:0] ex_wb_sel,
    output reg ex_mem_halt,
    output reg        ex_mem_valid,
    output reg        ex_mem_exc,
    output reg        ex_mem_intr,
    output reg [ 3:0] ex_mem_cause,
    output reg [31:0] ex_mem_tval,
    output reg        ex_mem_csr,
    output reg [11:0] ex_mem_csr_addr,
    output reg        ex_mem_csr_wr,
    output reg        ex_mem_mret,
    output reg        ex_mem_fence_inv,
    output reg        ex_mem_mul,
    output reg        ex_mem_mul_hi,
    output reg signed [33:0] ex_mem_pp_hh,
    output reg signed [33:0] ex_mem_pp_hl,
    output reg signed [33:0] ex_mem_pp_lh,
    output reg        [31:0] ex_mem_pp_ll,
    output reg [ 2:0] ex_mem_reason,

    // CSR fields that only pass through (from ID)
    input wire [11:0] id_ex_csr_addr,
    input wire        id_ex_csr_wr,

    // v2.2 debug
    input wire        id_ex_dbg,
    output wire [31:0] ex_addr,      // load / store address (alu_out), for the trigger compare
    input wire        ls_dbg_hit,
    input wire        ls_bp_hit,
    output reg        ex_mem_dbg
`ifdef RISCV_FORMAL
    ,
    // RVFI side band (formal / trace builds only)
    input  wire [31:0] id_ex_rvfi_insn,
    input  wire [31:0] id_ex_rvfi_npc,
    input  wire [ 4:0] id_ex_rs1_addr,
    input  wire [ 4:0] id_ex_rs2_addr,
    output reg  [31:0] ex_mem_rvfi_insn,
    output reg  [31:0] ex_mem_rvfi_npc,
    output reg  [ 4:0] ex_mem_rvfi_rs1_addr,
    output reg  [ 4:0] ex_mem_rvfi_rs2_addr,
    output reg  [31:0] ex_mem_rvfi_rs1_rdata,
    output reg  [31:0] ex_mem_rvfi_rs2_rdata
`endif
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

  // Bubble reasons (performance counters, csr.v)
  localparam R_DIV  = 3'd4;
  localparam R_TRAP = 3'd5;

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

  // ------------------------------------------------------------ M extension
  wire signed [33:0] pp_hh, pp_hl, pp_lh;
  wire        [31:0] pp_ll, div_result;
  wire               div_busy_w;
  generate
    if (EN_M) begin : g_m
      mul_pp u_mul_pp (
          .a(fwd_rs1), .b(fwd_rs2), .op(id_mem_funct3[1:0]),
          .pp_hh(pp_hh), .pp_hl(pp_hl), .pp_lh(pp_lh), .pp_ll(pp_ll));
      div_unit u_div (
          .clk(clk), .rst_n(rst_n), .req(id_ex_div), .advance(!stall), .abort(flush),
          .op(id_mem_funct3[1:0]), .a(fwd_rs1), .b(fwd_rs2), .busy(div_busy_w), .result(div_result));
    end else begin : g_no_m
      assign pp_hh = 34'sd0;
      assign pp_hl = 34'sd0;
      assign pp_lh = 34'sd0;
      assign pp_ll = 32'd0;
      assign div_result = 32'd0;
      assign div_busy_w = 1'b0;
    end
  endgenerate
  assign div_busy = div_busy_w;

  // ------------------------------------------------------------ misaligned access
  wire [1:0] acc_size = id_mem_funct3[1:0];
  wire misaligned = (acc_size == 2'b01 && alu_out[0]) || (acc_size == 2'b10 && alu_out[1:0] != 2'b00);
  // v2.2: load / store trigger (cancels the access; wins over misalignment)
  assign ex_addr = alu_out;
  wire ls_trig = PRECISE && (id_mem_read || id_mem_write) && !id_ex_exc && (ls_dbg_hit || ls_bp_hit);
  wire mis_exc = PRECISE && (id_mem_read || id_mem_write) && (misaligned || ls_trig);

  // CSR source operand: zimm (CSRRxI) or the forwarded rs1
  wire [31:0] csr_src = id_ex_csr_imm ? {27'b0, id_ex_zimm} : fwd_rs1;
  wire [31:0] link = id_ex_pc + (id_ex_len2 ? 32'd2 : 32'd4);

`ifdef RISCV_FORMAL
  // RVFI operands: the values the forwarding muxes deliver in the instruction's
  // first EX cycle. A divide then waits in EX (bubble) while its producers
  // retire, after which the muxes would select the older ID/EX copies; the
  // divider itself latches its operands in that first cycle too.
  reg        rvfi_held;
  reg [31:0] rvfi_rs1_h, rvfi_rs2_h;
  wire [31:0] rvfi_rs1_v = rvfi_held ? rvfi_rs1_h : fwd_rs1;
  wire [31:0] rvfi_rs2_v = rvfi_held ? rvfi_rs2_h : fwd_rs2;

  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      rvfi_held             <= 1'b0;
      rvfi_rs1_h            <= 32'h0;
      rvfi_rs2_h            <= 32'h0;
      ex_mem_rvfi_insn      <= 32'h0;
      ex_mem_rvfi_npc       <= 32'h0;
      ex_mem_rvfi_rs1_addr  <= 5'h0;
      ex_mem_rvfi_rs2_addr  <= 5'h0;
      ex_mem_rvfi_rs1_rdata <= 32'h0;
      ex_mem_rvfi_rs2_rdata <= 32'h0;
    end else if (flush) begin
      rvfi_held <= 1'b0;
    end else if (!stall) begin
      if (bubble) begin
        rvfi_held <= 1'b1;
        if (!rvfi_held) begin
          rvfi_rs1_h <= fwd_rs1;
          rvfi_rs2_h <= fwd_rs2;
        end
      end else begin  // the same condition as the EX/MEM advance below
        rvfi_held             <= 1'b0;
        ex_mem_rvfi_insn      <= id_ex_rvfi_insn;
        ex_mem_rvfi_npc       <= id_ex_rvfi_npc;
        ex_mem_rvfi_rs1_addr  <= id_ex_rs1_addr;
        ex_mem_rvfi_rs2_addr  <= id_ex_rs2_addr;
        ex_mem_rvfi_rs1_rdata <= (id_ex_rs1_addr == 5'd0) ? 32'h0 : rvfi_rs1_v;
        ex_mem_rvfi_rs2_rdata <= (id_ex_rs2_addr == 5'd0) ? 32'h0 : rvfi_rs2_v;
      end
    end
  end
`endif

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
      ex_mem_valid      <= 1'b0;
      ex_mem_exc        <= 1'b0;
      ex_mem_intr       <= 1'b0;
      ex_mem_cause      <= 4'd0;
      ex_mem_tval       <= 32'h0;
      ex_mem_csr        <= 1'b0;
      ex_mem_csr_addr   <= 12'h0;
      ex_mem_csr_wr     <= 1'b0;
      ex_mem_mret       <= 1'b0;
      ex_mem_fence_inv  <= 1'b0;
      ex_mem_mul        <= 1'b0;
      ex_mem_mul_hi     <= 1'b0;
      ex_mem_pp_hh      <= 34'sd0;
      ex_mem_pp_hl      <= 34'sd0;
      ex_mem_pp_lh      <= 34'sd0;
      ex_mem_pp_ll      <= 32'd0;
      ex_mem_reason     <= 3'd7;
      ex_mem_dbg        <= 1'b0;

    end else if (flush || (bubble && !stall)) begin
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
      ex_mem_valid      <= 1'b0;
      ex_mem_exc        <= 1'b0;
      ex_mem_intr       <= 1'b0;
      ex_mem_csr        <= 1'b0;
      ex_mem_csr_wr     <= 1'b0;
      ex_mem_mret       <= 1'b0;
      ex_mem_fence_inv  <= 1'b0;
      ex_mem_mul        <= 1'b0;
      ex_mem_reason     <= flush ? R_TRAP : R_DIV;
      ex_mem_dbg        <= 1'b0;

    end else if (!stall) begin
      ex_mem_pc         <= id_ex_pc;
      // JAL and JALR carry their link value (PC+4, PC+2 if compressed) in the
      // result field so MEM-stage forwarding hands dependents the correct rd value
      ex_mem_alu_result <= (id_wb_sel == 2'b10) ? link : id_ex_div ? div_result : alu_out;
      ex_mem_rs2_data   <= id_ex_csr ? csr_src : fwd_rs2;
      ex_mem_rd_addr    <= id_ex_rd_addr;
      ex_mem_read       <= id_mem_read && !mis_exc;
      ex_mem_write      <= id_mem_write && !mis_exc;
      ex_mem_funct3     <= id_mem_funct3;
      ex_reg_write      <= id_reg_write && !mis_exc;
      ex_wb_sel         <= id_wb_sel;
      ex_mem_halt       <= id_ex_halt;
      ex_mem_valid      <= id_ex_valid;
      ex_mem_exc        <= id_ex_exc || mis_exc;
      ex_mem_intr       <= id_ex_intr;
      ex_mem_cause      <= id_ex_exc ? id_ex_cause : ls_trig ? (ls_dbg_hit ? 4'd2 : 4'd3) :
                           (id_mem_write ? 4'd6 : 4'd4);
      ex_mem_tval       <= id_ex_exc ? id_ex_tval : alu_out;
      ex_mem_csr        <= id_ex_csr;
      ex_mem_csr_addr   <= id_ex_csr_addr;
      ex_mem_csr_wr     <= id_ex_csr_wr;
      ex_mem_mret       <= id_ex_mret;
      ex_mem_fence_inv  <= id_ex_fence_inv;
      ex_mem_mul        <= id_ex_mul;
      ex_mem_mul_hi     <= (id_mem_funct3[1:0] != 2'b00);
      ex_mem_pp_hh      <= pp_hh;
      ex_mem_pp_hl      <= pp_hl;
      ex_mem_pp_lh      <= pp_lh;
      ex_mem_pp_ll      <= pp_ll;
      ex_mem_reason     <= id_ex_reason;
      ex_mem_dbg        <= id_ex_dbg || (ls_trig && ls_dbg_hit);
    end
  end

endmodule
