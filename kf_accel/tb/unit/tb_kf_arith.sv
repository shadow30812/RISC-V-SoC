// tb_kf_arith.sv -- kf_accel Phase 3: rtl/kf_arith.sv against the Python model.
//
// Replays build/vectors/wb_W<W>.txt through kf_writeback (combinational: one
// vector per cycle) and build/vectors/rc_W<W>.txt through kf_recip (one
// division at a time; the bench also checks that each takes W + G + 2 cycles: one to load, W + G + 1 quotient steps).
// The vectors come from python/kf_fixed.py's own functions
// (python/gen_arith_vectors.py), so a pass means the RTL computes exactly what
// the numerics study computed.  Plusargs: +wb=<file> +rc=<file>
`default_nettype none

module tb_kf_arith #(parameter int W = 18);
  localparam int WACC = 2 * W + 4, G = 2;
  logic clk = 1'b0;
  always #5 clk = ~clk;
  logic rst_n = 1'b0;

  logic signed [WACC-1:0] acc;
  logic signed [7:0]      sh;
  logic                   trunc, sticky_in, sat;
  logic signed [W-1:0]    v;
  kf_writeback #(.W(W)) u_wb (.acc(acc), .sh(sh), .trunc(trunc), .sticky(sticky_in), .v(v), .sat(sat));

  logic                   start, busy, done, rsticky, bad;
  logic signed [W-1:0]    s;
  logic [W+G:0]           q;
  logic [$clog2(W)-1:0]   c;
  kf_recip #(.W(W), .G(G)) u_rc (.clk(clk), .rst_n(rst_n), .start(start), .s(s), .busy(busy), .done(done),
                                 .q(q), .sticky(rsticky), .c(c), .bad(bad));

  int errors, n_wb, n_rc;
  string fwb, frc;
  initial begin
    int fd, r;
    logic [WACC-1:0] a_u;
    logic [7:0] sh_u;
    int t, st, sat_e;
    logic [W-1:0] v_e;
    logic [W+G:0] q_e;
    int stk_e, c_e, bad_e;
    logic [W-1:0] s_u;
    if (!$value$plusargs("wb=%s", fwb)) fwb = $sformatf("build/vectors/wb_W%0d.txt", W);
    if (!$value$plusargs("rc=%s", frc)) frc = $sformatf("build/vectors/rc_W%0d.txt", W);
    start = 1'b0; s = '0; acc = '0; sh = '0; trunc = 0; sticky_in = 0;
    repeat (3) @(negedge clk);
    rst_n = 1'b1;
    fd = $fopen(fwb, "r");
    if (fd == 0) begin $display("[FAIL] cannot open %s", fwb); $finish; end
    while (!$feof(fd)) begin
      r = $fscanf(fd, "%h %h %d %d %h %d\n", a_u, sh_u, t, st, v_e, sat_e);
      if (r != 6) break;
      acc = a_u; sh = sh_u; trunc = t[0]; sticky_in = st[0];
      #1;
      n_wb++;
      if (v !== v_e || sat !== sat_e[0]) begin
        errors++;
        if (errors <= 10) $display("[FAIL] writeback acc %h sh %0d trunc %0d sticky %0d: v %h sat %0d, model %h %0d",
                                   a_u, sh, t, st, v, sat, v_e, sat_e);
      end
    end
    $fclose(fd);
    fd = $fopen(frc, "r");
    if (fd == 0) begin $display("[FAIL] cannot open %s", frc); $finish; end
    while (!$feof(fd)) begin
      int cyc;
      r = $fscanf(fd, "%h %h %d %d %d\n", s_u, q_e, stk_e, c_e, bad_e);
      if (r != 5) break;
      @(negedge clk);
      s = s_u; start = 1'b1;
      @(negedge clk);
      start = 1'b0;
      cyc = 1;
      while (!done) begin @(negedge clk); cyc++; end
      n_rc++;
      if (q !== q_e || rsticky !== stk_e[0] || c !== c_e[$clog2(W)-1:0] || bad !== bad_e[0] || cyc != W + G + 2) begin
        errors++;
        if (errors <= 10) $display("[FAIL] recip s %h: q %h sticky %0d c %0d bad %0d (%0d cycles), model %h %0d %0d %0d",
                                   s_u, q, rsticky, c, bad, cyc, q_e, stk_e, c_e, bad_e);
      end
    end
    $display("STATS w=%0d writeback=%0d recip=%0d check_failures=%0d", W, n_wb, n_rc, errors);
    if (errors == 0 && n_wb > 0 && n_rc > 0) $display("RESULT: PASS");
    else $display("RESULT: FAIL (%0d check failures)", errors);
    $finish;
  end
endmodule

`default_nettype wire
