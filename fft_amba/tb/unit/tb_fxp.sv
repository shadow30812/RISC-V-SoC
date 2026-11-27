// tb_fxp.sv -- exhaustive unit test of the fixed-point primitives.
//
//   fxp_round   IN_W = 8, every SHIFT 0..7, every rounding MODE, all 256 inputs
//   fxp_sat     IN_W = 9 -> OUT_W = 6, all 512 inputs
//   fxp_narrow  IN_W = 9 -> OUT_W = 6, all 512 inputs (value + ovf flag)
//   complex_add W = 4, all 65536 operand combinations
//
// The reference values are computed here with real arithmetic ($floor),
// written from the definitions in docs/fixed_point.md, not from the RTL's
// bias-and-shift formulation.

module tb_fxp;
  import fixed_point_pkg::*;

  localparam int IW = 8;
  int errors = 0, checks = 0;

  // ---------------- fxp_round: 4 modes x 8 shifts ----------------
  logic signed [IW-1:0] x;
  logic signed [IW:0]   yr [4][IW];          // widest output is IW+1 (SHIFT=0)

  for (genvar m = 0; m < 4; m++) begin : g_mode
    for (genvar s = 0; s < IW; s++) begin : g_shift
      logic signed [IW-s:0] y;
      fxp_round #(.IN_W(IW), .SHIFT(s), .MODE(m)) u (.x(x), .y(y));
      assign yr[m][s] = (IW+1)'(y);
    end
  end

  function automatic longint ref_round(longint v, int s, int mode);
    real q, f, fl;
    if (s == 0) return v;
    q  = real'(v) / real'(longint'(1) << s);
    fl = $floor(q);
    f  = q - fl;
    case (mode)
      RND_TRUNC:     return longint'(fl);
      RND_HALF_UP:   return longint'($floor(q + 0.5));
      RND_HALF_EVEN: begin
        if (f > 0.5) return longint'(fl) + 1;
        if (f < 0.5) return longint'(fl);
        return (longint'(fl) % 2 == 0) ? longint'(fl) : longint'(fl) + 1;
      end
      default: begin                                 // half away from zero
        if (q >= 0) return longint'($floor(q + 0.5));
        return -longint'($floor(-q + 0.5));
      end
    endcase
  endfunction

  // ---------------- fxp_sat / fxp_narrow ----------------
  logic signed [8:0] xs;
  logic signed [5:0] ys, yn;
  logic              sat, ovf;
  fxp_sat    #(.IN_W(9), .OUT_W(6)) u_sat (.x(xs), .y(ys), .sat(sat));
  fxp_narrow #(.IN_W(9), .OUT_W(6)) u_nar (.x(xs), .y(yn), .ovf(ovf));

  // ---------------- complex_add ----------------
  logic signed [3:0] are, aim, bre, bim;
  logic signed [4:0] sre, sim, dre, dim;
  complex_add #(.W(4)) u_add (.a_re(are), .a_im(aim), .b_re(bre), .b_im(bim),
                              .sum_re(sre), .sum_im(sim), .dif_re(dre), .dif_im(dim));

  task automatic chk(bit ok, string msg);
    checks++;
    if (!ok) begin
      errors++;
      if (errors <= 20) $display("FAIL: %s", msg);
    end
  endtask

  initial begin
    for (int v = -(1 << (IW - 1)); v < (1 << (IW - 1)); v++) begin
      x = IW'(v);
      #1;
      for (int m = 0; m < 4; m++)
        for (int s = 0; s < IW; s++)
          chk(longint'(yr[m][s]) == ref_round(v, s, m),
              $sformatf("round x=%0d s=%0d mode=%0d got %0d exp %0d", v, s, m, yr[m][s], ref_round(v, s, m)));
    end
    for (int v = -256; v < 256; v++) begin
      int e;
      xs = 9'(v);
      #1;
      e = (v > 31) ? 31 : (v < -32) ? -32 : v;
      chk(int'(ys) == e && sat == (v != e), $sformatf("sat x=%0d got %0d/%0b", v, ys, sat));
      chk(ovf == (v > 31 || v < -32) && (ovf || int'(yn) == v), $sformatf("narrow x=%0d", v));
    end
    for (int a = 0; a < 65536; a++) begin
      int ar, ai, br, bi;
      ar = int'($signed(4'(a)));
      ai = int'($signed(4'(a >> 4)));
      br = int'($signed(4'(a >> 8)));
      bi = int'($signed(4'(a >> 12)));
      are = 4'(ar); aim = 4'(ai); bre = 4'(br); bim = 4'(bi);
      #1;
      chk(int'(sre) == ar + br && int'(sim) == ai + bi && int'(dre) == ar - br &&
          int'(dim) == ai - bi, $sformatf("complex_add %0d %0d %0d %0d", ar, ai, br, bi));
    end
    $display("tb_fxp %s: checks=%0d errors=%0d", errors == 0 ? "PASS" : "FAIL", checks, errors);
    tb_unit_pkg::write_json("tb_fxp", checks, errors);
    $finish;
  end
endmodule : tb_fxp
