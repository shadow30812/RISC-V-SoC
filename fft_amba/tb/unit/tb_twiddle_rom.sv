// tb_twiddle_rom.sv -- unit test of twiddle_rom for every stage span.
//
// For SPAN_LOG2 = 2 .. 10 (stage butterfly spans 4 .. 1024) every address
// is read and compared with the table written directly by the Python
// generator (python/generate_twiddles.py --hexdir), which checks the ROM's
// decimation/addressing and the generated package together.
// +hexdir=<dir> points at the tables; TW_W selects the width.

module tb_twiddle_rom;
  parameter int TW_W = 16;
  logic clk = 0;
  always #5 clk = ~clk;

  string hexdir;
  int errors = 0, checks = 0;

  for (genvar L = 2; L <= 10; L++) begin : g_span
    localparam int D = 1 << (L - 1);
    logic [L-2:0]           addr = '0;
    logic signed [TW_W-1:0] wr, wi;
    logic [2*TW_W-1:0]      tbl [D];
    twiddle_rom #(.SPAN_LOG2(L), .TW_W(TW_W)) u (.clk(clk), .addr(addr), .w_re(wr), .w_im(wi));

    initial begin
      @(posedge clk);                          // hexdir set at time 0
      $readmemh($sformatf("%s/tw_span%0d_t%0d.hex", hexdir, L, TW_W), tbl);
      for (int a = 0; a < D; a++) begin
        @(negedge clk);
        addr = (L-1)'(a);
        @(negedge clk);                        // one cycle read latency
        checks++;
        if ({wi, wr} !== tbl[a]) begin
          errors++;
          if (errors <= 10) $display("FAIL span=%0d addr=%0d got %h exp %h", L, a, {wi, wr}, tbl[a]);
        end
      end
    end
  end

  initial begin
    if (!$value$plusargs("hexdir=%s", hexdir)) $fatal(1, "+hexdir required");
    repeat (2 * 1024 + 50) @(posedge clk);
    $display("tb_twiddle_rom %s: checks=%0d errors=%0d", errors == 0 ? "PASS" : "FAIL", checks, errors);
    tb_unit_pkg::write_json("tb_twiddle_rom", checks, errors);
    $finish;
  end
endmodule : tb_twiddle_rom
