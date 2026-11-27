// kf_arith.sv -- kf_accel arithmetic primitives (Phase 3), bit-exact with
// python/kf_fixed.py (blen, shift_round, saturate, FixedFilter._recip).
//
//   kf_blen       magnitude bits of a two's-complement value: v needs
//                 blen(v) + 1 bits signed (the leading-sign detector that sets
//                 a block-floating-point exponent)
//   kf_writeback  acc * 2^-sh, rounded half-even (with an optional sticky bit)
//                 or truncated (floor) for sh > 0, exact left shift for sh <= 0;
//                 then saturation to W bits (sat flag)
//   kf_recip      1/s for a positive W-bit mantissa: normalise to W - 1
//                 significant bits (shift c), then a restoring divider computes
//                 q = floor(2^(2W - 2 + G) / (s << c)) and sticky = (remainder != 0);
//                 W + G + 1 quotient bits, one per cycle, W + G + 2 cycles from start to done (the reciprocal's
//                 exponent, c - es - (2W - 2 + G), is formed by the sequencer)
//
// W_ACC = 2W + 4 (docs/design.md section 3.1: n <= 8 products cannot overflow it).
// All three are tested against vectors from the Python model
// (tb/unit/tb_kf_arith.sv, python/gen_arith_vectors.py) at several W.

