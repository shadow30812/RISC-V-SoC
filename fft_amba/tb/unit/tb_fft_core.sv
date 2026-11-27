// tb_fft_core.sv -- unit test of the composed SDF core (all stages).
//
// Frames from a Python vector set (stim.hex, error-free framing) are fed as
// tokens with random bubbles and random stalls of the slot enable; every
// valid output token is compared bit-exactly with the model's full-width
// output in bit-reversed slot order (exp_core.hex).  Bubbles after the
// last frame must drain everything.
//
// Latency: the first frame is sent with adv and in_valid held high; its
// first output must become valid exactly N - 2 + 4*LOG2_N enabled edges
// after the edge that consumed its first sample (sum of the stage delays D
// plus 4 registers per stage, minus the shared hand-over edge counting; see
// docs/architecture.md).

module tb_fft_core;
  parameter int LOG2_N = 6, W_IN = 16, W_INT = 20, TW_W = 16, ROUND_MODE = 2, SCHEDULE = 0;
  localparam int N = 1 << LOG2_N;
  localparam int CW = 2 * W_INT;

  logic clk = 0;
  always #5 clk = ~clk;
  logic rst_n = 0, adv = 0, in_valid = 0;
  logic signed [W_IN-1:0]  in_re = 0, in_im = 0;
  logic                    out_valid;
  logic signed [W_INT-1:0] out_re, out_im;

  fft_core #(.FFT_LOG2(LOG2_N), .W_IN(W_IN), .W_INT(W_INT), .TW_W(TW_W),
             .ROUND_MODE(ROUND_MODE), .SCHEDULE(SCHEDULE)) dut (
    .clk(clk), .rst_n(rst_n), .clr(1'b0), .adv(adv), .in_valid(in_valid),
    .in_re(in_re), .in_im(in_im), .out_valid(out_valid), .out_re(out_re), .out_im(out_im));

  bind fft_stage fft_stage_sva #(.LOG2_D(LOG2_D)) u_sva (
    .clk(clk), .rst_n(rst_n), .clr(clr), .adv(adv), .in_valid(in_valid),
    .out_valid(out_valid), .in_pos(in_pos), .out_pos(out_pos), .dbg_ovf(dbg_ovf));

  frame_generator gen ();
  logic [CW-1:0] exp_core [1 << 20];
  int errors = 0, checks = 0, oidx = 0, latency = -1;
  longint unsigned rs;

  always @(negedge clk) begin
    if (rst_n && adv && out_valid) begin
      checks++;
      if ({out_im, out_re} !== exp_core[oidx]) begin
        errors++;
        if (errors <= 10) $display("FAIL slot %0d: got %h exp %h", oidx, {out_im, out_re}, exp_core[oidx]);
      end
      oidx++;
    end
  end

  initial begin
    int k, f;
    rs = tb_pkg::rng_seed(41, LOG2_N);
    if (!gen.load()) $fatal(1, "vectors");
    $readmemh({gen.vec, "/exp_core.hex"}, exp_core, 0, gen.n_exp - 1);
    repeat (3) @(negedge clk);
    rst_n = 1;
    // frame 0: continuous slots, measure latency
    for (int i = 0; i < N + 4 * LOG2_N + 8; i++) begin
      @(negedge clk);
      if (out_valid && latency < 0) latency = i - 1;
      adv = 1;
      in_valid = (i < N);
      if (i < N) begin in_re = gen.stim[i][15:0]; in_im = gen.stim[i][31:16]; end
    end
    // remaining frames: random bubbles and stalls
    k = N;
    while (k < gen.n_stim) begin
      @(negedge clk);
      adv = tb_pkg::rng_chance(rs, 70);
      in_valid = tb_pkg::rng_chance(rs, 70);
      in_re = gen.stim[k][15:0]; in_im = gen.stim[k][31:16];
      if (adv && in_valid) k++;
    end
    @(negedge clk);
    in_valid = 0;
    for (int i = 0; i < 4 * N + 8 * LOG2_N; i++) begin
      @(negedge clk);
      adv = tb_pkg::rng_chance(rs, 80);
    end
    if (oidx != gen.n_exp) begin
      errors++;
      $display("FAIL: %0d of %0d outputs drained", oidx, gen.n_exp);
    end
    if (latency != N - 2 + 4 * LOG2_N) begin
      errors++;
      $display("FAIL: latency %0d expected %0d", latency, N - 2 + 4 * LOG2_N);
    end
    $display("tb_fft_core(N=%0d W_INT=%0d SCHED=%0d) %s: checks=%0d errors=%0d latency=%0d", N, W_INT, SCHEDULE,
             (errors == 0 && sva_pkg::fail_count == 0) ? "PASS" : "FAIL", checks, errors, latency);
    tb_unit_pkg::write_json("tb_fft_core", checks, errors, $sformatf("\"latency_slots\": %0d", latency));
    $finish;
  end
endmodule : tb_fft_core
