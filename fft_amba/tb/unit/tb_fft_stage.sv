// tb_fft_stage.sv -- unit test of one SDF stage in isolation.
//
// Stimulus: random samples inside the guard-bit disk |z| < 2^(IN_W-2)
// (the range the core guarantees at every stage input), random bubbles
// (in_valid = 0) and random stalls (adv = 0).  After the last block the
// stage gets only bubbles and must flush every pending difference.
//
// Reference (written from the stage's mathematical definition): for each
// block of 2D valid samples, D sums round(a+b, SCALE) followed by D
// differences round((a-b) * W_(2D)^n, TW-1+SCALE) (n = 0 bypasses the
// multiplier).  Twiddles are recomputed here with $cos/$sin and the
// documented quantisation, independently of fft_twiddle_pkg.
//
// Also measured: slot latency from the first sample of an isolated block
// to the first output (expected D + 3 enabled edges; see docs).

module tb_fft_stage;
  import fixed_point_pkg::*;
  parameter int FFT_LOG2    = 6;
  parameter int STAGE_INDEX = 0;
  parameter int IN_W        = 17;
  parameter int SCALE       = 0;
  parameter int TW_W        = 16;
  parameter int ROUND_MODE  = 2;
  parameter int BLOCKS      = 200;
  localparam int LOG2_D = FFT_LOG2 - 1 - STAGE_INDEX;
  localparam int D      = 1 << LOG2_D;
  localparam int OUT_W  = IN_W + 1 - SCALE;

  logic clk = 0;
  always #5 clk = ~clk;
  logic rst_n = 0, adv = 0, in_valid = 0;
  logic signed [IN_W-1:0]  in_re = 0, in_im = 0;
  logic                    out_valid;
  logic signed [OUT_W-1:0] out_re, out_im;

  fft_stage #(.FFT_LOG2(FFT_LOG2), .STAGE_INDEX(STAGE_INDEX), .IN_W(IN_W), .SCALE(SCALE),
              .TW_W(TW_W), .ROUND_MODE(ROUND_MODE)) dut (
    .clk(clk), .rst_n(rst_n), .clr(1'b0), .adv(adv), .in_valid(in_valid),
    .in_re(in_re), .in_im(in_im), .out_valid(out_valid), .out_re(out_re), .out_im(out_im));

  bind fft_stage fft_stage_sva #(.LOG2_D(LOG2_D)) u_sva (
    .clk(clk), .rst_n(rst_n), .clr(clr), .adv(adv), .in_valid(in_valid),
    .out_valid(out_valid), .in_pos(in_pos), .out_pos(out_pos), .dbg_ovf(dbg_ovf));

  longint exp_re[$], exp_im[$];
  longint blk_re[$], blk_im[$];
  longint unsigned rs;
  int errors = 0, checks = 0, latency = -1;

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

  function automatic longint twq(real v);
    longint q, lim;
    lim = longint'(1) << (TW_W - 1);
    q = longint'($floor(v * real'(lim) + 0.5));
    if (q > lim - 1) q = lim - 1;
    if (q < -lim) q = -lim;
    return q;
  endfunction

  // expected outputs of one complete block
  function automatic void model_block();
    for (int n = 0; n < D; n++) begin
      exp_re.push_back(ref_round(blk_re[n] + blk_re[n + D], SCALE, ROUND_MODE));
      exp_im.push_back(ref_round(blk_im[n] + blk_im[n + D], SCALE, ROUND_MODE));
    end
    for (int n = 0; n < D; n++) begin
      longint dr, di, wr, wi;
      real ang;
      dr = blk_re[n] - blk_re[n + D];
      di = blk_im[n] - blk_im[n + D];
      if (n == 0) begin
        exp_re.push_back(ref_round(dr, SCALE, ROUND_MODE));
        exp_im.push_back(ref_round(di, SCALE, ROUND_MODE));
      end else begin
        ang = 2.0 * 3.14159265358979323846 * real'(n) / real'(2 * D);
        wr = twq($cos(ang));
        wi = twq(-$sin(ang));
        exp_re.push_back(ref_round(dr * wr - di * wi, TW_W - 1 + SCALE, ROUND_MODE));
        exp_im.push_back(ref_round(dr * wi + di * wr, TW_W - 1 + SCALE, ROUND_MODE));
      end
    end
    blk_re.delete();
    blk_im.delete();
  endfunction

  // output checker: observed valid tokens are queued and compared in order
  // as soon as the matching expectation exists (sums leave the stage before
  // their block is complete, so expectations can lag observations)
  longint obs_re[$], obs_im[$];
  always @(negedge clk) begin
    if (rst_n && adv && out_valid) begin
      obs_re.push_back(longint'(out_re));
      obs_im.push_back(longint'(out_im));
    end
    while (obs_re.size() > 0 && exp_re.size() > 0) begin
      longint orr, oi, er, ei;
      orr = obs_re.pop_front(); oi = obs_im.pop_front();
      er = exp_re.pop_front();  ei = exp_im.pop_front();
      checks++;
      if (orr != er || oi != ei) begin
        errors++;
        if (errors <= 10) $display("FAIL: got (%0d,%0d) exp (%0d,%0d)", orr, oi, er, ei);
      end
    end
  end

  task automatic drive_sample(longint r, longint i, int p_valid, int p_adv);
    // present the sample until it is consumed (adv high), with stalls
    @(negedge clk);
    while (!tb_pkg::rng_chance(rs, p_valid)) begin
      in_valid = 0;
      adv = tb_pkg::rng_chance(rs, p_adv);
      @(negedge clk);
    end
    in_valid = 1; in_re = IN_W'(r); in_im = IN_W'(i);
    adv = tb_pkg::rng_chance(rs, p_adv);
    while (!adv) begin
      @(negedge clk);
      adv = tb_pkg::rng_chance(rs, p_adv);
    end
    blk_re.push_back(r);
    blk_im.push_back(i);
    if (blk_re.size() == 2 * D) model_block();
  endtask

  initial begin
    longint lim;
    int p_valid, p_adv, slot_first, slot;
    rs = tb_pkg::rng_seed(17 + STAGE_INDEX, IN_W);
    lim = (longint'(1) << (IN_W - 2));
    repeat (4) @(negedge clk);
    rst_n = 1;
    // ---- phase 1: latency of an isolated block, continuous slots ----
    slot = 0; slot_first = -1;
    for (int k = 0; k < 2 * D + 8; k++) begin
      @(negedge clk);
      adv = 1;
      in_valid = (k < 2 * D);
      in_re = IN_W'(k + 1); in_im = IN_W'(-k);
      if (k < 2 * D) begin
        blk_re.push_back(k + 1); blk_im.push_back(-k);
        if (blk_re.size() == 2 * D) model_block();
      end
      if (out_valid && latency < 0) latency = k - 1;   // edges after the first sample's edge
    end
    // ---- phase 2: random stream with bubbles and stalls ----
    for (int b = 0; b < BLOCKS; b++) begin
      p_valid = (b % 4 == 0) ? 100 : int'(tb_pkg::rng_range(rs, 30, 100));
      p_adv   = (b % 4 == 0) ? 100 : int'(tb_pkg::rng_range(rs, 30, 100));
      for (int n = 0; n < 2 * D; n++) begin
        longint r, i;
        // uniform inside the square inscribed in the disk |z| < 2^(IN_W-2),
        // plus occasional extreme points on the disk boundary
        if (tb_pkg::rng_chance(rs, 3)) begin
          r = (n % 2) ? lim * 7 / 10 : -(lim * 7 / 10);
          i = (n % 3) ? -(lim * 7 / 10) : lim * 7 / 10;
        end else begin
          r = longint'(tb_pkg::rng_range(rs, 0, 2 * lim * 7 / 10)) - lim * 7 / 10;
          i = longint'(tb_pkg::rng_range(rs, 0, 2 * lim * 7 / 10)) - lim * 7 / 10;
        end
        drive_sample(r, i, p_valid, p_adv);
      end
    end
    // ---- flush: bubbles only ----
    @(negedge clk);
    in_valid = 0;
    for (int k = 0; k < 4 * D + 20; k++) begin
      adv = tb_pkg::rng_chance(rs, 60);
      @(negedge clk);
    end
    if (exp_re.size() != 0 || obs_re.size() != 0) begin
      errors++;
      $display("FAIL: %0d expected outputs never appeared (no drain), %0d unexpected",
               exp_re.size(), obs_re.size());
    end
    if (latency != D + 3) begin
      errors++;
      $display("FAIL: isolated-block latency %0d, expected D+3 = %0d", latency, D + 3);
    end
    $display("tb_fft_stage(L=%0d s=%0d D=%0d IN_W=%0d SCALE=%0d) %s: checks=%0d errors=%0d latency=%0d",
             FFT_LOG2, STAGE_INDEX, D, IN_W, SCALE, (errors == 0 && sva_pkg::fail_count == 0) ? "PASS" : "FAIL",
             checks, errors, latency);
    tb_unit_pkg::write_json("tb_fft_stage", checks, errors, $sformatf("\"latency_slots\": %0d, \"D\": %0d", latency, D));
    $finish;
  end
endmodule : tb_fft_stage
