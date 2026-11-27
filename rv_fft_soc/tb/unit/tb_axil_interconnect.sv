// tb_axil_interconnect.sv -- unit bench for rtl/axil_interconnect.sv (Phase 3).
//
// DUT: the SoC decode table (docs/memory_map.md section 2), WDT_CYCLES = 64.
// Slaves: five axil_mem_slave models (offset [3:2]: memory, memory, late,
// SLVERR), the late one answering after LATE_CYCLES = 100 > WDT_CYCLES.
// Master BFM: random reads and writes, AW / W skew in both directions, and in
// the "dual" profile a read issued concurrently with a write (to different
// slaves). The scoreboard predicts every response at issue time:
//   unmapped address               DECERR, read data 0
//   slave orphaned (owes a late)   SLVERR, not forwarded, orphan_event
//   late offset                    SLVERR after the watchdog, wdt_event;
//                                  the slave is orphaned until its late
//                                  response is discarded (late_done)
//   SLVERR offset                  SLVERR from the slave
//   memory offset                  OKAY, read data from a per-slave model
// and checks: per-transaction response and data; wdt_event / orphan_event
// counts and evt_slave; per-slave AW / W / AR handshake counts equal to the
// forwarded transactions (exactly-once forwarding, nothing to the wrong
// slave); the "slow" profile (latency up to WDT - 8, no late offsets) must
// never time out; axil_protocol_sva on the master port and every slave port.
//
// Plusargs: +seed=<n> +n=<transactions> +profile=rand|dual|slow|late|fast

