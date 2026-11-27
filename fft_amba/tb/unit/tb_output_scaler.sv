// tb_output_scaler.sv -- unit test of the run-time output scaler.
//
// Frames of FRAME_LEN random W_INT-bit samples (uniform, plus full-scale
// extremes so saturation happens) go through with a random shift per frame
// (every value 0..S_MAX is used) and random valid/ready.  Each output must
// equal sat_OUT(round(x / 2^s)) (reference: real arithmetic), and each
// frame's sat_count / peak_exp must match the reference statistics.

module tb_output_scaler;
  import fixed_point_pkg::*;
  parameter int W_INT = 20;
  parameter int OUT_W = 16;
  parameter int ROUND_MODE = 2;
  parameter int FRAME_LEN = 37;
  parameter int FRAMES = 400;
  localparam int S_MAX = W_INT - OUT_W;
  localparam int S_W   = (S_MAX > 0) ? $clog2(S_MAX + 1) : 1;
  localparam int PK_W  = $clog2(W_INT);

  logic clk = 0;
  always #5 clk = ~clk;
  logic rst_n = 0, in_valid = 0, in_last = 0, out_ready = 0;
  logic in_ready, out_valid, out_last, stat_valid, sat_any;
  logic signed [W_INT-1:0] in_re = 0, in_im = 0;
  logic signed [OUT_W-1:0] out_re, out_im;
  logic [S_W-1:0] shift = 0;
  logic [$clog2(2 * 4096 + 1)-1:0] stat_sat;
  logic [PK_W-1:0] stat_peak;

  output_scaler #(.W_INT(W_INT), .OUT_W(OUT_W), .ROUND_MODE(ROUND_MODE)) dut (
    .clk(clk), .rst_n(rst_n), .clr(1'b0), .in_valid(in_valid), .in_ready(in_ready),
    .in_re(in_re), .in_im(in_im), .in_last(in_last), .shift(shift),
    .out_valid(out_valid), .out_ready(out_ready), .out_re(out_re), .out_im(out_im),
    .out_last(out_last), .stat_valid(stat_valid), .stat_sat_count(stat_sat),
    .stat_peak_exp(stat_peak), .sat_any(sat_any));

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
      default: begin
        if (q >= 0) return longint'($floor(q + 0.5));
        return -longint'($floor(-q + 0.5));
      end
    endcase
  endfunction

  function automatic longint sat(longint v, output bit s);
    longint hi, lo;
    hi = (longint'(1) << (OUT_W - 1)) - 1;
    lo = -(longint'(1) << (OUT_W - 1));
    s = (v > hi) || (v < lo);
    return (v > hi) ? hi : (v < lo) ? lo : v;
  endfunction

  function automatic int magbits(longint v);
    longint u;
    int b = 0;
    u = (v < 0) ? -v - 1 : v;
    while (u != 0) begin b++; u >>= 1; end
    return b;
  endfunction

  longint exp_re[$], exp_im[$];
  bit     exp_last[$];
  int     exp_sat[$], exp_peak[$];
  int errors = 0, checks = 0, stat_checks = 0;
  longint unsigned rs;

  always @(negedge clk) begin
    #2;
    if (rst_n && out_valid && out_ready) begin
      checks++;
      if (longint'(out_re) != exp_re[0] || longint'(out_im) != exp_im[0] || out_last != exp_last[0]) begin
        errors++;
        if (errors <= 10) $display("FAIL got %0d,%0d,%0b exp %0d,%0d,%0b", out_re, out_im, out_last, exp_re[0], exp_im[0], exp_last[0]);
      end
      void'(exp_re.pop_front()); void'(exp_im.pop_front()); void'(exp_last.pop_front());
    end
    if (rst_n && stat_valid) begin
      stat_checks++;
      if (int'(stat_sat) != exp_sat[0] || int'(stat_peak) != exp_peak[0]) begin
        errors++;
        if (errors <= 10) $display("FAIL stats sat %0d/%0d peak %0d/%0d", stat_sat, exp_sat[0], stat_peak, exp_peak[0]);
      end
      void'(exp_sat.pop_front()); void'(exp_peak.pop_front());
    end
  end

  initial begin
    longint lim;
    rs = tb_pkg::rng_seed(29, W_INT);
    lim = longint'(1) << (W_INT - 1);
    repeat (3) @(negedge clk);
    rst_n = 1;
    for (int f = 0; f < FRAMES; f++) begin
      int s, nsat, pk;
      s = (f <= S_MAX) ? f : int'(tb_pkg::rng_range(rs, 0, S_MAX));
      nsat = 0; pk = 0;
      for (int k = 0; k < FRAME_LEN; k++) begin
        longint r, i, yr, yi;
        bit sr, si;
        int mode_amp;
        mode_amp = int'(tb_pkg::rng_range(rs, 0, 9));
        if (mode_amp == 0) begin r = lim - 1; i = -lim; end
        else begin
          // random magnitude class so every PEAK_EXP value occurs
          int b;
          b = int'(tb_pkg::rng_range(rs, 1, W_INT - 1));
          r = longint'(tb_pkg::rng_range(rs, 0, (1 << b) - 1)) - ((longint'(1) << b) >> 1);
          i = longint'(tb_pkg::rng_range(rs, 0, (1 << b) - 1)) - ((longint'(1) << b) >> 1);
        end
        yr = sat(ref_round(r, s, ROUND_MODE), sr);
        yi = sat(ref_round(i, s, ROUND_MODE), si);
        exp_re.push_back(yr); exp_im.push_back(yi); exp_last.push_back(k == FRAME_LEN - 1);
        nsat += int'(sr) + int'(si);
        if (magbits(r) > pk) pk = magbits(r);
        if (magbits(i) > pk) pk = magbits(i);
        // drive (hold until accepted), random output backpressure
        @(negedge clk);
        while (!tb_pkg::rng_chance(rs, 75)) begin
          in_valid = 0; out_ready = tb_pkg::rng_chance(rs, 60);
          @(negedge clk);
        end
        in_valid = 1; in_re = W_INT'(r); in_im = W_INT'(i); in_last = (k == FRAME_LEN - 1);
        shift = S_W'(s);
        out_ready = tb_pkg::rng_chance(rs, 60);
        #1;
        while (!in_ready) begin
          @(negedge clk);
          out_ready = tb_pkg::rng_chance(rs, 60);
          #1;
        end
      end
      exp_sat.push_back(nsat); exp_peak.push_back(pk);
    end
    @(negedge clk);
    in_valid = 0; out_ready = 1;
    repeat (20) @(negedge clk);
    if (exp_re.size() != 0 || exp_sat.size() != 0) begin
      errors++;
      $display("FAIL: %0d outputs / %0d stats missing", exp_re.size(), exp_sat.size());
    end
    $display("tb_output_scaler(W_INT=%0d) %s: checks=%0d stat_checks=%0d errors=%0d", W_INT,
             errors == 0 ? "PASS" : "FAIL", checks, stat_checks, errors);
    tb_unit_pkg::write_json("tb_output_scaler", checks + stat_checks, errors);
    $finish;
  end
endmodule : tb_output_scaler
