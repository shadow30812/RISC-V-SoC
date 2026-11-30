`timescale 1ns / 1ps

/*
 * RV32C expander: one 16-bit compressed instruction -> its 32-bit equivalent
 *
 * Purely combinational; used at the end of IF (fetch.v, EN_C = 1), so ID, EX,
 * MEM and WB only ever see 32-bit instructions. The only downstream
 * differences are "PC + 2" (link, fall-through PC) via if_id_len2.
 *
 * Covered: every RV32C instruction of the C extension without F / D
 * (C.ADDI4SPN, C.LW, C.SW; C.NOP / C.ADDI, C.JAL, C.LI, C.ADDI16SP, C.LUI,
 * C.SRLI, C.SRAI, C.ANDI, C.SUB, C.XOR, C.OR, C.AND, C.J, C.BEQZ, C.BNEZ;
 * C.SLLI, C.LWSP, C.JR, C.MV, C.EBREAK, C.JALR, C.ADD, C.SWSP).
 * HINT encodings (rd = x0, or a zero shift / immediate where the spec calls
 * it a HINT) expand to the corresponding harmless 32-bit instruction.
 *
 * illegal = 1 (and inst = 0x00000000, itself an illegal 32-bit instruction,
 * so decode raises cause 2 and takes mtval from the 16-bit encoding) for:
 *   the all-zero halfword (C.UNIMP) and C.ADDI4SPN with nzuimm = 0,
 *   C.ADDI16SP / C.LUI with a zero immediate, C.LWSP with rd = x0,
 *   C.JR with rs1 = x0, shift amounts with bit 5 set (RV32),
 *   the RV64 / F / D encodings (C.SUBW, C.ADDW, C.FLD, C.FLW, C.FSD, C.FSW,
 *   C.FLDSP, C.FLWSP, C.FSDSP, C.FSWSP) and the reserved ones.
 * Bits 1:0 = 11 is not a compressed instruction; the caller never passes one.
 */

module rvc_expand (
    input  wire [15:0] c,
    output reg  [31:0] inst,
    output reg         illegal
);
  localparam OP_IMM = 7'b0010011, OP_LOAD = 7'b0000011, OP_STORE = 7'b0100011, OP_JAL = 7'b1101111,
             OP_JALR = 7'b1100111, OP_BRANCH = 7'b1100011, OP_LUI = 7'b0110111, OP_OP = 7'b0110011;

  // register fields: full (5-bit) and the 3-bit "prime" ones (x8..x15)
  wire [4:0] rd    = c[11:7];
  wire [4:0] rs2   = c[6:2];
  wire [4:0] rdp   = {2'b01, c[4:2]};
  wire [4:0] rs1p  = {2'b01, c[9:7]};
  wire [2:0] f3    = c[15:13];

  // immediates (as defined in the RVC chapter's instruction-format figures)
  wire [11:0] imm_ciw = {2'b0, c[10:7], c[12:11], c[5], c[6], 2'b0};              // ADDI4SPN nzuimm
  wire [11:0] imm_lw  = {5'b0, c[5], c[12:10], c[6], 2'b0};                       // C.LW / C.SW
  wire [11:0] imm_ci  = {{7{c[12]}}, c[6:2]};                                     // ADDI / LI / ANDI
  wire [11:0] imm_16sp = {{3{c[12]}}, c[4:3], c[5], c[2], c[6], 4'b0};            // ADDI16SP
  wire [19:0] imm_lui = {{15{c[12]}}, c[6:2]};                                    // LUI nzimm[17:12]
  wire [20:0] imm_j   = {{10{c[12]}}, c[8], c[10:9], c[6], c[7], c[2], c[11], c[5:3], 1'b0};
  wire [12:0] imm_b   = {{5{c[12]}}, c[6:5], c[2], c[11:10], c[4:3], 1'b0};
  wire [11:0] imm_lwsp = {4'b0, c[3:2], c[12], c[6:4], 2'b0};
  wire [11:0] imm_swsp = {4'b0, c[8:7], c[12:9], 2'b0};
  wire [ 4:0] shamt   = c[6:2];

  function [31:0] i_type(input [11:0] imm, input [4:0] rs1, input [2:0] fn3, input [4:0] rdd, input [6:0] op);
    i_type = {imm, rs1, fn3, rdd, op};
  endfunction
  function [31:0] s_type(input [11:0] imm, input [4:0] rs2v, input [4:0] rs1, input [2:0] fn3);
    s_type = {imm[11:5], rs2v, rs1, fn3, imm[4:0], OP_STORE};
  endfunction
  function [31:0] b_type(input [12:0] imm, input [4:0] rs1, input [2:0] fn3);
    b_type = {imm[12], imm[10:5], 5'd0, rs1, fn3, imm[4:1], imm[11], OP_BRANCH};
  endfunction
  function [31:0] j_type(input [20:0] imm, input [4:0] rdd);
    j_type = {imm[20], imm[10:1], imm[11], imm[19:12], rdd, OP_JAL};
  endfunction
  function [31:0] r_type(input [6:0] f7, input [4:0] rs2v, input [4:0] rs1, input [2:0] fn3, input [4:0] rdd);
    r_type = {f7, rs2v, rs1, fn3, rdd, OP_OP};
  endfunction

  always @(*) begin
    inst    = 32'h0;
    illegal = 1'b0;
    case (c[1:0])
      // ------------------------------------------------------------ quadrant 0
      2'b00:
      case (f3)
        3'b000: begin  // C.ADDI4SPN (nzuimm = 0, which includes 0x0000, is illegal)
          inst = i_type(imm_ciw, 5'd2, 3'b000, rdp, OP_IMM);
          illegal = (imm_ciw == 12'd0);
        end
        3'b010: inst = i_type(imm_lw, rs1p, 3'b010, rdp, OP_LOAD);  // C.LW
        3'b110: inst = s_type(imm_lw, rdp, rs1p, 3'b010);           // C.SW (rs2' in bits 4:2)
        default: illegal = 1'b1;  // C.FLD / C.FLW / reserved / C.FSD / C.FSW
      endcase
      // ------------------------------------------------------------ quadrant 1
      2'b01:
      case (f3)
        3'b000: inst = i_type(imm_ci, rd, 3'b000, rd, OP_IMM);       // C.NOP / C.ADDI (HINTs included)
        3'b001: inst = j_type(imm_j, 5'd1);                          // C.JAL (RV32)
        3'b010: inst = i_type(imm_ci, 5'd0, 3'b000, rd, OP_IMM);     // C.LI
        3'b011:
        if (rd == 5'd2) begin  // C.ADDI16SP
          inst = i_type(imm_16sp, 5'd2, 3'b000, 5'd2, OP_IMM);
          illegal = (imm_16sp == 12'd0);
        end else begin  // C.LUI
          inst = {imm_lui, rd, OP_LUI};
          illegal = ({c[12], c[6:2]} == 6'd0);
        end
        3'b100:
        case (c[11:10])
          2'b00: begin  // C.SRLI
            inst = i_type({7'b0000000, shamt}, rs1p, 3'b101, rs1p, OP_IMM);
            illegal = c[12];
          end
          2'b01: begin  // C.SRAI
            inst = i_type({7'b0100000, shamt}, rs1p, 3'b101, rs1p, OP_IMM);
            illegal = c[12];
          end
          2'b10: inst = i_type(imm_ci, rs1p, 3'b111, rs1p, OP_IMM);  // C.ANDI
          default:
          if (c[12]) illegal = 1'b1;  // C.SUBW / C.ADDW (RV64) and reserved
          else
            case (c[6:5])
              2'b00: inst = r_type(7'b0100000, rdp, rs1p, 3'b000, rs1p);  // C.SUB
              2'b01: inst = r_type(7'b0000000, rdp, rs1p, 3'b100, rs1p);  // C.XOR
              2'b10: inst = r_type(7'b0000000, rdp, rs1p, 3'b110, rs1p);  // C.OR
              default: inst = r_type(7'b0000000, rdp, rs1p, 3'b111, rs1p);  // C.AND
            endcase
        endcase
        3'b101: inst = j_type(imm_j, 5'd0);                // C.J
        3'b110: inst = b_type(imm_b, rs1p, 3'b000);        // C.BEQZ
        default: inst = b_type(imm_b, rs1p, 3'b001);       // C.BNEZ
      endcase
      // ------------------------------------------------------------ quadrant 2
      2'b10:
      case (f3)
        3'b000: begin  // C.SLLI
          inst = i_type({7'b0000000, shamt}, rd, 3'b001, rd, OP_IMM);
          illegal = c[12];
        end
        3'b010: begin  // C.LWSP
          inst = i_type(imm_lwsp, 5'd2, 3'b010, rd, OP_LOAD);
          illegal = (rd == 5'd0);
        end
        3'b100:
        if (!c[12]) begin
          if (rs2 == 5'd0) begin  // C.JR
            inst = i_type(12'd0, rd, 3'b000, 5'd0, OP_JALR);
            illegal = (rd == 5'd0);
          end else inst = r_type(7'b0, rs2, 5'd0, 3'b000, rd);  // C.MV
        end else begin
          if (rs2 == 5'd0) begin
            if (rd == 5'd0) inst = 32'h0010_0073;                        // C.EBREAK
            else inst = i_type(12'd0, rd, 3'b000, 5'd1, OP_JALR);        // C.JALR
          end else inst = r_type(7'b0, rs2, rd, 3'b000, rd);              // C.ADD
        end
        3'b110: inst = s_type(imm_swsp, rs2, 5'd2, 3'b010);  // C.SWSP
        default: illegal = 1'b1;  // C.FLDSP / C.FLWSP / C.FSDSP / C.FSWSP
      endcase
      default: illegal = 1'b1;  // not compressed (the caller never passes one)
    endcase
    if (illegal) inst = 32'h0;
  end
endmodule
