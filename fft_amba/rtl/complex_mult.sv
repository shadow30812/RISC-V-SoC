// complex_mult.sv -- pipelined signed complex multiplier (4-multiplier form).
//
//   p_re = a_re * b_re - a_im * b_im
//   p_im = a_re * b_im + a_im * b_re
//
// Widths (all explicit):
//   a: A_W bits, b: B_W bits
//   each product: A_W + B_W bits  (exact: |(-2^(A_W-1)) * (-2^(B_W-1))| =
//                                   2^(A_W+B_W-2) < 2^(A_W+B_W-1))
//   each sum:     A_W + B_W + 1 bits (exact)
// No rounding happens here; the caller rounds once from full precision.
//
// Pipeline (all registers enabled by ce, no reset on data):
//   R1 operand registers -> R2 product registers -> R3 add/sub registers
// Latency LATENCY = 3.  This maps onto DSP48E1 A/B, M and P registers when
// A_W <= 25 and B_W <= 18 (the post-adder takes the second product).  The
// 3-multiplier (Gauss) form saves one multiplier per complex product but
// needs a pre-adder and wider operands; it is a later option only if the
// synthesis results justify it (docs/architecture.md).

`default_nettype none

module complex_mult #(
  parameter int A_W = 18,
  parameter int B_W = 16
) (
  input  wire logic                    clk,
  input  wire logic                    ce,
  input  wire logic signed [A_W-1:0]   a_re,
  input  wire logic signed [A_W-1:0]   a_im,
  input  wire logic signed [B_W-1:0]   b_re,
  input  wire logic signed [B_W-1:0]   b_im,
  output logic signed [A_W+B_W:0]      p_re,
  output logic signed [A_W+B_W:0]      p_im
);
  localparam int PW = A_W + B_W;

  logic signed [A_W-1:0] ar_q, ai_q;
  logic signed [B_W-1:0] br_q, bi_q;
  logic signed [PW-1:0]  rr_q, ii_q, ri_q, ir_q;

  always_ff @(posedge clk) begin
    if (ce) begin
      // R1
      ar_q <= a_re;
      ai_q <= a_im;
      br_q <= b_re;
      bi_q <= b_im;
      // R2: operands are sign-extended to PW before multiplying, so the
      // multiplication is performed at the full product width.
      rr_q <= PW'(ar_q) * PW'(br_q);
      ii_q <= PW'(ai_q) * PW'(bi_q);
      ri_q <= PW'(ar_q) * PW'(bi_q);
      ir_q <= PW'(ai_q) * PW'(br_q);
      // R3
      p_re <= (PW+1)'(rr_q) - (PW+1)'(ii_q);
      p_im <= (PW+1)'(ri_q) + (PW+1)'(ir_q);
    end
  end
endmodule : complex_mult

`default_nettype wire
