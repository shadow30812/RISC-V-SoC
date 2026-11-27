// fixed_point_utils.sv
//
// Fixed-point primitives with explicit widths.  Nothing here relies on
// implicit SystemVerilog sign extension or truncation: every module states
// its input and output widths and performs extension/narrowing explicitly.
//
//   fixed_point_pkg  rounding-mode codes shared by every module
//   fxp_round        y = round(x / 2^SHIFT) under a selectable policy
//   fxp_sat          saturate a signed value to a narrower width (+ flag)
//   fxp_narrow       drop MSBs that are known to be sign copies (+ ovf flag
//                    for the simulation checkers; the flag is unused in
//                    synthesis and is removed by the tools)
//
// The Python model (python/fixed_point.py) implements the same policies
// from their mathematical definitions; tb/tb_fxp.sv compares the two
// exhaustively for small widths.

`default_nettype none

// Lint waiver: the plan names this file fixed_point_utils.sv; it holds a
// package and three modules, so the file name cannot match all of them.
/* verilator lint_off DECLFILENAME */
package fixed_point_pkg;
  localparam int RND_TRUNC     = 0;  // floor(x / 2^s)              (toward -inf)
  localparam int RND_HALF_UP   = 1;  // nearest, ties toward +inf
  localparam int RND_HALF_EVEN = 2;  // nearest, ties to even (convergent)
  localparam int RND_HALF_AWAY = 3;  // nearest, ties away from zero
endpackage : fixed_point_pkg


// ---------------------------------------------------------------------------
// fxp_round: y = round(x / 2^SHIFT).
//
// Implemented as floor((x + bias) / 2^SHIFT) with
//   TRUNC      bias = 0
//   HALF_UP    bias = 2^(SHIFT-1)
//   HALF_EVEN  bias = 2^(SHIFT-1) - 1 + x[SHIFT]   (x[SHIFT] = kept LSB)
//   HALF_AWAY  bias = 2^(SHIFT-1) - sign(x)
// The addition is done in IN_W+1 bits, which cannot overflow because
// 0 <= bias <= 2^(SHIFT-1) <= 2^(IN_W-1).  The output keeps that extra MSB
// (width IN_W - SHIFT + 1) so a rounding carry is never lost; the caller
// narrows or saturates explicitly.
// ---------------------------------------------------------------------------
module fxp_round #(
  parameter int IN_W  = 16,
  parameter int SHIFT = 1,
  parameter int MODE  = 2
) (
  input  wire logic signed [IN_W-1:0]  x,
  output logic signed [IN_W-SHIFT:0]   y
);
  import fixed_point_pkg::*;

  if (SHIFT < 0 || SHIFT > IN_W - 1) begin : g_bad_shift
    $error("fxp_round: SHIFT=%0d must be in [0, IN_W-1=%0d]", SHIFT, IN_W - 1);
  end
  if (MODE < RND_TRUNC || MODE > RND_HALF_AWAY) begin : g_bad_mode
    $error("fxp_round: unsupported MODE=%0d", MODE);
  end

  logic signed [IN_W:0] xe;
  assign xe = {x[IN_W-1], x};

  if (SHIFT == 0) begin : g_pass
    assign y = xe;
  end else begin : g_round
    logic signed [IN_W:0] bias;
    logic signed [IN_W:0] sum;
    localparam logic signed [IN_W:0] HALF = (IN_W+1)'(1) <<< (SHIFT - 1);

    if (MODE == RND_TRUNC) begin : g_trunc
      assign bias = '0;
    end else if (MODE == RND_HALF_UP) begin : g_up
      assign bias = HALF;
    end else if (MODE == RND_HALF_EVEN) begin : g_even
      assign bias = HALF - (IN_W+1)'(1) + {{IN_W{1'b0}}, xe[SHIFT]};
    end else begin : g_away
      assign bias = HALF - {{IN_W{1'b0}}, xe[IN_W]};
    end

    assign sum = xe + bias;
    assign y   = sum[IN_W:SHIFT];
    /* verilator lint_off UNUSEDSIGNAL */
    logic [SHIFT-1:0] unused_frac;     // bits removed by the shift
    assign unused_frac = sum[SHIFT-1:0];
    /* verilator lint_on UNUSEDSIGNAL */
  end
endmodule : fxp_round


// ---------------------------------------------------------------------------
// fxp_sat: clip a signed IN_W-bit value to OUT_W bits; sat = 1 when clipped.
// ---------------------------------------------------------------------------
module fxp_sat #(
  parameter int IN_W  = 17,
  parameter int OUT_W = 16
) (
  input  wire logic signed [IN_W-1:0]  x,
  output logic signed [OUT_W-1:0]      y,
  output logic                         sat
);
  if (OUT_W >= IN_W) begin : g_widen
    assign y   = OUT_W'(x);              // signed operand: sign-extends
    assign sat = 1'b0;
  end else begin : g_clip
    // In range iff the top IN_W-OUT_W+1 bits are all equal to the sign.
    logic [IN_W-OUT_W:0] top;
    assign top = x[IN_W-1:OUT_W-1];
    assign sat = !((&top) || !(|top));
    localparam logic signed [OUT_W-1:0] MAXV = {1'b0, {(OUT_W-1){1'b1}}};
    localparam logic signed [OUT_W-1:0] MINV = {1'b1, {(OUT_W-1){1'b0}}};
    assign y = sat ? (x[IN_W-1] ? MINV : MAXV) : x[OUT_W-1:0];
  end
endmodule : fxp_sat


// ---------------------------------------------------------------------------
// fxp_narrow: keep the low OUT_W bits of a value whose dropped MSBs are, by
// design, copies of the sign bit.  ovf flags a violation of that invariant;
// it is observed only by the bound simulation checkers.
// ---------------------------------------------------------------------------
module fxp_narrow #(
  parameter int IN_W  = 18,
  parameter int OUT_W = 17
) (
  input  wire logic signed [IN_W-1:0]  x,
  output logic signed [OUT_W-1:0]      y,
  output logic                         ovf
);
  if (OUT_W > IN_W) begin : g_bad
    $error("fxp_narrow: OUT_W=%0d > IN_W=%0d", OUT_W, IN_W);
  end else if (OUT_W == IN_W) begin : g_same
    assign y   = x;
    assign ovf = 1'b0;
  end else begin : g_drop
    logic [IN_W-OUT_W:0] top;
    assign top = x[IN_W-1:OUT_W-1];
    assign ovf = !((&top) || !(|top));
    assign y   = x[OUT_W-1:0];
  end
endmodule : fxp_narrow
/* verilator lint_on DECLFILENAME */

`default_nettype wire
