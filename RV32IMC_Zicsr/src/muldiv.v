`timescale 1ns / 1ps

/*
 * M extension arithmetic (EN_M = 1).
 *
 * Multiply: "timed like a load". EX computes four partial products of the
 * 33 x 33-bit signed operands (the 33rd bit is the sign or zero extension that
 * selects MULH / MULHSU / MULHU); they are registered in EX/MEM, and MEM adds
 * them and selects the low or high word (mul_sum). The result therefore
 * appears where load data appears, and the hazard unit's load-use interlock
 * covers it: an instruction that needs the product right behind the multiply
 * waits one cycle, every other case forwards normally.
 *
 *   a = ah * 2^16 + al   (ah: signed 17 bits, al: unsigned 16 bits), b likewise
 *   a * b = (ah*bh) << 32 + (ah*bl + al*bh) << 16 + al*bl
 *
 * Each partial product is at most 17 x 17 bits signed, so each maps to one
 * DSP48E1 (25 x 18 multiplier); its output register is the EX/MEM register.
 *
 * Divide: an iterative radix-2 restoring divider on the operand magnitudes
 * (div_unit), with the leading zeros of the dividend skipped. It occupies EX
 * for 4 + (32 - clz(|dividend|)) cycles (at most 36) while older instructions
 * drain; see execute.v and hazard.v (busy).
 */

// ---------------------------------------------------------------- multiply, EX part
module mul_pp (
    input  wire [31:0] a,
    input  wire [31:0] b,
    input  wire [ 1:0] op,        // funct3[1:0]: 00 MUL, 01 MULH, 10 MULHSU, 11 MULHU
    output wire signed [33:0] pp_hh,
    output wire signed [33:0] pp_hl,
    output wire signed [33:0] pp_lh,
    output wire        [31:0] pp_ll
);
  // rs1 is signed for MULH and MULHSU, rs2 only for MULH (MUL's low word does not depend on it)
`ifdef RISCV_FORMAL_ALTOPS
  // riscv-formal alternative operations (docs: rvfi.rst): (rs1 + rs2) or
  // (rs1 - rs2), XORed with a per-instruction mask, replace the product so
  // the proofs stay tractable; the pipeline timing is unchanged.
  wire [31:0] alt = (op == 2'b00) ? ((a + b) ^ 32'h5876063e) :
                    (op == 2'b01) ? ((a + b) ^ 32'hf6583fb7) :
                    (op == 2'b10) ? ((a - b) ^ 32'hecfbe137) : ((a + b) ^ 32'h949ce5e8);
  assign pp_hh = (op == 2'b00) ? 34'sd0 : $signed({2'b00, alt});  // high word of the sum
  assign pp_hl = 34'sd0;
  assign pp_lh = 34'sd0;
  assign pp_ll = (op == 2'b00) ? alt : 32'd0;
`else
  wire a_signed = (op == 2'b01) || (op == 2'b10);
  wire b_signed = (op == 2'b01);
  wire signed [16:0] ah = {a_signed & a[31], a[31:16]};
  wire signed [16:0] bh = {b_signed & b[31], b[31:16]};
  wire signed [16:0] al = {1'b0, a[15:0]};
  wire signed [16:0] bl = {1'b0, b[15:0]};

  assign pp_hh = ah * bh;
  assign pp_hl = ah * bl;
  assign pp_lh = al * bh;
  assign pp_ll = a[15:0] * b[15:0];
`endif
endmodule

// ---------------------------------------------------------------- multiply, MEM part
module mul_sum (
    input  wire signed [33:0] pp_hh,
    input  wire signed [33:0] pp_hl,
    input  wire signed [33:0] pp_lh,
    input  wire        [31:0] pp_ll,
    input  wire               high,   // MULH / MULHSU / MULHU
    output wire        [31:0] result
);
  wire signed [65:0] mid = $signed({{32{pp_hl[33]}}, pp_hl}) + $signed({{32{pp_lh[33]}}, pp_lh});
  wire signed [65:0] p = ($signed({pp_hh, 32'b0})) + (mid <<< 16) + $signed({34'b0, pp_ll});
  assign result = high ? p[63:32] : p[31:0];
endmodule

// ---------------------------------------------------------------- divide
module div_unit (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        req,      // EX holds a DIV/DIVU/REM/REMU (operands valid this cycle)
    input  wire        advance,  // EX/MEM takes the result this cycle
    input  wire        abort,    // EX is flushed (an older instruction traps)
    input  wire [ 1:0] op,       // funct3[1:0]: 00 DIV, 01 DIVU, 10 REM, 11 REMU
    input  wire [31:0] a,
    input  wire [31:0] b,
    output wire        busy,     // req and the result is not ready: EX must not advance
    output wire [31:0] result
);
  localparam S_IDLE = 3'd0, S_PREP = 3'd1, S_CALC = 3'd2, S_FIX = 3'd3, S_DONE = 3'd4;
  reg [2:0] state;
  reg [31:0] da, db;          // magnitudes
  reg        neg_q, neg_r, want_rem, by_zero;
  reg [31:0] a_raw;           // dividend as given (REM/REMU by zero returns it)
  reg [32:0] rem;
  reg [31:0] q;
  reg [ 5:0] count;
  reg [31:0] res;
`ifdef RISCV_FORMAL_ALTOPS
  reg [31:0] alt_res;  // riscv-formal alternative result, latched with the operands
`endif

  wire is_signed = !op[0];
  wire sa = is_signed && a[31];
  wire sb = is_signed && b[31];

  // count leading zeros of da (32 when da == 0)
  function [5:0] clz32;
    input [31:0] v;
    integer k;
    reg found;
    begin
      clz32 = 6'd32;
      found = 1'b0;
      for (k = 31; k >= 0; k = k - 1)
        if (!found && v[k]) begin
          clz32 = 6'd31 - k[5:0];
          found = 1'b1;
        end
    end
  endfunction

  wire [5:0]  lz = clz32(da);
  wire [32:0] rem_sh = {rem[31:0], q[31]};
  wire [32:0] diff = rem_sh - {1'b0, db};

  assign busy = req && (state != S_DONE);
  assign result = res;

  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      state    <= S_IDLE;
      da       <= 32'h0;
      db       <= 32'h0;
      a_raw    <= 32'h0;
      neg_q    <= 1'b0;
      neg_r    <= 1'b0;
      want_rem <= 1'b0;
      by_zero  <= 1'b0;
      rem      <= 33'h0;
      q        <= 32'h0;
      count    <= 6'd0;
      res      <= 32'h0;
`ifdef RISCV_FORMAL_ALTOPS
      alt_res  <= 32'h0;
`endif
    end else if (abort) begin
      state <= S_IDLE;
    end else begin
      case (state)
        S_IDLE:
        if (req) begin
          da       <= sa ? -a : a;
          db       <= sb ? -b : b;
          a_raw    <= a;
          neg_q    <= sa ^ sb;
          neg_r    <= sa;
          want_rem <= op[1];
          by_zero  <= (b == 32'h0);
          state    <= S_PREP;
`ifdef RISCV_FORMAL_ALTOPS
          alt_res  <= (a - b) ^ ((op == 2'b00) ? 32'h7f8529ec : (op == 2'b01) ? 32'h10e8fd70 :
                                 (op == 2'b10) ? 32'h8da68fa5 : 32'h3138d0e1);
`endif
        end
        S_PREP: begin
          // skip the dividend's leading zeros: only 32 - lz quotient bits can be non-zero
          q     <= da << lz;
          rem   <= 33'h0;
          count <= 6'd32 - lz;
          state <= by_zero ? S_FIX : S_CALC;
          if (lz == 6'd32) state <= S_FIX;  // dividend 0: q = 0, remainder 0
        end
        S_CALC: begin
          if (count == 6'd0) state <= S_FIX;
          else begin
            q     <= {q[30:0], !diff[32]};
            rem   <= diff[32] ? rem_sh : diff;
            count <= count - 6'd1;
            if (count == 6'd1) state <= S_FIX;
          end
        end
        S_FIX: begin
          // (ALTOPS replaces the chain rather than overriding it afterwards:
          // Yosys 0.68 drops a nonblocking assignment that follows a complete
          // if / else of the same register, docs/v2_findings.md F7)
`ifdef RISCV_FORMAL_ALTOPS
          res <= alt_res;
`else
          if (by_zero) res <= want_rem ? a_raw : 32'hFFFF_FFFF;
          else if (want_rem) res <= neg_r ? -rem[31:0] : rem[31:0];
          else res <= neg_q ? -q : q;
`endif
          state <= S_DONE;
        end
        S_DONE:  if (advance || !req) state <= S_IDLE;
        default: state <= S_IDLE;
      endcase
    end
  end
endmodule
