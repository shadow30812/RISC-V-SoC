// tb_mbist.sv -- detection matrix of the MBIST controller (Project 9, docs/spec.md 6.2)
//
// For each algorithm (MATS+, March C-, March B) and each fault subtype of sram_fault_model.sv, N instances are
// injected at seeded random positions (coupling faults with the aggressor both below and above the victim),
// the controller runs on the solid background, and the bench records whether it failed and whether its first
// failing address is one of the fault's addresses. One line per (algorithm, subtype):
//   MBIST alg=<a> class=<c> sub=<s> injected=<n> detected=<d> addr_ok=<k> cycles=<c>
// A fault-free run of each algorithm must pass (MBIST_CLEAN lines), and in the fault-free runs every RAM-port
// operation (enable, write, address, data) must equal the sequence a reference model in this bench builds from
// the algorithm table on its own (MBIST_SEQ lines): that checks the controller's address order, operation order
// and data backgrounds directly, not only through the faults they detect.
`timescale 1ns/1ps
module tb_mbist;
  localparam int WORDS = 64, DW = 8, AW = 6, N = 50;
  logic clk = 0, rst_n = 0, start = 0;
  logic [1:0] alg, bg_sel;
  logic mem_en, mem_we, busy, done, fail, fail_bg;
  logic [AW-1:0] mem_addr, fail_addr;
  logic [DW-1:0] mem_wdata, mem_rdata;
  logic [2:0] fail_elem;
  logic [31:0] cycles;
  always #5 clk = !clk;

  mbist_ctrl #(.WORDS(WORDS), .DW(DW)) dut (.*);
  sram_fault_model #(.WORDS(WORDS), .DW(DW)) ram (.clk, .en(mem_en), .we(mem_we), .addr(mem_addr), .wdata(mem_wdata),
                                                .rdata(mem_rdata));

  // the RAM-port operations of the current fault-free run, and the reference sequence
  logic rec = 0;
  logic [AW+DW:0] got[$], expq[$];
  always @(posedge clk) if (rec && mem_en) got.push_back({mem_we, mem_addr, mem_wdata});

  function automatic logic [DW-1:0] ref_bg(input logic chk, input int addr);
    logic [DW-1:0] c;
    for (int b = 0; b < DW; b++) c[b] = !b[0];                  // ...0101: bit 0 is 1
    return chk ? (addr % 2 ? ~c : c) : '0;                       // inverted on odd addresses
  endfunction

  task automatic ref_seq(input int a, input logic [1:0] bs);
    march_pkg::alg_t tb_alg;
    int nbg;
    logic chk_list[2];
    tb_alg = march_pkg::algorithm(a);
    expq.delete();
    if (bs == 2'b11) begin nbg = 2; chk_list[0] = 0; chk_list[1] = 1; end
    else begin nbg = 1; chk_list[0] = (bs == 2'b10); end
    for (int g = 0; g < nbg; g++)
      for (int e = 0; e < int'(tb_alg.nel); e++)
        for (int k = 0; k < WORDS; k++) begin
          int ad;
          ad = tb_alg.el[e].down ? WORDS - 1 - k : k;
          for (int o = 0; o < int'(tb_alg.el[e].nops); o++) begin
            march_pkg::op_t op;
            op = tb_alg.el[e].ops[o];
            expq.push_back({op[1], AW'(ad), op[1] ? (ref_bg(chk_list[g], ad) ^ {DW{op[0]}}) : mem_wdata_dc});
          end
        end
  endtask
  logic [DW-1:0] mem_wdata_dc = '0;

  // a fault-free run with the port sequence checked against the reference
  task automatic clean_run(input int a, input logic [1:0] bs, output logic f, output int cyc, output int mism);
    ram.ftype = 0; ram.clear();
    got.delete(); ref_seq(a, bs);
    @(negedge clk); alg = 2'(a); bg_sel = bs; start = 1; rec = 1;
    @(negedge clk); start = 0;
    while (!done) @(negedge clk);
    rec = 0;
    f = fail; cyc = cycles;
    mism = (got.size() == expq.size()) ? 0 : 1 + (got.size() > expq.size() ? got.size() - expq.size()
                                                                            : expq.size() - got.size());
    for (int i = 0; i < got.size() && i < expq.size(); i++)
      // a read's data lines are not driven by the March test: compare enable, write and address only
      if (got[i][AW+DW] ? (got[i] != expq[i]) : (got[i][AW+DW:DW] != expq[i][AW+DW:DW])) mism++;
    $display("MBIST_SEQ alg=%0d bg=%0d ops=%0d expected=%0d mismatches=%0d", a, bs, got.size(), expq.size(), mism);
  endtask

  int unsigned lcg = 32'd7;                 // a fixed-seed generator, so every run injects the same faults
  function automatic int rnd(input int n);
    lcg = lcg * 32'd1664525 + 32'd1013904223;
    return int'((lcg >> 8) % n);
  endfunction

  task automatic run_one(input int a, input int ft, input int aa, input int ab, input int va, input int vb,
                         input logic [1:0] fv, output logic det, output logic aok, output int cyc);
    ram.ftype = ft; ram.a_addr = aa; ram.a_bit = ab; ram.v_addr = va; ram.v_bit = vb; ram.fval = fv;
    ram.clear();
    if (ft == 1) ram.mem[va][vb] = fv[0];
    @(negedge clk); alg = 2'(a); bg_sel = 2'b01; start = 1;
    @(negedge clk); start = 0;
    while (!done) @(negedge clk);
    det = fail;
    aok = fail && (int'(fail_addr) == va || int'(fail_addr) == aa);
    cyc = cycles;
  endtask

  // one subtype: N instances; for coupling faults `order` picks aggressor below (0) or above (1) the victim
  task automatic subtype(input int a, input string cls, input string sub, input int ft, input logic [1:0] fv,
                         input int order);
    int det_n = 0, ok_n = 0, cyc = 0;
    for (int i = 0; i < N; i++) begin
      int va, vb, aa, ab;
      logic det, aok;
      va = rnd(WORDS); vb = rnd(DW); ab = rnd(DW);
      if (order == 0) begin va = 1 + rnd(WORDS - 1); aa = rnd(va); end
      else begin va = rnd(WORDS - 1); aa = va + 1 + rnd(WORDS - 1 - va); end
      if (ft == 3) aa = va;                  // AF-none: one address
      run_one(a, ft, aa, ab, va, vb, fv, det, aok, cyc);
      det_n += det; ok_n += aok;
      cyc = dut.cycles;
    end
    $display("MBIST alg=%0d class=%s sub=%s injected=%0d detected=%0d addr_ok=%0d cycles=%0d",
             a, cls, sub, N, det_n, ok_n, cyc);
  endtask

  initial begin
    logic det, aok;
    int cyc, mism;
    alg = 0; bg_sel = 1;
    repeat (3) @(negedge clk);
    rst_n = 1;
    for (int a = 0; a < 3; a++) begin
      clean_run(a, 2'b01, det, cyc, mism);
      $display("MBIST_CLEAN alg=%0d fail=%0d cycles=%0d", a, det, cyc);
      clean_run(a, 2'b10, det, cyc, mism);               // checkerboard only
      clean_run(a, 2'b11, det, cyc, mism);               // both backgrounds
      $display("MBIST_CLEAN2 alg=%0d fail=%0d cycles=%0d", a, det, cyc);
      subtype(a, "SAF", "sa0", 1, 2'b00, 0);
      subtype(a, "SAF", "sa1", 1, 2'b01, 0);
      subtype(a, "TF", "up", 2, 2'b01, 0);
      subtype(a, "TF", "down", 2, 2'b00, 0);
      subtype(a, "AF", "none", 3, 2'b00, 0);
      subtype(a, "AF", "alias_lo", 4, 2'b00, 0);
      subtype(a, "AF", "alias_hi", 4, 2'b00, 1);
      subtype(a, "AF", "multi_lo", 5, 2'b00, 0);
      subtype(a, "AF", "multi_hi", 5, 2'b00, 1);
      for (int o = 0; o < 2; o++) begin
        string s = o ? "_hi" : "_lo";
        subtype(a, "CFin", {"up", s}, 6, 2'b01, o);
        subtype(a, "CFin", {"down", s}, 6, 2'b00, o);
        subtype(a, "CFid", {"up0", s}, 7, 2'b01, o);
        subtype(a, "CFid", {"up1", s}, 7, 2'b11, o);
        subtype(a, "CFid", {"down0", s}, 7, 2'b00, o);
        subtype(a, "CFid", {"down1", s}, 7, 2'b10, o);
        subtype(a, "CFst", {"a0v0", s}, 8, 2'b00, o);
        subtype(a, "CFst", {"a0v1", s}, 8, 2'b10, o);
        subtype(a, "CFst", {"a1v0", s}, 8, 2'b01, o);
        subtype(a, "CFst", {"a1v1", s}, 8, 2'b11, o);
      end
      subtype(a, "SOF", "open", 9, 2'b00, 0);
    end
    $display("MBIST_END");
    $finish;
  end
endmodule
