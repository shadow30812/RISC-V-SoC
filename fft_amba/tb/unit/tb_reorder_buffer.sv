// tb_reorder_buffer.sv -- unit test of the bit-reversal reorder buffer.
//
// Frame f, arrival slot i carries the tag {f, i}.  Natural order means
// output step m of frame f must carry {f, bitrev(m)}, with out_last on
// m = N-1.  Phase 1 streams with in_valid and out_ready held high and
// measures the steady-state rate (no stall may occur once the buffer is
// primed); phase 2 uses random valid/ready.

module tb_reorder_buffer;
  parameter int LOG2_N = 6;
  parameter int FRAMES = 60;
  localparam int N = 1 << LOG2_N;
  localparam int W = 24;

  logic clk = 0;
  always #5 clk = ~clk;
  logic rst_n = 0, in_valid = 0, out_ready = 0;
  logic in_ready, out_valid, out_last;
  logic [W-1:0] in_data = 0, out_data;

  reorder_buffer #(.LOG2_N(LOG2_N), .W(W)) dut (
    .clk(clk), .rst_n(rst_n), .clr(1'b0), .in_valid(in_valid), .in_ready(in_ready),
    .in_data(in_data), .out_valid(out_valid), .out_ready(out_ready), .out_data(out_data),
    .out_last(out_last));

  function automatic int bitrev(int v);
    int r = 0;
    for (int i = 0; i < LOG2_N; i++) r |= ((v >> i) & 1) << (LOG2_N - 1 - i);
    return r;
  endfunction

  int errors = 0, checks = 0, out_f = 0, out_m = 0;
  longint unsigned rs, cyc = 0, in_stall = 0, out_gap = 0, steady_from = 0;
  int phase = 1;
  bit in_ready_q = 1'b1;

  always @(posedge clk) cyc <= cyc + 1;

  // checker
  always @(negedge clk) begin
    #2;
    if (rst_n && out_valid && out_ready) begin
      int exp_tag;
      exp_tag = (out_f << LOG2_N) | bitrev(out_m);
      checks++;
      if (int'(out_data) != exp_tag || out_last != (out_m == N - 1)) begin
        errors++;
        if (errors <= 10) $display("FAIL f=%0d m=%0d got %h last=%0b exp %h", out_f, out_m, out_data, out_last, exp_tag);
      end
      out_m++;
      if (out_m == N) begin out_m = 0; out_f++; end
    end
  end

  initial begin
    int f, i;
    rs = tb_pkg::rng_seed(23, LOG2_N);
    repeat (3) @(negedge clk);
    rst_n = 1;
    f = 0; i = 0;
    // phase 1: continuous flow
    out_ready = 1;
    while (f < FRAMES / 2) begin
      @(negedge clk);
      in_valid = 1;
      in_data = W'((f << LOG2_N) | i);
      #1;
      if (f >= 2) begin                  // steady state after two frames
        if (!in_ready) in_stall++;
        if (!out_valid) out_gap++;
      end
      if (in_ready) begin
        i++;
        if (i == N) begin i = 0; f++; end
      end
    end
    // phase 2: random valid/ready
    phase = 2;
    while (f < FRAMES) begin
      @(negedge clk);
      out_ready = tb_pkg::rng_chance(rs, 60);
      if (!in_valid || in_ready_q) begin
        in_valid = tb_pkg::rng_chance(rs, 70);
        in_data = W'((f << LOG2_N) | i);
      end
      #1;
      in_ready_q = in_valid && in_ready;
      if (in_ready_q) begin
        i++;
        if (i == N) begin i = 0; f++; end
      end
    end
    @(negedge clk);
    in_valid = 0;
    out_ready = 1;
    repeat (3 * N) @(negedge clk);
    if (out_f != FRAMES) begin
      errors++;
      $display("FAIL: %0d of %0d frames came out", out_f, FRAMES);
    end
    if (in_stall != 0 || out_gap != 0) begin
      errors++;
      $display("FAIL: steady-state stalls: in_ready low %0d cycles, out gaps %0d", in_stall, out_gap);
    end
    $display("tb_reorder_buffer(N=%0d) %s: checks=%0d errors=%0d steady_in_stalls=%0d steady_out_gaps=%0d",
             N, errors == 0 ? "PASS" : "FAIL", checks, errors, in_stall, out_gap);
    tb_unit_pkg::write_json("tb_reorder_buffer", checks, errors,
      $sformatf("\"steady_in_stalls\": %0d, \"steady_out_gaps\": %0d", in_stall, out_gap));
    $finish;
  end
endmodule : tb_reorder_buffer
