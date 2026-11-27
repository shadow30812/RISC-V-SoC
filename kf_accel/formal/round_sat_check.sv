// round_sat_check.sv -- formal check of kf_writeback (rtl/kf_arith.sv), exhaustive at W = 6.
//
// For every accumulator value (16 bits), shift (-12 .. 20), rounding mode and sticky
// bit, the RTL must equal a specification written differently from it:
//   * the shift is applied in 64-bit arithmetic: sh <= 0 multiplies by 2^-sh exactly;
//     sh > 0 takes floor(acc / 2^sh) and the remainder rem = acc - floor * 2^sh;
//   * half-even rounding compares 2 * rem with 2^sh (no "half" constant): round up if
//     2 rem > 2^sh, or 2 rem = 2^sh and (sticky or the floor is odd); truncation never rounds up;
//   * saturation clips the exact 64-bit result to [-2^(W-1), 2^(W-1) - 1] and reports it.
// SymbiYosys proves the assertion for all inputs (formal/round_sat.sby, a combinational check).
`default_nettype none
module round_sat_check (
  input wire logic signed [15:0] acc,
  input wire logic signed [7:0]  sh,
  input wire logic               trunc,
  input wire logic               sticky
);
  localparam int W = 6;
  logic signed [W-1:0] v;
  logic                sat;
  kf_writeback #(.W(W), .WACC(16), .SHW(8)) dut (.acc(acc), .sh(sh), .trunc(trunc), .sticky(sticky), .v(v), .sat(sat));

  logic signed [63:0] a64, fl, rem, two_rem, pw, r, spec_v;
  logic               up, spec_sat;
  always_comb begin
    a64 = 64'(acc);
    if (sh <= 0) begin
      r = a64 <<< (-sh);
      up = 1'b0; fl = r; rem = 0; pw = 1; two_rem = 0;
    end else begin
      pw = 64'sd1 <<< sh;
      fl = a64 >>> sh;                        // floor
      rem = a64 - fl * pw;                    // 0 <= rem < 2^sh
      two_rem = rem <<< 1;
      up = !trunc && ((two_rem > pw) || ((two_rem == pw) && (sticky || fl[0])));
      r = fl + 64'(up);
    end
    spec_sat = (r > 64'sd31) || (r < -64'sd32);
    spec_v = spec_sat ? ((r < 0) ? -64'sd32 : 64'sd31) : r;
  end

  always_comb begin
    if (sh >= -12 && sh <= 20) begin
      assert (sat == spec_sat);
      assert (64'(v) == spec_v);
    end
  end
endmodule
`default_nettype wire
