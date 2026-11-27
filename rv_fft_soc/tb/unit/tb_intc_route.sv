// tb_intc_route.sv -- Project 5 bench: rtl/axil_intc.sv and rtl/axis_route.sv.
//
// One clock. Profiles (+profile):
//   intc   random source levels and ENABLE writes against a model: PENDING =
//          RAW & ENABLE, CLAIM = lowest pending source (1-based, 0 if none),
//          RAW = the lines, irq = |PENDING every cycle; a CLAIM write is
//          accepted and changes nothing; SLVERR for writes to PENDING / RAW,
//          unknown offsets and partial strobes (and nothing changes).
//          axil_protocol_sva checks the port.
//   route  random frames on both routers: with sel = 0 the PIO side, with
//          sel = 1 the DMA side, every beat delivered once, in order, to the
//          selected side only, the other side sees TREADY / TVALID = 0; idle
//          exactly when no frame is open and no input waits; sel changes only
//          while idle (a model of the DMA's MODE rule). axis_protocol_sva
//          checks every port.
//   route_break  sel changes inside a frame: the routers' assertion must fire
//          (expect "detect").
// Plusargs: +seed +profile +n

`default_nettype none

module tb_intc_route;
  localparam logic [1:0] OKAY = 2'b00, SLVERR = 2'b10;
  int unsigned seed, n_iter;
  string profile;
  logic clk = 1'b0;
  always #5 clk = ~clk;
  logic rst_n = 1'b0;
  int errors, n_checks, n_claims, n_beats, n_switches, n_slverr;

  task automatic fail(string msg);
    errors++;
    if (errors <= 20) $display("[FAIL] t=%0t: %s", $time, msg);
  endtask
  function automatic int urange(int lo, int hi);
    return lo + int'($urandom % (hi - lo + 1));
  endfunction

  // ------------------------------------------------ intc
  logic [3:0]  awaddr, araddr;
  logic [2:0]  awprot = 3'b0, arprot = 3'b0;
  logic        awvalid, awready, wvalid, wready, bvalid, bready, arvalid, arready, rvalid, rready;
  logic [31:0] wdata, rdata;
  logic [3:0]  wstrb;
  logic [1:0]  bresp, rresp;
  logic [3:0]  src;
  logic        irq;

  axil_intc #(.N_SRC(4)) u_intc (
      .clk(clk), .rst_n(rst_n),
      .s_axil_awaddr(awaddr), .s_axil_awprot(awprot), .s_axil_awvalid(awvalid), .s_axil_awready(awready),
      .s_axil_wdata(wdata), .s_axil_wstrb(wstrb), .s_axil_wvalid(wvalid), .s_axil_wready(wready),
      .s_axil_bresp(bresp), .s_axil_bvalid(bvalid), .s_axil_bready(bready),
      .s_axil_araddr(araddr), .s_axil_arprot(arprot), .s_axil_arvalid(arvalid), .s_axil_arready(arready),
      .s_axil_rdata(rdata), .s_axil_rresp(rresp), .s_axil_rvalid(rvalid), .s_axil_rready(rready),
      .src(src), .irq(irq));
  axil_protocol_sva #(.ADDR_W(4), .MAX_OUTSTANDING(2), .NAME("intc")) u_sva_l (
      .clk(clk), .rst_n(rst_n), .awaddr(awaddr), .awprot(awprot), .awvalid(awvalid), .awready(awready),
      .wdata(wdata), .wstrb(wstrb), .wvalid(wvalid), .wready(wready), .bresp(bresp), .bvalid(bvalid),
      .bready(bready), .araddr(araddr), .arprot(arprot), .arvalid(arvalid), .arready(arready),
      .rdata(rdata), .rresp(rresp), .rvalid(rvalid), .rready(rready));

  logic [3:0] m_enable;
  // every cycle: irq = |(src & ENABLE), with ENABLE as the bank holds it (a write takes effect
  // before its B response, when the model updates); ENABLE itself is checked against the model
  // on every read
  always @(posedge clk) if (rst_n && profile == "intc") begin
    n_checks++;
    if (irq != |(src & u_intc.enable)) fail($sformatf("irq %0d, src %b enable %b", irq, src, u_intc.enable));
  end

  task automatic reg_wr(logic [3:0] a, logic [31:0] d, logic [3:0] s, output logic [1:0] r);
    bit aw_done = 0, w_done = 0;
    @(negedge clk);
    awaddr = a; wdata = d; wstrb = s; awvalid = 1'b1; wvalid = 1'b1; bready = 1'b1;
    do begin
      @(posedge clk);
      if (awvalid && awready) aw_done = 1;
      if (wvalid && wready) w_done = 1;
      @(negedge clk);
      if (aw_done) awvalid = 1'b0;
      if (w_done) wvalid = 1'b0;
    end while (!(aw_done && w_done));
    while (!bvalid) @(posedge clk);
    r = bresp;
    @(negedge clk);
    bready = 1'b0;
  endtask
  task automatic reg_rd(logic [3:0] a, output logic [31:0] d, output logic [1:0] r);
    @(negedge clk);
    araddr = a; arvalid = 1'b1; rready = 1'b1;
    do @(posedge clk); while (!arready);
    @(negedge clk);
    arvalid = 1'b0;
    while (!rvalid) @(posedge clk);
    d = rdata; r = rresp;
    @(negedge clk);
    rready = 1'b0;
  endtask

  task automatic prof_intc();
    logic [31:0] d;
    logic [1:0] r;
    for (int t = 0; t < n_iter; t++) begin
      int k = urange(0, 9);
      // sources change between accesses (the registers sample them combinationally)
      @(negedge clk);
      src = 4'(urange(0, 15));
      case (k)
        0, 1: begin
          logic [3:0] e = 4'(urange(0, 15));
          reg_wr(4'h4, {28'h0, e}, 4'hF, r);
          if (r != OKAY) fail($sformatf("ENABLE write: %b", r));
          else m_enable = e;
        end
        2: begin
          reg_wr(4'h8, 32'(urange(0, 4)), 4'hF, r);
          if (r != OKAY) fail($sformatf("CLAIM (complete) write: %b", r));
        end
        3: begin
          logic [3:0] a = (urange(0, 1) != 0) ? 4'h0 : 4'hC;   // PENDING / RAW are read-only
          if (urange(0, 2) == 0) a = 4'(urange(0, 3) * 4 + urange(1, 3));   // misaligned
          reg_wr(a, 32'hF, 4'hF, r);
          if (r != SLVERR) fail($sformatf("write to %h: %b, expected SLVERR", a, r));
          n_slverr++;
        end
        4: begin
          reg_wr(4'h4, 32'h0, 4'h3, r);   // partial strobe: refused, ENABLE unchanged
          if (r != SLVERR) fail($sformatf("partial-strobe ENABLE write: %b", r));
          n_slverr++;
        end
        default: begin
          logic [3:0] a = 4'(4 * urange(0, 3));
          logic [3:0] pend;
          logic [31:0] want;
          reg_rd(a, d, r);
          pend = src & m_enable;
          want = (a == 4'h0) ? 32'(pend) : (a == 4'h4) ? 32'(m_enable) : (a == 4'hC) ? 32'(src) :
                 (pend[0] ? 1 : pend[1] ? 2 : pend[2] ? 3 : pend[3] ? 4 : 0);
          if (r != OKAY || d != want) fail($sformatf("read %h: %h (%b), expected %h (src %b enable %b)", a, d, r, want,
                                                     src, m_enable));
          if (a == 4'h8) n_claims++;
        end
      endcase
    end
  endtask

  // ------------------------------------------------ routers
  logic        sel;
  // TX: sources s0 (PIO) / s1 (DMA) -> m;  RX: s -> m0 (PIO) / m1 (DMA)
  logic [31:0] t0_d, t1_d, tm_d, r_d, r0_d, r1_d;
  logic        t0_l, t0_v, t0_r, t1_l, t1_v, t1_r, tm_l, tm_v, tm_r, tx_idle;
  logic        r_l, r_v, r_r, r0_l, r0_v, r0_r, r1_l, r1_v, r1_r, rx_idle;

  axis_route_tx u_tx (.clk(clk), .rst_n(rst_n), .sel(sel),
      .s0_tdata(t0_d), .s0_tlast(t0_l), .s0_tvalid(t0_v), .s0_tready(t0_r),
      .s1_tdata(t1_d), .s1_tlast(t1_l), .s1_tvalid(t1_v), .s1_tready(t1_r),
      .m_tdata(tm_d), .m_tlast(tm_l), .m_tvalid(tm_v), .m_tready(tm_r), .idle(tx_idle));
  axis_route_rx u_rx (.clk(clk), .rst_n(rst_n), .sel(sel),
      .s_tdata(r_d), .s_tlast(r_l), .s_tvalid(r_v), .s_tready(r_r),
      .m0_tdata(r0_d), .m0_tlast(r0_l), .m0_tvalid(r0_v), .m0_tready(r0_r),
      .m1_tdata(r1_d), .m1_tlast(r1_l), .m1_tvalid(r1_v), .m1_tready(r1_r), .idle(rx_idle));
  axis_protocol_sva #(.NAME("tx_s0")) u_a0 (.clk(clk), .rst_n(rst_n), .tvalid(t0_v), .tready(t0_r), .tdata(t0_d), .tlast(t0_l));
  axis_protocol_sva #(.NAME("tx_s1")) u_a1 (.clk(clk), .rst_n(rst_n), .tvalid(t1_v), .tready(t1_r), .tdata(t1_d), .tlast(t1_l));
  axis_protocol_sva #(.NAME("tx_m")) u_a2 (.clk(clk), .rst_n(rst_n), .tvalid(tm_v), .tready(tm_r), .tdata(tm_d), .tlast(tm_l));
  axis_protocol_sva #(.NAME("rx_s")) u_a3 (.clk(clk), .rst_n(rst_n), .tvalid(r_v), .tready(r_r), .tdata(r_d), .tlast(r_l));
  axis_protocol_sva #(.NAME("rx_m0")) u_a4 (.clk(clk), .rst_n(rst_n), .tvalid(r0_v), .tready(r0_r), .tdata(r0_d), .tlast(r0_l));
  axis_protocol_sva #(.NAME("rx_m1")) u_a5 (.clk(clk), .rst_n(rst_n), .tvalid(r1_v), .tready(r1_r), .tdata(r1_d), .tlast(r1_l));

  // stream sources: a queue of {last, data} per input, driven on the falling edge, held until taken
  typedef struct packed {logic last; logic [31:0] d;} beat_t;
  beat_t q0[$], q1[$], qr[$], e_tx[$], e_r0[$], e_r1[$];
  bit tx_frame_open, rx_frame_open;   // model: a frame is open through each router
  initial begin : src_t0
    t0_v = 0; t0_l = 0; t0_d = 0;
    forever begin
      beat_t b;
      @(negedge clk);
      if (q0.size() == 0 || urange(0, 3) == 0) begin t0_v = 0; t0_l = 0; continue; end
      b = q0.pop_front(); t0_v = 1; t0_d = b.d; t0_l = b.last;
      do @(posedge clk); while (!t0_r);
    end
  end
  initial begin : src_t1
    t1_v = 0; t1_l = 0; t1_d = 0;
    forever begin
      beat_t b;
      @(negedge clk);
      if (q1.size() == 0 || urange(0, 3) == 0) begin t1_v = 0; t1_l = 0; continue; end
      b = q1.pop_front(); t1_v = 1; t1_d = b.d; t1_l = b.last;
      do @(posedge clk); while (!t1_r);
    end
  end
  initial begin : src_r
    r_v = 0; r_l = 0; r_d = 0;
    forever begin
      beat_t b;
      @(negedge clk);
      if (qr.size() == 0 || urange(0, 3) == 0) begin r_v = 0; r_l = 0; continue; end
      b = qr.pop_front(); r_v = 1; r_d = b.d; r_l = b.last;
      do @(posedge clk); while (!r_r);
    end
  end
  always @(negedge clk) begin
    tm_r <= urange(0, 3) != 0;
    r0_r <= urange(0, 3) != 0;
    r1_r <= urange(0, 3) != 0;
  end
  // sinks: check order and that only the selected side moves
  always @(posedge clk) if (rst_n && profile != "intc") begin
    if (tm_v && tm_r) begin
      beat_t e;
      if (e_tx.size() == 0) fail("TX router delivered a beat nobody sent");
      else begin
        e = e_tx.pop_front();
        if ({tm_l, tm_d} != e) fail($sformatf("TX router: %0b/%h, expected %0b/%h", tm_l, tm_d, e.last, e.d));
      end
      n_beats++;
    end
    if (sel ? t0_r : t1_r) fail("TX router: the unselected source sees TREADY");
    if (sel ? r0_v : r1_v) fail("RX router: the unselected sink sees TVALID");
    if (r0_v && r0_r) begin
      beat_t e = e_r0.pop_front();
      if ({r0_l, r0_d} != e) fail($sformatf("RX router -> PIO: %0b/%h, expected %0b/%h", r0_l, r0_d, e.last, e.d));
      n_beats++;
    end
    if (r1_v && r1_r) begin
      beat_t e = e_r1.pop_front();
      if ({r1_l, r1_d} != e) fail($sformatf("RX router -> DMA: %0b/%h, expected %0b/%h", r1_l, r1_d, e.last, e.d));
      n_beats++;
    end
    // idle: no frame open and nothing waiting
    if (tx_idle != (!tx_frame_open && !t0_v && !t1_v)) fail($sformatf("TX idle %0d (frame open %0d)", tx_idle, tx_frame_open));
    if (rx_idle != (!rx_frame_open && !r_v && !u_rx.r_valid))
      fail($sformatf("RX idle %0d (frame open %0d)", rx_idle, rx_frame_open));
    if (tm_v && tm_r) tx_frame_open <= !tm_l;
    if (r_v && r_r) rx_frame_open <= !r_l;
  end

  task automatic prof_route(bit brk);
    for (int t = 0; t < n_iter; t++) begin
      int len = urange(1, 20);
      // one frame on the selected side of each router (and junk-free unselected sides)
      for (int i = 0; i < len; i++) begin
        beat_t b;
        b.d = $urandom; b.last = (i == len - 1);
        if (sel) q1.push_back(b); else q0.push_back(b);
        e_tx.push_back(b);
        b.d = $urandom;
        qr.push_back(b);
        if (sel) e_r1.push_back(b); else e_r0.push_back(b);
      end
      if (brk && t == 2) begin
        // switch in the middle of the frame: the routers must report it
        repeat (3) @(negedge clk);
        sel = !sel;
        repeat (2) @(negedge clk);
        sel = !sel;
      end
      // wait for both routers to go idle, then maybe switch (the MODE rule)
      do @(negedge clk); while (!(tx_idle && rx_idle && q0.size() == 0 && q1.size() == 0 && qr.size() == 0));
      if (urange(0, 1)) begin sel = !sel; n_switches++; end
    end
    repeat (10) @(negedge clk);
    if (e_tx.size() || e_r0.size() || e_r1.size()) fail("beats not delivered");
  endtask

  int unsigned n_assert;
  initial begin
    if (!$value$plusargs("seed=%d", seed)) seed = 1;
    if (!$value$plusargs("n=%d", n_iter)) n_iter = 2000;
    if (!$value$plusargs("profile=%s", profile)) profile = "intc";
    void'($urandom(seed));
    {awvalid, wvalid, bready, arvalid, rready} = '0;
    {awaddr, araddr, wdata, wstrb} = '0;
    src = '0; m_enable = '0; sel = 1'b0;
    repeat (3) @(negedge clk);
    rst_n = 1'b1;
    repeat (2) @(negedge clk);
    case (profile)
      "intc": prof_intc();
      "route": prof_route(0);
      "route_break": prof_route(1);
      default: fail({"unknown profile ", profile});
    endcase
    repeat (10) @(negedge clk);
    $display("STATS checks=%0d claims=%0d slverr=%0d beats=%0d switches=%0d check_failures=%0d assert_failures=%0d",
             n_checks, n_claims, n_slverr, n_beats, n_switches, errors, sva_pkg::fail_count);
    if (errors == 0 && sva_pkg::fail_count == 0) $display("RESULT: PASS");
    else $display("RESULT: FAIL (%0d check failures, %0d assertion failures)", errors, sva_pkg::fail_count);
    $finish;
  end
endmodule

`default_nettype wire