`default_nettype none

module kf_blen #(
  parameter int WI = 40,                 // input width
  parameter int BW = $clog2(WI + 1)      // output width
) (
  input  wire logic signed [WI-1:0] v,
  output logic             [BW-1:0] bl
);
  // t = v for v >= 0, ~v (= -v - 1) for v < 0; bl = bit length of t
  wire [WI-1:0] t = v[WI-1] ? ~v : v;
  always_comb begin
    bl = '0;
    for (int i = 0; i < WI; i++) if (t[i]) bl = BW'(i + 1);
  end
endmodule

module kf_writeback #(
  parameter int W     = 18,
  parameter int WACC  = 2 * W + 4,
  parameter int SHW   = 8                // shift amount: signed, -2^(SHW-1) .. 2^(SHW-1) - 1
) (
  input  wire logic signed [WACC-1:0] acc,
  input  wire logic signed [SHW-1:0]  sh,
  input  wire logic                   trunc,    // 1: floor, 0: round half-even
  input  wire logic                   sticky,   // the true value is slightly above acc (divider remainder)
  output logic signed [W-1:0]         v,
  output logic                        sat
);
  localparam int BW = $clog2(WACC + 1);
  localparam logic signed [W-1:0] VMAX = {1'b0, {(W-1){1'b1}}};
  localparam logic signed [W-1:0] VMIN = {1'b1, {(W-1){1'b0}}};

  logic [BW-1:0] bl;
  kf_blen #(.WI(WACC)) u_bl (.v(acc), .bl(bl));

  // right shift with rounding (sh > 0), computed at WACC + 1 bits (rounding up may carry).
  // The rounding decision uses the round bit (the highest dropped bit) and the OR of the bits below it:
  // rem > half  <=>  round bit and any lower bit;  rem == half  <=>  round bit and no lower bit.
  // That is the same function as comparing rem with half, without two WACC-bit comparators (findings N18).
  logic signed [WACC:0] q, rnd;
  logic                 up, rbit, low;
  always_comb begin
    int s;
    s = (sh > 0) ? int'(sh) : 0;
    if (s > WACC) s = WACC;
    q = (WACC+1)'(acc >>> s);
    rbit = 1'b0;
    low = 1'b0;
    for (int i = 0; i < WACC; i++) begin
      if (i == s - 1) rbit = acc[i];
      if (i < s - 1) low = low | acc[i];
    end
    up = !trunc && (s > 0) && rbit && (low || sticky || q[0]);
    rnd = q + (WACC+1)'(up);
  end

  // left shift (sh <= 0): exact unless the value needs more than W - 1 magnitude bits.
  // After a right shift, the value fits W bits exactly when its bits W-1 .. WACC are all equal.
  logic                 fits;
  assign fits = (&rnd[WACC:W-1]) || !(|rnd[WACC:W-1]);
  always_comb begin
    int l;
    l = (sh < 0) ? -int'(sh) : 0;
    if (sh <= 0) begin
      sat = (acc != '0) && ((int'(bl) + l) > (W - 1));   // 0 << l is 0 (formal check, findings N8)
      v = sat ? (acc[WACC-1] ? VMIN : VMAX) : W'(acc <<< l);
    end else begin
      sat = !fits;
      v = sat ? (rnd[WACC] ? VMIN : VMAX) : W'(rnd);
    end
  end
endmodule

module kf_recip #(
  parameter int W = 18,
  parameter int G = 2                    // guard bits (python/kf_fixed.py GUARD_RECIP)
) (
  input  wire logic                 clk,
  input  wire logic                 rst_n,
  input  wire logic                 start,
  input  wire logic signed [W-1:0]  s,          // the divisor's mantissa; s <= 0 is a divergence
  output logic                      busy,
  output logic                      done,       // one cycle: q, sticky, c and bad are valid
  output logic [W+G:0]              q,          // floor(2^(2W-2+G) / (s << c)), W + G + 1 bits
  output logic                      sticky,     // remainder != 0
  output logic [$clog2(W)-1:0]      c,          // normalisation shift: s << c has W - 1 bits
  output logic                      bad         // s <= 0 (the quotient is then not meaningful)
);
  localparam int QW = W + G + 1;
  localparam int CW = $clog2(W);
  // normalisation: c = (W - 1) - blen(s)
  logic [$clog2(W+1)-1:0] bl;
  kf_blen #(.WI(W)) u_bl (.v(s), .bl(bl));

  logic [W-1:0]   d;           // normalised divisor, W - 1 significant bits
  logic [W:0]     r;           // partial remainder (< 2 d)
  logic [QW-1:0]  qr;
  logic [$clog2(QW+1)-1:0] k;  // quotient bits still to produce

  // restoring division of 2^(2W-2+G) by d (2^(W-2) <= d < 2^(W-1)): the dividend is a 1 followed
  // by zeros, and the quotient has W + G + 1 bits. Processing the dividend's bits above the
  // quotient's range (W - 2 of them, all quotient-zero) leaves the remainder r0 = 2^(W-3) < d;
  // then each of the W + G + 1 steps doubles r (shifting in a 0) and subtracts d if it fits.
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      busy <= 1'b0; done <= 1'b0; d <= '0; r <= '0; qr <= '0; k <= '0; c <= '0; bad <= 1'b0;
    end else begin
      done <= 1'b0;
      if (start && !busy) begin
        logic [W-1:0] sn;
        bad  <= (s <= 0);
        // s <= 0 divides as if s = 1 (python/kf_fixed.py does the same), so c = W - 2
        c    <= (s <= 0) ? CW'(W - 2) : CW'((W - 1) - int'(bl));
        sn   = (s <= 0) ? W'(1) : W'(s);
        d    <= (s <= 0) ? (W'(1) << (W - 2)) : (sn << ((W - 1) - int'(bl)));
        r    <= (W+1)'(1) << (W - 3);
        qr   <= '0;
        k    <= ($clog2(QW+1))'(QW);
        busy <= 1'b1;
      end else if (busy) begin
        // invariant: r < d before the shift
        logic [W:0] r2;
        r2 = {r[W-1:0], 1'b0};
        if (r2 >= {1'b0, d}) begin
          r  <= r2 - {1'b0, d};
          qr <= {qr[QW-2:0], 1'b1};
        end else begin
          r  <= r2;
          qr <= {qr[QW-2:0], 1'b0};
        end
        k <= k - 1'b1;
        if (k == 1) begin
          busy <= 1'b0;
          done <= 1'b1;
        end
      end
    end
  end
  assign q = qr;
  assign sticky = (r != '0);
endmodule

`default_nettype wire
