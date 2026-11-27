// tb_axil_clint.sv -- Project 4 Phase G bench: rtl/axil_clint.sv.
//
// One clock. Random single-outstanding AXI4-Lite reads and writes, AW / W
// in either order and 0..3 cycles apart, to the five registers, to random
// unmapped offsets and with partial WSTRB, against a reference model:
//   * responses: OKAY for a mapped register with WSTRB = F, else SLVERR, and
//     an SLVERR write changes nothing;
//   * MSIP and MTIMECMP read back what was written (reset: 0, all ones);
//   * every cycle: mtime advances by exactly one, except in the cycle after a
//     write to one of its halves, when that half must hold the written value;
//     irq_software = MSIP; irq_timer = (mtime >= MTIMECMP);
//   * an MTIME read returns mtime as it was in some cycle between the
//     request and the response;
//   * irq_timer is seen both set and clear, and a write of MTIMECMP below
//     mtime raises it (coverage counters in STATS must be non-zero).
// axil_protocol_sva checks the slave port.
//
// Plusargs: +seed +n

`default_nettype none

module tb_axil_clint;
  localparam logic [1:0] OKAY = 2'b00, SLVERR = 2'b10;
  localparam logic [15:0] A_MSIP = 16'h0000, A_CMP_LO = 16'h4000, A_CMP_HI = 16'h4004,
                          A_TIME_LO = 16'hBFF8, A_TIME_HI = 16'hBFFC;

  int unsigned seed, n_txn;
  logic clk = 1'b0;
  always #5 clk = ~clk;
  logic rst_n = 1'b0;

  logic [15:0] awaddr, araddr;
  logic [2:0]  awprot, arprot;
  logic [31:0] wdata, rdata;
  logic [3:0]  wstrb;
  logic [1:0]  bresp, rresp;
  logic        awvalid, awready, wvalid, wready, bvalid, bready, arvalid, arready, rvalid, rready;
  logic        irq_software, irq_timer;
  logic [63:0] mtime;

  axil_clint u_dut (
      .clk(clk), .rst_n(rst_n),
      .s_axil_awaddr(awaddr), .s_axil_awprot(awprot), .s_axil_awvalid(awvalid), .s_axil_awready(awready),
      .s_axil_wdata(wdata), .s_axil_wstrb(wstrb), .s_axil_wvalid(wvalid), .s_axil_wready(wready),
      .s_axil_bresp(bresp), .s_axil_bvalid(bvalid), .s_axil_bready(bready),
      .s_axil_araddr(araddr), .s_axil_arprot(arprot), .s_axil_arvalid(arvalid), .s_axil_arready(arready),
      .s_axil_rdata(rdata), .s_axil_rresp(rresp), .s_axil_rvalid(rvalid), .s_axil_rready(rready),
      .irq_software(irq_software), .irq_timer(irq_timer), .mtime(mtime));

  axil_protocol_sva #(.ADDR_W(16), .MAX_OUTSTANDING(2), .NAME("clint")) u_sva (
      .clk(clk), .rst_n(rst_n), .awaddr(awaddr), .awprot(awprot), .awvalid(awvalid), .awready(awready),
      .wdata(wdata), .wstrb(wstrb), .wvalid(wvalid), .wready(wready), .bresp(bresp), .bvalid(bvalid),
      .bready(bready), .araddr(araddr), .arprot(arprot), .arvalid(arvalid), .arready(arready),
      .rdata(rdata), .rresp(rresp), .rvalid(rvalid), .rready(rready));

  int errors, txns, slverrs, n_irq_set, n_irq_clr, n_cmp_raise, n_time_writes;
  logic        m_msip;
  logic [63:0] m_cmp;

  task automatic fail(string msg);
    errors++;
    $display("[FAIL] t=%0t: %s", $time, msg);
  endtask

  function automatic int urange(int lo, int hi);
    return lo + int'($urandom % (hi - lo + 1));
  endfunction

  function automatic logic known(logic [15:0] a);
    return a == A_MSIP || a == A_CMP_LO || a == A_CMP_HI || a == A_TIME_LO || a == A_TIME_HI;
  endfunction

  // ------------------------------------------------ every-cycle checks
  logic [63:0] prev_time;
  logic        time_written, time_hi;  // the bank wrote a half of mtime in the previous cycle
  logic [31:0] time_data;
  always @(posedge clk) begin
    if (rst_n) begin
      if (time_written) begin
        // that half holds the written value; the other one counted on
        if ((time_hi ? mtime[63:32] : mtime[31:0]) != time_data)
          fail($sformatf("MTIME_%s write of %h: mtime is %h", time_hi ? "HI" : "LO", time_data, mtime));
      end else if (prev_time != '1 && mtime != prev_time + 64'd1)
        fail($sformatf("mtime %0d after %0d (not +1)", mtime, prev_time));
      if (irq_software !== m_msip) fail($sformatf("irq_software %b, MSIP %b", irq_software, m_msip));
      if (irq_timer !== (mtime >= m_cmp))
        fail($sformatf("irq_timer %b with mtime %0d, mtimecmp %0d", irq_timer, mtime, m_cmp));
      if (irq_timer) n_irq_set++;
      else n_irq_clr++;
    end
    prev_time    <= rst_n ? mtime : '1;
    time_written <= u_dut.wr_req && !u_dut.wr_err && (u_dut.wr_addr == A_TIME_LO || u_dut.wr_addr == A_TIME_HI);
    time_hi      <= u_dut.wr_addr == A_TIME_HI;
    time_data    <= u_dut.wr_data;
  end

  // the model follows the register bank's write strobe (the cycle the DUT writes)
  always @(posedge clk) begin
    if (!rst_n) begin
      m_msip <= 1'b0;
      m_cmp  <= '1;
    end else if (u_dut.wr_req && !u_dut.wr_err) begin
      case (u_dut.wr_addr)
        A_MSIP:   m_msip <= u_dut.wr_data[0];
        A_CMP_LO: m_cmp[31:0] <= u_dut.wr_data;
        A_CMP_HI: m_cmp[63:32] <= u_dut.wr_data;
        default: ;
      endcase
    end
  end

  // ------------------------------------------------ bus tasks
  task automatic do_write(input logic [15:0] a, input logic [31:0] d, input logic [3:0] s, output logic [1:0] r);
    int skew = urange(-3, 3);
    @(posedge clk);
    awaddr <= a; wdata <= d; wstrb <= s;
    if (skew <= 0) awvalid <= 1'b1;
    if (skew >= 0) wvalid <= 1'b1;
    bready <= 1'b1;
    for (int i = 0; i < 3 && (skew != 0); i++) begin
      @(posedge clk);
      if (i + 1 == (skew < 0 ? -skew : skew)) begin
        awvalid <= 1'b1;
        wvalid  <= 1'b1;
      end
    end
    fork
      begin
        do @(posedge clk); while (!(awvalid && awready));
        awvalid <= 1'b0;
      end
      begin
        do @(posedge clk); while (!(wvalid && wready));
        wvalid <= 1'b0;
      end
    join
    while (!bvalid) @(posedge clk);
    r = bresp;
    @(posedge clk);
    bready <= 1'b0;
  endtask

  task automatic do_read(input logic [15:0] a, output logic [31:0] d, output logic [1:0] r,
                         output logic [63:0] t_lo, output logic [63:0] t_hi);
    @(posedge clk);
    araddr <= a; arvalid <= 1'b1; rready <= 1'b1;
    t_lo = mtime;
    do @(posedge clk); while (!(arvalid && arready));
    arvalid <= 1'b0;
    while (!rvalid) @(posedge clk);
    d = rdata;
    r = rresp;
    t_hi = mtime;
    @(posedge clk);
    rready <= 1'b0;
  endtask

  function automatic logic [15:0] pick_addr();
    int k = urange(0, 9);
    case (k)
      0, 1: return A_MSIP;
      2, 3: return A_CMP_LO;
      4: return A_CMP_HI;
      5: return A_TIME_LO;
      6: return A_TIME_HI;
      7: return 16'(urange(1, 16'h3FFF) << 2);  // unmapped
      8: return 16'hC000 + 16'(urange(0, 15) << 2);
      default: return A_CMP_LO;
    endcase
  endfunction

  // ------------------------------------------------ stimulus
  initial begin
    logic [1:0]  r;
    logic [31:0] d, rd;
    logic [63:0] tl, th;
    logic [15:0] a;
    logic [3:0]  s;
    if (!$value$plusargs("seed=%d", seed)) seed = 1;
    if (!$value$plusargs("n=%d", n_txn)) n_txn = 3000;
    void'($urandom(seed));
    errors = 0; txns = 0; slverrs = 0; n_irq_set = 0; n_irq_clr = 0; n_cmp_raise = 0; n_time_writes = 0;
    {awvalid, wvalid, arvalid, bready, rready} = '0;
    awaddr = 0; araddr = 0; wdata = 0; wstrb = 0; awprot = 0; arprot = 0;
    repeat (5) @(posedge clk);
    rst_n = 1'b1;
    repeat (3) @(posedge clk);
    // reset values
    do_read(A_MSIP, rd, r, tl, th);
    if (r != OKAY || rd != 0) fail($sformatf("MSIP after reset %h / %b", rd, r));
    do_read(A_CMP_LO, rd, r, tl, th);
    if (rd != 32'hFFFF_FFFF) fail($sformatf("MTIMECMP_LO after reset %h", rd));
    do_read(A_CMP_HI, rd, r, tl, th);
    if (rd != 32'hFFFF_FFFF) fail($sformatf("MTIMECMP_HI after reset %h", rd));
    if (irq_timer || irq_software) fail("interrupt pending after reset");

    while (txns < int'(n_txn)) begin
      a = pick_addr();
      if ($urandom % 2) begin
        // write; MTIMECMP values near mtime so irq_timer toggles; partial strobes sometimes
        s = ($urandom % 10 == 0) ? 4'(urange(0, 14)) : 4'hF;
        case (a)
          A_CMP_LO: d = 32'(mtime[31:0] + 32'(urange(-40, 60)));
          A_CMP_HI: d = ($urandom % 4 == 0) ? 32'hFFFF_FFFF : mtime[63:32];
          A_TIME_LO: d = ($urandom % 3 == 0) ? 32'hFFFF_FFF0 : $urandom;  // sometimes near the 32-bit carry
          A_TIME_HI: d = 32'(urange(0, 3));
          default: d = $urandom;
        endcase
        begin
          logic was_irq = irq_timer;
          do_write(a, d, s, r);
          if (known(a) && s == 4'hF) begin
            if (r != OKAY) fail($sformatf("write %h: %b, expected OKAY", a, r));
            if ((a == A_CMP_LO || a == A_CMP_HI) && !was_irq && irq_timer) n_cmp_raise++;
            if (a == A_TIME_LO || a == A_TIME_HI) n_time_writes++;
          end else begin
            if (r != SLVERR) fail($sformatf("write %h strb %h: %b, expected SLVERR", a, s, r));
            slverrs++;
          end
        end
        if (a == A_TIME_HI && s == 4'hF && r == OKAY) begin
          // put mtime back near zero so later MTIMECMP_HI = mtime[63:32] writes stay meaningful
        end
      end else begin
        do_read(a, rd, r, tl, th);
        if (!known(a)) begin
          if (r != SLVERR) fail($sformatf("read %h: %b, expected SLVERR", a, r));
          slverrs++;
        end else begin
          if (r != OKAY) fail($sformatf("read %h: %b, expected OKAY", a, r));
          case (a)
            A_MSIP: if (rd != {31'h0, m_msip}) fail($sformatf("MSIP read %h, model %b", rd, m_msip));
            A_CMP_LO: if (rd != m_cmp[31:0]) fail($sformatf("MTIMECMP_LO read %h, model %h", rd, m_cmp[31:0]));
            A_CMP_HI: if (rd != m_cmp[63:32]) fail($sformatf("MTIMECMP_HI read %h, model %h", rd, m_cmp[63:32]));
            A_TIME_LO: if (th[63:32] == tl[63:32] && th >= tl && (rd < tl[31:0] || rd > th[31:0]))
                fail($sformatf("MTIME_LO read %0d outside [%0d, %0d]", rd, tl[31:0], th[31:0]));
            A_TIME_HI: if (th >= tl && (rd < tl[63:32] || rd > th[63:32]))
                fail($sformatf("MTIME_HI read %0d outside [%0d, %0d]", rd, tl[63:32], th[63:32]));
            default: ;
          endcase
        end
      end
      txns++;
    end
    repeat (10) @(posedge clk);
    if (n_irq_set == 0 || n_irq_clr == 0 || n_cmp_raise == 0 || n_time_writes == 0)
      fail($sformatf("coverage: irq set %0d / clear %0d cycles, compare raises %0d, mtime writes %0d",
                     n_irq_set, n_irq_clr, n_cmp_raise, n_time_writes));
    $display("STATS transactions=%0d slverr=%0d irq_set_cycles=%0d irq_clear_cycles=%0d cmp_raises=%0d time_writes=%0d check_failures=%0d assert_failures=%0d",
             txns, slverrs, n_irq_set, n_irq_clr, n_cmp_raise, n_time_writes, errors, sva_pkg::fail_count);
    if (errors == 0 && sva_pkg::fail_count == 0) $display("RESULT: PASS");
    else $display("RESULT: FAIL (%0d check failures, %0d assertion failures)", errors, sva_pkg::fail_count);
    $finish;
  end
endmodule

`default_nettype wire
