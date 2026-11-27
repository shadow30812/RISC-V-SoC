// tb_complex_mult.sv -- unit test of the pipelined complex multiplier.
//
// Random and corner operands (most negative / most positive values in every
// combination) are applied with a random clock enable.  The expected
// product is computed with 64-bit integers; it must appear on p_re/p_im
// exactly three ENABLED edges after the operands were presented, and the
// output must hold while ce is low.

module tb_complex_mult;
  parameter int A_W = 18;
  parameter int B_W = 16;
  localparam int PW = A_W + B_W + 1;

  logic clk = 0;
  always #5 clk = ~clk;

  logic ce = 0;
  logic signed [A_W-1:0] ar = 0, ai = 0;
  logic signed [B_W-1:0] br = 0, bi = 0;
  logic signed [PW-1:0]  pr, pi;

  complex_mult #(.A_W(A_W), .B_W(B_W)) dut (.clk(clk), .ce(ce), .a_re(ar), .a_im(ai),
                                            .b_re(br), .b_im(bi), .p_re(pr), .p_im(pi));

  longint exp_re[$], exp_im[$];
  longint unsigned rs;
  int errors = 0, checks = 0;

  function automatic longint corner(int sel, int w);
    case (sel)
      0: return -(longint'(1) << (w - 1));
      1: return (longint'(1) << (w - 1)) - 1;
      2: return 0;
      3: return -1;
      default: return 1;
    endcase
  endfunction

  initial begin
    longint a_r, a_i, b_r, b_i;
    rs = tb_pkg::rng_seed(11, 0);
    for (int it = 0; it < 20000; it++) begin
      @(negedge clk);
      // check the result of the edge that just passed
      if (exp_re.size() > 3) begin
        void'(exp_re.pop_front());
        void'(exp_im.pop_front());
      end
      if (exp_re.size() == 3) begin
        checks++;
        if (longint'(pr) != exp_re[0] || longint'(pi) != exp_im[0]) begin
          errors++;
          if (errors <= 10)
            $display("FAIL: got (%0d,%0d) exp (%0d,%0d)", pr, pi, exp_re[0], exp_im[0]);
        end
      end
      // next operands
      if (it < 625) begin               // all 5^4 corner combinations
        a_r = corner(it % 5, A_W);         a_i = corner((it / 5) % 5, A_W);
        b_r = corner((it / 25) % 5, B_W);  b_i = corner((it / 125) % 5, B_W);
      end else begin
        a_r = longint'($signed(A_W'(tb_pkg::rng_next(rs))));
        a_i = longint'($signed(A_W'(tb_pkg::rng_next(rs))));
        b_r = longint'($signed(B_W'(tb_pkg::rng_next(rs))));
        b_i = longint'($signed(B_W'(tb_pkg::rng_next(rs))));
      end
      ar = A_W'(a_r); ai = A_W'(a_i); br = B_W'(b_r); bi = B_W'(b_i);
      ce = (it < 625) ? 1'b1 : tb_pkg::rng_chance(rs, 70);
      if (ce) begin
        exp_re.push_back(a_r * b_r - a_i * b_i);
        exp_im.push_back(a_r * b_i + a_i * b_r);
      end
      // when ce is low the queue does not advance: the next check compares
      // the same (held) output with the same expected entry
    end
    $display("tb_complex_mult %s: checks=%0d errors=%0d", errors == 0 ? "PASS" : "FAIL", checks, errors);
    tb_unit_pkg::write_json("tb_complex_mult", checks, errors);
    $finish;
  end
endmodule : tb_complex_mult
