// tb_gray_exhaustive.sv -- exhaustive check of rtl/gray_pkg.sv (simulation only)
//
// For every pointer width W in [1, MAX_TEST_W] and every value v in [0, 2^W):
//   1. bin2gray(v) matches an independent bit-by-bit definition
//        G[i] = B[i] ^ B[i+1] (i < W-1),  G[W-1] = B[W-1]
//   2. gray2bin(bin2gray(v)) == v                      (round trip)
//   3. bin2gray is a bijection on [0, 2^W)             (every code hit once)
//   4. Hamming distance between the codes of v and v+1 (mod 2^W) is exactly 1,
//      including the wrap-around transition 2^W - 1 -> 0
// Prints a JSON summary (+JSON=<path>, default gray.json). Runs under Icarus
// Verilog (-g2012) and Verilator.

`default_nettype none

module tb_gray_exhaustive;
  localparam int unsigned MAX_TEST_W = 16;

  longint unsigned values_tested, conv_errors, roundtrip_errors, bijection_errors;
  longint unsigned transitions_tested, transitions_one_bit, transition_violations;
  string json_path;

  // Independent definition (does not call the package)
  function automatic logic [31:0] ref_gray(input logic [31:0] b, input int unsigned w);
    logic [31:0] g;
    g = '0;
    for (int unsigned i = 0; i < w; i++) g[i] = (i == w - 1) ? b[i] : (b[i] ^ b[i+1]);
    return g;
  endfunction

  function automatic int unsigned popcount(input logic [31:0] x);
    int unsigned n;
    n = 0;
    for (int unsigned i = 0; i < 32; i++) n += x[i];
    return n;
  endfunction

  bit seen[];

  initial begin
    int fd;
    values_tested = 0;
    conv_errors = 0;
    roundtrip_errors = 0;
    bijection_errors = 0;
    transitions_tested = 0;
    transitions_one_bit = 0;
    transition_violations = 0;
    if (!$value$plusargs("JSON=%s", json_path)) json_path = "gray.json";

    for (int unsigned w = 1; w <= MAX_TEST_W; w++) begin
      longint unsigned n;
      logic [31:0] mask;
      n    = 64'd1 << w;
      mask = (w == 32) ? '1 : ((32'd1 << w) - 1);
      seen = new[n];
      foreach (seen[i]) seen[i] = 0;
      for (longint unsigned v = 0; v < n; v++) begin
        logic [31:0] b, g, g_next, b_back;
        b      = 32'(v);
        g      = gray_pkg::bin2gray(b) & mask;
        g_next = gray_pkg::bin2gray((b + 32'd1) & mask) & mask;
        b_back = gray_pkg::gray2bin(g) & mask;
        values_tested++;
        if (g !== ref_gray(b, w)) conv_errors++;
        if (b_back !== b) roundtrip_errors++;
        if (seen[g]) bijection_errors++;
        seen[g] = 1;
        transitions_tested++;
        if (popcount(g ^ g_next) == 1) transitions_one_bit++;
        else transition_violations++;
      end
    end

    fd = $fopen(json_path, "w");
    $fwrite(fd, "{\n \"schema\": \"rtl-regression-v1\",\n \"project\": \"async_fifo\",\n");
    $fwrite(fd, " \"bench\": \"tb_gray_exhaustive\",\n \"test\": \"gray_exhaustive\",\n \"seed\": 0,\n");
    $fwrite(fd, " \"config\": {\"min_width\": 1, \"max_width\": %0d},\n", MAX_TEST_W);
    $fwrite(fd, " \"counts\": {\"values_tested\": %0d, \"conversion_errors\": %0d, ", values_tested,
            conv_errors);
    $fwrite(fd, "\"roundtrip_errors\": %0d, \"bijection_errors\": %0d, ", roundtrip_errors,
            bijection_errors);
    $fwrite(fd, "\"transitions_tested\": %0d, \"transitions_expected_one_bit\": %0d, ",
            transitions_tested, transitions_tested);
    $fwrite(fd, "\"transitions_one_bit\": %0d, \"transition_violations\": %0d},\n",
            transitions_one_bit, transition_violations);
    $fwrite(fd, " \"result\": \"%s\"\n}\n",
            (conv_errors + roundtrip_errors + bijection_errors + transition_violations == 0) ?
            "PASS" : "FAIL");
    $fclose(fd);
    $display("gray exhaustive: %0d values, %0d transitions (%0d one-bit, %0d violations), errors %0d/%0d/%0d",
             values_tested, transitions_tested, transitions_one_bit, transition_violations,
             conv_errors, roundtrip_errors, bijection_errors);
    $finish;
  end
endmodule

`default_nettype wire