`default_nettype none

module tb_axil_interconnect;
  localparam int N  = 5;
  localparam int WDT = 64;
  localparam int LATE = 100;
  localparam logic [N-1:0][31:0] BASE = {32'h8004_0000, 32'h8003_0000, 32'h8002_0000, 32'h8001_0000, 32'h8000_0000};
  localparam logic [N-1:0][31:0] MASK = {32'hFFFF_FFC0, 32'hFFFF_FFF0, 32'hFFFF_FFF0, 32'hFFFF_FF00, 32'hFFFF_FFF0};
  localparam logic [1:0] OKAY = 2'b00, SLVERR = 2'b10, DECERR = 2'b11;

  logic clk = 1'b0;
  always #5 clk = ~clk;
  logic rst_n = 1'b0;

  // master port
  logic [31:0] awaddr, wdata, araddr, rdata;
  logic [2:0]  awprot, arprot;
  logic [3:0]  wstrb;
  logic [1:0]  bresp, rresp;
  logic        awvalid, awready, wvalid, wready, bvalid, bready, arvalid, arready, rvalid, rready;
  // slave ports
  logic [N-1:0][31:0] s_awaddr, s_wdata, s_araddr, s_rdata;
  logic [N-1:0][2:0]  s_awprot, s_arprot;
  logic [N-1:0][3:0]  s_wstrb;
  logic [N-1:0][1:0]  s_bresp, s_rresp;
  logic [N-1:0]       s_awvalid, s_awready, s_wvalid, s_wready, s_bvalid, s_bready;
  logic [N-1:0]       s_arvalid, s_arready, s_rvalid, s_rready;
  logic               wdt_event, orphan_event;
  logic [2:0]         evt_slave;

  axil_interconnect #(.N_SLAVES(N), .BASE(BASE), .MASK(MASK), .WDT_CYCLES(WDT)) dut (
      .clk(clk), .rst_n(rst_n),
      .s_axil_awaddr(awaddr), .s_axil_awprot(awprot), .s_axil_awvalid(awvalid), .s_axil_awready(awready),
      .s_axil_wdata(wdata), .s_axil_wstrb(wstrb), .s_axil_wvalid(wvalid), .s_axil_wready(wready),
      .s_axil_bresp(bresp), .s_axil_bvalid(bvalid), .s_axil_bready(bready),
      .s_axil_araddr(araddr), .s_axil_arprot(arprot), .s_axil_arvalid(arvalid), .s_axil_arready(arready),
      .s_axil_rdata(rdata), .s_axil_rresp(rresp), .s_axil_rvalid(rvalid), .s_axil_rready(rready),
      .m_axil_awaddr(s_awaddr), .m_axil_awprot(s_awprot), .m_axil_awvalid(s_awvalid), .m_axil_awready(s_awready),
      .m_axil_wdata(s_wdata), .m_axil_wstrb(s_wstrb), .m_axil_wvalid(s_wvalid), .m_axil_wready(s_wready),
      .m_axil_bresp(s_bresp), .m_axil_bvalid(s_bvalid), .m_axil_bready(s_bready),
      .m_axil_araddr(s_araddr), .m_axil_arprot(s_arprot), .m_axil_arvalid(s_arvalid), .m_axil_arready(s_arready),
      .m_axil_rdata(s_rdata), .m_axil_rresp(s_rresp), .m_axil_rvalid(s_rvalid), .m_axil_rready(s_rready),
      .wdt_event(wdt_event), .orphan_event(orphan_event), .evt_slave(evt_slave));

  axil_protocol_sva #(.ADDR_W(32), .DATA_W(32), .MAX_OUTSTANDING(2), .NAME("icn.master_port")) u_sva_m (
      .clk(clk), .rst_n(rst_n), .awaddr(awaddr), .awprot(awprot), .awvalid(awvalid), .awready(awready),
      .wdata(wdata), .wstrb(wstrb), .wvalid(wvalid), .wready(wready), .bresp(bresp), .bvalid(bvalid),
      .bready(bready), .araddr(araddr), .arprot(arprot), .arvalid(arvalid), .arready(arready),
      .rdata(rdata), .rresp(rresp), .rvalid(rvalid), .rready(rready));

  int          p_ready, max_lat;
  int unsigned aw_hs[N], w_hs[N], ar_hs[N], b_hs[N], r_hs[N];
  logic [N-1:0] late_pending, late_done;
  int          late_left[N];

  for (genvar i = 0; i < N; i++) begin : g_slv
    axil_mem_slave #(.IDX(i), .LATE_CYCLES(LATE)) u_slv (
        .clk(clk), .rst_n(rst_n),
        .awaddr(s_awaddr[i]), .awprot(s_awprot[i]), .awvalid(s_awvalid[i]), .awready(s_awready[i]),
        .wdata(s_wdata[i]), .wstrb(s_wstrb[i]), .wvalid(s_wvalid[i]), .wready(s_wready[i]),
        .bresp(s_bresp[i]), .bvalid(s_bvalid[i]), .bready(s_bready[i]),
        .araddr(s_araddr[i]), .arprot(s_arprot[i]), .arvalid(s_arvalid[i]), .arready(s_arready[i]),
        .rdata(s_rdata[i]), .rresp(s_rresp[i]), .rvalid(s_rvalid[i]), .rready(s_rready[i]),
        .p_ready_i(p_ready), .max_lat_i(max_lat),
        .aw_hs(aw_hs[i]), .w_hs(w_hs[i]), .ar_hs(ar_hs[i]), .b_hs(b_hs[i]), .r_hs(r_hs[i]),
        .late_pending(late_pending[i]), .late_left(late_left[i]), .late_done(late_done[i]));
    axil_protocol_sva #(.ADDR_W(32), .DATA_W(32), .MAX_OUTSTANDING(1), .NAME($sformatf("icn.slave_port%0d", i)))
        u_sva_s (
        .clk(clk), .rst_n(rst_n), .awaddr(s_awaddr[i]), .awprot(s_awprot[i]), .awvalid(s_awvalid[i]),
        .awready(s_awready[i]), .wdata(s_wdata[i]), .wstrb(s_wstrb[i]), .wvalid(s_wvalid[i]),
        .wready(s_wready[i]), .bresp(s_bresp[i]), .bvalid(s_bvalid[i]), .bready(s_bready[i]),
        .araddr(s_araddr[i]), .arprot(s_arprot[i]), .arvalid(s_arvalid[i]), .arready(s_arready[i]),
        .rdata(s_rdata[i]), .rresp(s_rresp[i]), .rvalid(s_rvalid[i]), .rready(s_rready[i]));
  end

  // ------------------------------------------------------------- scoreboard
  int unsigned seed, n_txn;
  string       profile;
  int          p_late, p_unmapped, p_slverr, p_dual, p_orphan_hit;
  int          errors, txns, n_decerr, n_slverr_slave, n_wdt_exp, n_orphan_exp, n_okay, n_dual;
  int          n_wdt_seen, n_orphan_seen;
  int unsigned exp_aw[N], exp_w[N], exp_ar[N];
  bit          orphaned[N];
  int          wdt_slave_q[$], orphan_slave_q[$];
  logic [31:0] model[logic [31:0]];

  function automatic int urange(int lo, int hi);
    return lo + int'($urandom % (hi - lo + 1));
  endfunction

  function automatic bit chance(int pct);
    return int'($urandom % 100) < pct;
  endfunction

  function automatic logic [31:0] hash_word(int idx, logic [31:0] a);
    return (a * 32'h9E37_79B1) ^ (32'h5A5A_0F0F + 32'(idx) * 32'h0101_0101);
  endfunction

  task automatic fail(string msg);
    errors++;
    if (errors <= 20) $display("[FAIL] t=%0t txn %0d: %s", $time, txns, msg);
  endtask

  // events from the DUT
  always @(posedge clk) begin
    if (rst_n && wdt_event) begin
      n_wdt_seen++;
      if (wdt_slave_q.size() == 0) fail("unexpected wdt_event");
      else begin
        int s = wdt_slave_q.pop_front();
        if (int'(evt_slave) != s) fail($sformatf("wdt_event for slave %0d, expected %0d", evt_slave, s));
      end
    end
    if (rst_n && orphan_event) begin
      n_orphan_seen++;
      if (orphan_slave_q.size() == 0) fail("unexpected orphan_event");
      else begin
        int s = orphan_slave_q.pop_front();
        if (int'(evt_slave) != s) fail($sformatf("orphan_event for slave %0d, expected %0d", evt_slave, s));
      end
    end
    for (int i = 0; i < N; i++) if (rst_n && late_done[i]) orphaned[i] = 0;
  end

  // ------------------------------------------------------------ master BFM
  // AW and W from one process (each raised after its own delay, each dropped
  // after its own handshake): no nested fork inside the dual-issue fork
  task automatic send_aw_w(logic [31:0] a, logic [31:0] d, int d_aw, int d_w);
    bit aw_done = 0, w_done = 0;
    int t = 0;
    while (!(aw_done && w_done)) begin
      @(negedge clk);
      if (aw_done) awvalid <= 1'b0;
      else if (t >= d_aw && !awvalid) begin awaddr <= a; awprot <= 3'($urandom); awvalid <= 1'b1; end
      if (w_done) wvalid <= 1'b0;
      else if (t >= d_w && !wvalid) begin wdata <= d; wstrb <= 4'hF; wvalid <= 1'b1; end
      @(posedge clk);
      if (awvalid && awready) aw_done = 1;
      if (wvalid && wready) w_done = 1;
      t++;
    end
    @(negedge clk);
    awvalid <= 1'b0;
    wvalid  <= 1'b0;
  endtask

  task automatic recv_b(output logic [1:0] r);
    repeat (urange(0, 2)) @(negedge clk);
    bready <= 1'b1;
    do @(posedge clk); while (!bvalid);
    r = bresp;
    @(negedge clk) bready <= 1'b0;
  endtask

  task automatic recv_r(output logic [1:0] r, output logic [31:0] d);
    repeat (urange(0, 2)) @(negedge clk);
    rready <= 1'b1;
    do @(posedge clk); while (!rvalid);
    r = rresp;
    d = rdata;
    @(negedge clk) rready <= 1'b0;
  endtask

  task automatic do_write(logic [31:0] a, logic [31:0] d);
    logic [1:0] r;
    int d_aw = 0, d_w = 0;
    case (urange(0, 2))
      0: ;
      1: d_aw = urange(1, 3);
      2: d_w = urange(1, 3);
    endcase
    send_aw_w(a, d, d_aw, d_w);
    recv_b(r);
    check(1'b1, a, d, r, 32'h0);
  endtask

  task automatic do_read(logic [31:0] a);
    logic [1:0]  r;
    logic [31:0] d;
    repeat (urange(0, 1)) @(negedge clk);
    araddr <= a; arprot <= 3'($urandom); arvalid <= 1'b1;
    do @(posedge clk); while (!arready);
    @(negedge clk) arvalid <= 1'b0;
    recv_r(r, d);
    check(1'b0, a, 32'h0, r, d);
  endtask

  // a write and a read in flight together, from one process (Verilator 5.030
  // crashes on fork-ed tasks here): all five channels advance independently
  task automatic do_dual(logic [31:0] wa, logic [31:0] wd, logic [31:0] ra);
    bit aw_done = 0, w_done = 0, ar_done = 0, b_done = 0, r_done = 0;
    int d_aw = urange(0, 3), d_w = urange(0, 3), d_ar = urange(0, 3), t = 0;
    logic [1:0]  br, rr;
    logic [31:0] rd;
    while (!(b_done && r_done)) begin
      @(negedge clk);
      if (aw_done) awvalid <= 1'b0;
      else if (t >= d_aw && !awvalid) begin awaddr <= wa; awprot <= 3'($urandom); awvalid <= 1'b1; end
      if (w_done) wvalid <= 1'b0;
      else if (t >= d_w && !wvalid) begin wdata <= wd; wstrb <= 4'hF; wvalid <= 1'b1; end
      if (ar_done) arvalid <= 1'b0;
      else if (t >= d_ar && !arvalid) begin araddr <= ra; arprot <= 3'($urandom); arvalid <= 1'b1; end
      bready <= !b_done && chance(60);
      rready <= !r_done && chance(60);
      @(posedge clk);
      if (awvalid && awready) aw_done = 1;
      if (wvalid && wready) w_done = 1;
      if (arvalid && arready) ar_done = 1;
      if (bvalid && bready && !b_done) begin b_done = 1; br = bresp; end
      if (rvalid && rready && !r_done) begin r_done = 1; rr = rresp; rd = rdata; end
      t++;
    end
    @(negedge clk);
    {awvalid, wvalid, arvalid, bready, rready} <= '0;
    check(1'b1, wa, wd, br, 32'h0);
    check(1'b0, ra, 32'h0, rr, rd);
  endtask

  // expected outcome: decided when the transaction is generated
  typedef enum {X_DECERR, X_ORPHAN, X_LATE, X_SLVERR, X_OKAY} kind_t;
  kind_t       pend_kind[logic [32:0]];  // keyed by {write, addr}

  function automatic int slave_of(logic [31:0] a);
    for (int i = 0; i < N; i++) if ((a & MASK[i]) == BASE[i]) return i;
    return -1;
  endfunction

  task automatic check(logic wr, logic [31:0] a, logic [31:0] d, logic [1:0] r, logic [31:0] rd);
    kind_t k = pend_kind[{wr, a}];
    int    s = slave_of(a);
    logic [1:0] er;
    pend_kind.delete({wr, a});
    case (k)
      X_DECERR: er = DECERR;
      X_OKAY:   er = OKAY;
      default:  er = SLVERR;
    endcase
    if (r !== er) fail($sformatf("%s 0x%08h: response %0d, expected %0d (%s)", wr ? "write" : "read", a, r, er, k.name()));
    if (!wr) begin
      logic [31:0] exp_d;
      if (k == X_OKAY) exp_d = model.exists(a) ? model[a] : hash_word(s, a);
      else if (k == X_SLVERR) exp_d = 32'hBAD0_0000 | 32'(s);
      else exp_d = 32'h0;
      if (rd !== exp_d) fail($sformatf("read 0x%08h: data 0x%08h, expected 0x%08h (%s)", a, rd, exp_d, k.name()));
    end else if (k == X_OKAY) model[a] = d;
    txns++;
  endtask

  // choose an address and classify it (updates expected counters)
  task automatic pick(input logic wr, input int avoid, output logic [31:0] a);
    kind_t k;
    int    s;
    int    r = urange(0, 99);
    logic [31:0] unm[8] = '{32'h8000_0010, 32'h8000_FFFC, 32'h8001_0100, 32'h8002_0010,
                            32'h8004_0040, 32'h8005_0000, 32'h9000_0000, 32'hFFFF_FFFC};
    if (r < p_unmapped) begin
      a = unm[urange(0, 7)];
      k = X_DECERR;
    end else begin
      // a slave that is not about to release an orphan (no race with the decode;
      // an orphaned slave whose late response is no longer pending has just been
      // released by the DUT, and the model's late_done pulse is one cycle behind).
      // Bounded: if no slave is eligible (a broken DUT that never releases its
      // orphans) the access goes to an unmapped address instead.
      int tries = 0;
      do begin
        s = urange(0, N - 1);
        tries++;
      end while (tries < 100 && (s == avoid || (orphaned[s] && (!late_pending[s] || late_left[s] < 20)) ||
                                 (orphaned[s] && !chance(p_orphan_hit))));
      if (tries >= 100) begin
        a = unm[urange(0, 7)];
        pend_kind[{wr, a}] = X_DECERR;
        n_decerr++;
        return;
      end
      r = urange(0, 99);
      if (s == 1) a = BASE[1] | {24'h0, 2'(urange(0, 3)), 6'h0} ;  // FFT region: 256 B
      else a = BASE[s];
      if (r < p_late && avoid == -1) a = a | 32'h8;  // late offsets only outside dual issue
      else if (r < p_late + p_slverr) a = a | 32'hC;
      else a = a | (chance(50) ? 32'h4 : 32'h0);
      if (orphaned[s]) begin
        k = X_ORPHAN;
        n_orphan_exp++;
        orphan_slave_q.push_back(s);
      end else if (a[3:2] == 2'd2) begin
        k = X_LATE;
        n_wdt_exp++;
        wdt_slave_q.push_back(s);
        orphaned[s] = 1;
      end else k = (a[3:2] == 2'd3) ? X_SLVERR : X_OKAY;
      if (k != X_ORPHAN) begin
        if (wr) begin exp_aw[s]++; exp_w[s]++; end else exp_ar[s]++;
      end
    end
    case (k)
      X_DECERR: n_decerr++;
      X_SLVERR: n_slverr_slave++;
      X_OKAY:   n_okay++;
      default: ;
    endcase
    pend_kind[{wr, a}] = k;
  endtask

  initial begin
    if (!$value$plusargs("seed=%d", seed)) seed = 1;
    if (!$value$plusargs("n=%d", n_txn)) n_txn = 3000;
    if (!$value$plusargs("profile=%s", profile)) profile = "rand";
    void'($urandom(seed));
    p_ready = 50; max_lat = 4; p_late = 3; p_unmapped = 10; p_slverr = 10; p_dual = 0; p_orphan_hit = 30;
    case (profile)
      "rand": ;
      "dual": p_dual = 40;
      // legitimately slow: READY at once, response latency up to WDT - 8, so
      // request handshake + latency + response stays below the watchdog
      "slow": begin p_late = 0; max_lat = WDT - 8; p_ready = 100; end
      "late": begin p_late = 25; p_orphan_hit = 60; end
      "fast": begin p_ready = 100; max_lat = 0; p_late = 0; end
      default: begin $display("[FAIL] unknown profile %s", profile); $finish; end
    endcase
    errors = 0; txns = 0; n_decerr = 0; n_slverr_slave = 0; n_wdt_exp = 0; n_orphan_exp = 0; n_okay = 0;
    n_dual = 0; n_wdt_seen = 0; n_orphan_seen = 0;
    foreach (orphaned[i]) begin orphaned[i] = 0; exp_aw[i] = 0; exp_w[i] = 0; exp_ar[i] = 0; end
    awvalid = 0; wvalid = 0; arvalid = 0; bready = 0; rready = 0;
    awaddr = 0; wdata = 0; araddr = 0; awprot = 0; arprot = 0; wstrb = 0;
    repeat (8) @(posedge clk);
    @(negedge clk) rst_n = 1'b1;
    repeat (2) @(negedge clk);

    fork
      begin : progress_watchdog
        int last = -1, still = 0;
        forever begin
          @(posedge clk);
          if (txns == last) still++; else begin still = 0; last = txns; end
          if (still > 20 * (WDT + LATE)) begin
            fail("no progress: bench or DUT hung");
            $display("  dut: est=%0d sel=%0d cur_write=%0b aw_full=%0b w_full=%0b ar_full=%0b orphan_b=%b orphan_r=%b",
                     dut.est, dut.sel, dut.cur_write, dut.aw_full, dut.w_full, dut.ar_full, dut.orphan_b, dut.orphan_r);
            $display("  master: awv=%0b wv=%0b arv=%0b bv=%0b br=%0b rv=%0b rr=%0b; slaves awv=%b wv=%b arv=%b bv=%b rv=%b",
                     awvalid, wvalid, arvalid, bvalid, bready, rvalid, rready, s_awvalid, s_wvalid, s_arvalid, s_bvalid, s_rvalid);
            $display("RESULT: FAIL (hang)");
            $finish;
          end
        end
      end
    join_none
    for (int t = 0; t < int'(n_txn); t++) begin
      logic [31:0] a1, a2;
      if (chance(p_dual)) begin
        // a write and a read in flight together, to different slaves, no late offsets
        int s1;
        pick(1'b1, -2, a1);
        s1 = slave_of(a1);
        pick(1'b0, (s1 < 0) ? -2 : s1, a2);
        if (slave_of(a2) == s1 && s1 >= 0) $display("[FAIL] bench: dual pick on one slave");
        n_dual++;
        do_dual(a1, $urandom, a2);
      end else begin
        logic wr = chance(50);
        pick(wr, -1, a1);
        if (wr) do_write(a1, $urandom);
        else do_read(a1);
      end
      repeat (urange(0, 2)) @(negedge clk);
    end

    // drain: every late response discarded, then the bus must be idle
    for (int i = 0; i < 400 && (orphaned[0] || orphaned[1] || orphaned[2] || orphaned[3] || orphaned[4]); i++)
      @(posedge clk);
    repeat (20) @(posedge clk);
    foreach (orphaned[i]) if (orphaned[i]) fail($sformatf("slave %0d still orphaned at the end", i));
    for (int i = 0; i < N; i++)
      if (aw_hs[i] != exp_aw[i] || w_hs[i] != exp_w[i] || ar_hs[i] != exp_ar[i])
        fail($sformatf("slave %0d: %0d AW / %0d W / %0d AR handshakes, expected %0d / %0d / %0d",
                       i, aw_hs[i], w_hs[i], ar_hs[i], exp_aw[i], exp_w[i], exp_ar[i]));
    if (n_wdt_seen != n_wdt_exp) fail($sformatf("%0d wdt events, expected %0d", n_wdt_seen, n_wdt_exp));
    if (n_orphan_seen != n_orphan_exp) fail($sformatf("%0d orphan events, expected %0d", n_orphan_seen, n_orphan_exp));
    if (profile == "slow" && n_wdt_seen != 0) fail("watchdog fired on a legitimately slow slave");
    if (pend_kind.size() != 0) fail($sformatf("%0d transactions never completed", pend_kind.size()));
    if (|{awvalid, wvalid, arvalid, bvalid, rvalid, s_awvalid, s_wvalid, s_arvalid, s_bvalid, s_rvalid})
      fail("bus not idle after the drain period");
    $display("STATS transactions=%0d okay=%0d decerr=%0d slverr=%0d watchdog=%0d orphan=%0d dual=%0d check_failures=%0d assert_failures=%0d cycles=%0d",
             txns, n_okay, n_decerr, n_slverr_slave, n_wdt_seen, n_orphan_seen, n_dual, errors,
             sva_pkg::fail_count, $time / 10);
    if (errors == 0 && sva_pkg::fail_count == 0) $display("RESULT: PASS");
    else $display("RESULT: FAIL (%0d check failures, %0d assertion failures)", errors, sva_pkg::fail_count);
    $finish;
  end
endmodule

`default_nettype wire
