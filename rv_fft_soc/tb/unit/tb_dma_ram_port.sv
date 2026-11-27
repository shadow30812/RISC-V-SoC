// tb_dma_ram_port.sv -- Project 5 Phase 0/2 bench: the core's DMA port.
//
// DUT: RV32I v2.1 data-RAM path as the core builds it with EN_DMA_PORT = 1:
// ram.v (port B: D-cache, port C: DMA), dcache.v, axi4_ram_port.v. One clock.
// The bench is an AXI4 master on the DMA port and a CPU pipeline on the
// D-cache, against a word-level memory model.
//
// Profiles (+profile):
//   rand    random write bursts and batches of chained read bursts (1-256
//           beats, random WSTRB, W gaps, RREADY / BREADY back-pressure,
//           in-range, partly and wholly out-of-range, wrong size / burst type
//           -> SLVERR) in the DMA half of the RAM, while the CPU runs random
//           loads and stores in the other half. Every DMA read beat, response
//           and CPU load is checked against the model.
//   mix     as rand, but a write burst and a read batch are issued at the same
//           time (both directions wait: the arbiter's round robin).
//   snoop   coherency: the CPU caches words of a buffer (also through an
//           alias address), the DMA overwrites them, then the CPU reads them
//           again and must see the DMA data; the DMA also reads words the CPU
//           stored (write-through). With SNOOP = 0 the stale reads must be
//           detected (expect "detect").
//   race    a CPU load miss of word X timed at -4..+4 cycles around a DMA
//           write of X: afterwards the CPU must read the DMA value (the fill
//           poison of dcache.v). Same-cycle collisions are counted, expected
//           here, and not failures.
//   burst   unthrottled 256-beat write and 4 chained 64-beat reads: one beat
//           per cycle (STATS write_cycles, read_cycles).
//   collide the CPU reads a word while the DMA writes it: ram.v's collision
//           assertion must fire (expect "detect").
// Checker self-tests (+break=N, expect "detect"; the scoreboard is off, so
// only axi4_protocol_sva can fail the run):
//   1 WLAST one beat early   2 an INCR burst across 4 KB   3 AWADDR changes
//   before AWREADY   4 RLAST flipped on one beat   5 a spurious BVALID
//   6 RDATA changes under back-pressure   7 a WRAP burst of 3 beats
//
// Plusargs: +seed +profile +n (bursts) +break

`default_nettype none

module tb_dma_ram_port #(parameter int SNOOP = 1);
  localparam int AW_W = 12, WORDS = 1 << AW_W;
  localparam logic [31:0] BASE = 32'h0001_0000;
  localparam logic [1:0] OKAY = 2'b00, SLVERR = 2'b10;
  localparam int DMA_LO = WORDS / 2;              // DMA half: words DMA_LO .. WORDS-1

  int unsigned seed, n_bursts, brk;
  string profile;
  logic clk = 1'b0;
  always #5 clk = ~clk;
  logic rst_n = 1'b0;

  // ------------------------------------------------ AXI4 master signals
  logic [1:0]  awid, arid;
  logic [31:0] awaddr, araddr, wdata;
  logic [7:0]  awlen, arlen;
  logic [2:0]  awsize, arsize;
  logic [1:0]  awburst, arburst;
  logic        awvalid, wvalid, wlast, bready, arvalid, rready;
  logic [3:0]  wstrb;
  // slave outputs, and what the master and checker see after the fault mux
  logic        awready, wready, d_bvalid, arready, d_rvalid, d_rlast;
  logic [1:0]  d_bid, d_bresp, d_rid, d_rresp;
  logic [31:0] d_rdata;
  logic        bvalid, rvalid, rlast;
  logic [1:0]  bid, bresp, rid, rresp;
  logic [31:0] rdata;
  logic        f_rlast_flip, f_bvalid_extra, f_rdata_flip;
  assign bvalid = d_bvalid | f_bvalid_extra;
  assign bid = d_bid;
  assign bresp = d_bresp;
  assign rvalid = d_rvalid;
  assign rid = d_rid;
  assign rresp = d_rresp;
  assign rlast = d_rlast ^ f_rlast_flip;
  assign rdata = d_rdata ^ {31'b0, f_rdata_flip};

  // ------------------------------------------------ DUT
  logic        ram_en, ram_we, snoop_valid;
  logic [3:0]  ram_be;
  logic [AW_W-1:0] ram_addr, snoop_addr;
  logic [31:0] ram_din, ram_dout;
  logic        c_req, c_we, c_hit;
  logic [31:0] c_addr, c_wdata, c_rdata;
  logic [3:0]  c_be;
  logic        m_req, m_we, m_ready;
  logic [AW_W-1:0] m_addr;
  logic [31:0] m_wdata, m_rdata;
  logic [3:0]  m_be;
  logic [31:0] unused_douta;
  logic        unused_readya;

  ram #(.ADDR_WIDTH(AW_W), .DATA_WIDTH(32), .INIT_HEX("none"), .DINIT_HEX("none"), .EN_DMA_PORT(1)) u_ram (
      .clk(clk), .ena(1'b0), .addra('0), .douta(unused_douta), .readya(unused_readya),
      .enb(m_req), .web(m_we), .beb(m_be), .addrb(m_addr), .dinb(m_wdata), .doutb(m_rdata), .readyb(m_ready),
      .enc(ram_en), .wec(ram_we), .bec(ram_be), .addrc(ram_addr), .dinc(ram_din), .doutc(ram_dout));

  dcache #(.MEM_ADDR_WIDTH(AW_W)) u_dcache (
      .clk(clk), .rst_n(rst_n), .req(c_req), .wr_en(c_we), .addr(c_addr), .wdata(c_wdata), .be(c_be),
      .rdata(c_rdata), .hit(c_hit), .mem_req(m_req), .mem_wr_en(m_we), .mem_addr(m_addr),
      .mem_wdata(m_wdata), .mem_be(m_be), .mem_rdata(m_rdata), .mem_ready(m_ready),
      .snoop_valid(SNOOP != 0 && snoop_valid), .snoop_addr(snoop_addr), .flush_all(1'b0));

  axi4_ram_port #(.ADDR_WIDTH(AW_W), .BASE_ADDR(BASE), .ID_WIDTH(2)) u_port (
      .clk(clk), .rst_n(rst_n),
      .s_axi_awid(awid), .s_axi_awaddr(awaddr), .s_axi_awlen(awlen), .s_axi_awsize(awsize),
      .s_axi_awburst(awburst), .s_axi_awvalid(awvalid), .s_axi_awready(awready),
      .s_axi_wdata(wdata), .s_axi_wstrb(wstrb), .s_axi_wlast(wlast), .s_axi_wvalid(wvalid),
      .s_axi_wready(wready), .s_axi_bid(d_bid), .s_axi_bresp(d_bresp), .s_axi_bvalid(d_bvalid),
      .s_axi_bready(bready), .s_axi_arid(arid), .s_axi_araddr(araddr), .s_axi_arlen(arlen),
      .s_axi_arsize(arsize), .s_axi_arburst(arburst), .s_axi_arvalid(arvalid), .s_axi_arready(arready),
      .s_axi_rid(d_rid), .s_axi_rdata(d_rdata), .s_axi_rresp(d_rresp), .s_axi_rlast(d_rlast),
      .s_axi_rvalid(d_rvalid), .s_axi_rready(rready),
      .ram_en(ram_en), .ram_we(ram_we), .ram_be(ram_be), .ram_addr(ram_addr), .ram_din(ram_din),
      .ram_dout(ram_dout), .snoop_valid(snoop_valid), .snoop_addr(snoop_addr));

  axi4_protocol_sva #(.ID_W(2), .MAX_READS(5), .MAX_WRITES(1), .NAME("dma_port")) u_sva (
      .clk(clk), .rst_n(rst_n),
      .awid(awid), .awaddr(awaddr), .awlen(awlen), .awsize(awsize), .awburst(awburst), .awvalid(awvalid),
      .awready(awready), .wdata(wdata), .wstrb(wstrb), .wlast(wlast), .wvalid(wvalid), .wready(wready),
      .bid(bid), .bresp(bresp), .bvalid(bvalid), .bready(bready),
      .arid(arid), .araddr(araddr), .arlen(arlen), .arsize(arsize), .arburst(arburst), .arvalid(arvalid),
      .arready(arready), .rid(rid), .rdata(rdata), .rresp(rresp), .rlast(rlast), .rvalid(rvalid),
      .rready(rready));

  // ------------------------------------------------ model and bookkeeping
  logic [31:0] mem [WORDS];
  int errors, n_wbursts, n_rbursts, n_wbeats, n_rbeats, n_slverr, n_cpu_ld, n_cpu_st, n_stale, n_snoops;
  int n_alias, n_dma_reads_cpu, write_cycles, read_cycles, n_race;
  bit scoreboard = 1;
  int bp_r = 30, bp_b = 30, w_gap = 20;          // back-pressure / gap probabilities (%)

  task automatic fail(string msg);
    if (!scoreboard) return;
    errors++;
    if (errors <= 20) $display("[FAIL] t=%0t: %s", $time, msg);
  endtask

  function automatic int urange(int lo, int hi);
    return lo + int'($urandom % (hi - lo + 1));
  endfunction

  function automatic bit in_ram(logic [31:0] a);
    return a[31:AW_W+2] == BASE[31:AW_W+2] && a[1:0] == 2'b00;
  endfunction

  function automatic int widx(logic [31:0] a);
    return int'(a[AW_W+1:2]);
  endfunction

  always @(posedge clk) if (snoop_valid) n_snoops++;

  // ready generators (driven on the falling edge, sampled on the rising one)
  always @(negedge clk) begin
    rready <= (urange(1, 100) > bp_r);
    bready <= (urange(1, 100) > bp_b);
  end

  // response collectors
  typedef struct packed {logic [1:0] id; logic [31:0] data; logic [1:0] resp; logic last;} rbeat_t;
  rbeat_t r_q[$];
  logic [3:0] b_q[$];
  always @(posedge clk) begin
    if (rst_n && rvalid && rready) r_q.push_back(rbeat_t'({rid, rdata, rresp, rlast}));
    if (rst_n && bvalid && bready) b_q.push_back({bid, bresp});
  end

  // ------------------------------------------------ AXI4 master: channel drivers
  // One persistent process per request channel, fed by a queue; the tasks
  // below only queue requests and collect responses. (Tasks that fork their
  // own channel processes crashed Verilator 5.030's coroutine scheduler:
  // findings P2.)
  typedef struct {logic [1:0] id; logic [31:0] a; int beats; logic [2:0] size; logic [1:0] burst; bit unstable;} areq_t;
  typedef struct {logic [31:0] data; logic [3:0] strb; logic last;} wbeat_t;
  areq_t aw_q[$], ar_q[$];
  wbeat_t w_q[$];
  int ar_gap_max = 2;

  initial begin : aw_driver
    awvalid = 1'b0;
    forever begin
      areq_t q;
      @(negedge clk);
      if (aw_q.size() == 0) continue;
      q = aw_q.pop_front();
      repeat (urange(0, 3)) @(negedge clk);
      awvalid = 1'b1; awid = q.id; awaddr = q.a; awlen = 8'(q.beats - 1); awsize = q.size; awburst = q.burst;
      forever begin
        @(posedge clk);
        if (awready) break;
        if (q.unstable) begin
          @(negedge clk);
          awaddr = awaddr ^ 32'h10;
          q.unstable = 0;
        end
      end
      @(negedge clk);
      awvalid = 1'b0;
    end
  end

  initial begin : w_driver
    wvalid = 1'b0; wlast = 1'b0;
    forever begin
      wbeat_t q;
      @(negedge clk);
      if (w_q.size() == 0 || urange(1, 100) <= w_gap) begin
        wvalid = 1'b0; wlast = 1'b0;
        continue;
      end
      q = w_q.pop_front();
      wvalid = 1'b1; wdata = q.data; wstrb = q.strb; wlast = q.last;
      do @(posedge clk); while (!wready);
      // the next beat (or idle) is driven at the next falling edge
    end
  end

  initial begin : ar_driver
    arvalid = 1'b0;
    forever begin
      areq_t q;
      @(negedge clk);
      if (ar_q.size() == 0) begin
        arvalid = 1'b0;
        continue;
      end
      if (urange(0, ar_gap_max) != 0) begin
        arvalid = 1'b0;
        continue;
      end
      q = ar_q.pop_front();
      arvalid = 1'b1; arid = q.id; araddr = q.a; arlen = 8'(q.beats - 1); arsize = q.size; arburst = q.burst;
      do @(posedge clk); while (!arready);
      if (ar_q.size() == 0 || ar_gap_max != 0) begin
        @(negedge clk);
        arvalid = 1'b0;
      end
    end
  end

  // a write burst in two halves, so a test can overlap it with reads without a fork (findings P2):
  // dma_write_issue queues AW and W; dma_write_complete waits for B and updates the model
  typedef struct {logic [31:0] a; int beats; bit ok; logic [1:0] want; logic [31:0] data[$]; logic [3:0] strb[$];} wpend_t;
  wpend_t wp_q[$];

  task automatic dma_write_issue(logic [31:0] a, int beats, logic [2:0] size = 3'd2, logic [1:0] burst = 2'b01,
                                 bit early_last = 0, bit unstable = 0);
    wpend_t p;
    areq_t q;
    // automatic queues are not reset between calls in this simulator: clear them (findings P1)
    p.data.delete(); p.strb.delete();
    p.a = a; p.beats = beats; p.ok = (size == 3'd2) && (burst == 2'b01); p.want = OKAY;
    for (int i = 0; i < beats; i++) begin
      p.data.push_back($urandom);
      p.strb.push_back(urange(0, 3) == 0 ? 4'(urange(0, 15)) : 4'hF);
      if (!p.ok || !in_ram(a + 4 * i)) p.want = SLVERR;
    end
    if (early_last) p.want = SLVERR;
    q.id = 2'(urange(0, 3)); q.a = a; q.beats = beats; q.size = size; q.burst = burst; q.unstable = unstable;
    aw_q.push_back(q);
    for (int i = 0; i < beats; i++) begin
      wbeat_t wb;
      wb.data = p.data[i]; wb.strb = p.strb[i];
      wb.last = (i == beats - 1) || (early_last && i == beats - 2);
      w_q.push_back(wb);
    end
    wp_q.push_back(p);
  endtask

  task automatic dma_write_complete(bit check = 1);
    wpend_t p = wp_q.pop_front();
    logic [3:0] b;
    while (b_q.size() == 0) @(posedge clk);
    b = b_q.pop_front();
    if (check && b[1:0] != p.want) fail($sformatf("write %h x%0d: BRESP %b, expected %b", p.a, p.beats, b[1:0], p.want));
    if (b[1:0] == SLVERR) n_slverr++;
    if (p.ok)
      for (int i = 0; i < p.beats; i++)
        if (in_ram(p.a + 4 * i))
          for (int k = 0; k < 4; k++)
            if (p.strb[i][k]) mem[widx(p.a + 4 * i)][8*k+:8] = p.data[i][8*k+:8];
    n_wbursts++;
    n_wbeats += p.beats;
  endtask

  task automatic dma_write(logic [31:0] a, int beats, logic [2:0] size = 3'd2, logic [1:0] burst = 2'b01,
                           bit early_last = 0, bit unstable = 0, bit check = 1);
    dma_write_issue(a, beats, size, burst, early_last, unstable);
    dma_write_complete(check);
  endtask

  // a batch of read bursts issued back to back (gap 0..max_gap), each checked against the model
  typedef struct {logic [31:0] a; int beats; logic [2:0] size; logic [1:0] burst; logic [1:0] id;} rd_t;
  task automatic dma_read_batch(rd_t rq[$], int max_gap = 2);
    ar_gap_max = max_gap;
    foreach (rq[i]) begin
      areq_t q;
      q.id = rq[i].id; q.a = rq[i].a; q.beats = rq[i].beats; q.size = rq[i].size; q.burst = rq[i].burst;
      q.unstable = 0;
      ar_q.push_back(q);
    end
    foreach (rq[i]) begin
      bit ok = (rq[i].size == 3'd2) && (rq[i].burst == 2'b01);
      for (int j = 0; j < rq[i].beats; j++) begin
        rbeat_t r;
        logic [31:0] a = rq[i].a + 4 * j;
        while (r_q.size() == 0) @(posedge clk);
        r = r_q.pop_front();
        if (r.id != rq[i].id) fail($sformatf("read %h beat %0d: RID %0d, expected %0d", rq[i].a, j, r.id, rq[i].id));
        if (r.last != (j == rq[i].beats - 1)) fail($sformatf("read %h beat %0d: RLAST %0d", rq[i].a, j, r.last));
        if (ok && in_ram(a)) begin
          if (r.resp != OKAY) fail($sformatf("read %h: RRESP %b, expected OKAY", a, r.resp));
          else if (r.data != mem[widx(a)]) fail($sformatf("read %h: %h, model %h", a, r.data, mem[widx(a)]));
        end else begin
          if (r.resp != SLVERR) fail($sformatf("read %h: RRESP %b, expected SLVERR", a, r.resp));
          n_slverr++;
        end
        n_rbeats++;
      end
      n_rbursts++;
    end
  endtask

  // a random burst in the DMA half (4 KB-safe), sometimes out of range or malformed
  function automatic void rand_burst(output logic [31:0] a, output int beats, output logic [2:0] size,
                                     output logic [1:0] burst, input bit allow_err);
    int w = urange(DMA_LO, WORDS - 1);
    int kind = allow_err ? urange(0, 19) : 0;
    beats = urange(0, 3) == 0 ? urange(1, 256) : urange(1, 32);
    size = 3'd2; burst = 2'b01;
    a = BASE + 4 * w;
    if (kind == 1) a = BASE + 4 * (WORDS - urange(1, 8));          // runs off the top: partly out of range
    else if (kind == 2) a = 32'h0002_0000 + 4 * urange(0, 255);   // wholly outside
    else if (kind == 3) size = 3'd1;                               // 16-bit beats: SLVERR
    else if (kind == 4) burst = 2'b00;                             // FIXED: SLVERR
    // keep within the 4 KB page of the start (the checker would flag a crossing)
    if (((a & 32'hFFF) + 4 * beats) > 4096) beats = (4096 - (a & 32'hFFF)) / 4;
    if (beats < 1) beats = 1;
  endfunction

  // ------------------------------------------------ CPU side (MEM stage model)
  task automatic cpu_op(bit we, logic [31:0] a, logic [31:0] d, logic [3:0] be, output logic [31:0] q);
    @(negedge clk);
    c_req = 1'b1; c_we = we; c_addr = a; c_wdata = d; c_be = we ? be : 4'h0;
    do @(posedge clk); while (!c_hit);
    q = c_rdata;
    @(negedge clk);
    c_req = 1'b0; c_we = 1'b0;
  endtask

  task automatic cpu_load_check(logic [31:0] a, string what);
    logic [31:0] q;
    cpu_op(0, a, 32'h0, 4'h0, q);
    n_cpu_ld++;
    if (q != mem[widx(a)]) begin
      n_stale++;
      fail($sformatf("CPU %s load %h: %h, model %h", what, a, q, mem[widx(a)]));
    end
  endtask

  task automatic cpu_store(logic [31:0] a, logic [31:0] d, logic [3:0] be);
    logic [31:0] q;
    cpu_op(1, a, d, be, q);
    for (int k = 0; k < 4; k++) if (be[k]) mem[widx(a)][8*k+:8] = d[8*k+:8];
    n_cpu_st++;
  endtask

  // background CPU traffic: random loads and stores in the CPU half while cpu_run is set
  // (a persistent process, not a forked task: findings P2)
  bit cpu_run, cpu_busy;
  initial begin : cpu_driver
    forever begin
      @(negedge clk);
      while (cpu_run) begin
        logic [31:0] a = BASE + 4 * urange(0, DMA_LO - 1);
        cpu_busy = 1;
        if (urange(0, 1)) cpu_store(a, $urandom, 4'(urange(1, 15)));
        else cpu_load_check(a, "background");
        cpu_busy = 0;
        repeat (urange(0, 2)) @(negedge clk);
      end
    end
  end

  task automatic cpu_stop();
    cpu_run = 0;
    while (cpu_busy) @(negedge clk);
    @(negedge clk);
  endtask

  // ------------------------------------------------ profiles
  task automatic prof_rand(bit mix);
    for (int t = 0; t < n_bursts; t++) begin
      logic [31:0] a; int beats; logic [2:0] sz; logic [1:0] bu;
      rd_t rq[$];
      int nr = urange(1, 4);
      rq.delete();
      for (int i = 0; i < nr; i++) begin
        rd_t r;
        rand_burst(r.a, r.beats, r.size, r.burst, 1);
        r.id = 2'(urange(0, 3));
        rq.push_back(r);
      end
      rand_burst(a, beats, sz, bu, 1);
      if ($test$plusargs("trace")) $display("[%0t] iter %0d: write %h x%0d sz %0d bu %0d, %0d reads", $time, t, a, beats, sz, bu, rq.size());
      if (mix) begin
        // disjoint ranges: write in the upper quarter, reads below it (the order between them is free)
        int w = urange(WORDS * 3 / 4, WORDS - 1);
        a = BASE + 4 * w;
        if (((a & 32'hFFF) + 4 * beats) > 4096) beats = (4096 - (a & 32'hFFF)) / 4;
        if (beats < 1) beats = 1;
        foreach (rq[i]) begin
          rq[i].a = BASE + 4 * urange(DMA_LO, WORDS * 3 / 4 - 1);
          if (widx(rq[i].a) + rq[i].beats > WORDS * 3 / 4) rq[i].beats = WORDS * 3 / 4 - widx(rq[i].a);
          if (((rq[i].a & 32'hFFF) + 4 * rq[i].beats) > 4096) rq[i].beats = (4096 - (rq[i].a & 32'hFFF)) / 4;
          if (rq[i].beats < 1) rq[i].beats = 1;
        end
        // both directions wait at once (round robin); the order between them is free
        dma_write_issue(a, beats, sz, bu);
        dma_read_batch(rq);
        dma_write_complete();
      end else if (urange(0, 1)) dma_write(a, beats, sz, bu);
      else dma_read_batch(rq);
    end
  endtask

  task automatic prof_snoop();
    localparam int BUF = DMA_LO, LEN = 256;
    for (int t = 0; t < n_bursts; t++) begin
      logic [31:0] q;
      // 1. the CPU caches part of the buffer (some words through the alias +16 KB), and stores to some
      for (int i = 0; i < 48; i++) begin
        int w = BUF + urange(0, LEN - 1);
        logic [31:0] a = BASE + 4 * w;
        if (urange(0, 3) == 0) begin
          a = a + 32'h4000;    // alias: same RAM word, different tag
          n_alias++;
        end
        if (urange(0, 4) == 0) cpu_store(a, $urandom, 4'hF);
        else cpu_load_check(a, "pre-DMA");
      end
      repeat (4) @(negedge clk);
      // 2. the DMA reads words the CPU stored (write-through must have reached the RAM)
      begin
        rd_t rq[$];
        rd_t r;
        rq.delete();
        r.a = BASE + 4 * BUF; r.beats = LEN; r.size = 3'd2; r.burst = 2'b01; r.id = 2'd1;
        rq.push_back(r);
        dma_read_batch(rq);
        n_dma_reads_cpu++;
      end
      // 3. the DMA overwrites the buffer in random bursts while the CPU works elsewhere
      cpu_run = 1;
      begin
        int w = BUF;
        while (w < BUF + LEN) begin
          int beats = urange(1, 64);
          if (w + beats > BUF + LEN) beats = BUF + LEN - w;
          dma_write(BASE + 4 * w, beats);
          w += beats;
        end
      end
      cpu_stop();
      // 4. the CPU reads the buffer back, through both addresses
      for (int i = 0; i < LEN; i++) cpu_load_check(BASE + 4 * (BUF + i) + ((i % 4 == 0) ? 32'h4000 : 0), "post-DMA");
    end
  endtask

  task automatic prof_race();
    for (int t = 0; t < n_bursts; t++)
      for (int d = -4; d <= 4; d++) begin
        int w = DMA_LO + urange(0, DMA_LO - 1);
        logic [31:0] a = BASE + 4 * w, q;
        // evict any copy (a load of another word with the same cache index)
        cpu_load_check(BASE + 4 * ((w + 64) % DMA_LO), "evict");
        fork
          begin
            repeat (4 + (d < 0 ? 0 : d)) @(negedge clk);
            cpu_op(0, a, 32'h0, 4'h0, q);       // the racing load: its value is not checked
          end
          begin
            repeat (4 + (d < 0 ? -d : 0)) @(negedge clk);
            w_gap = 0;
            dma_write(a, 1);
          end
        join
        w_gap = 20;
        cpu_load_check(a, $sformatf("after race %0d", d));
        n_race++;
      end
  endtask

  // first and last W / R handshake times (burst profile)
  longint w_first_t = -1, w_last_t, r_first_t = -1, r_last_t;
  always @(posedge clk) if (rst_n) begin
    if (wvalid && wready) begin
      if (w_first_t < 0) w_first_t = $time;
      w_last_t = $time;
    end
    if (rvalid && rready) begin
      if (r_first_t < 0) r_first_t = $time;
      r_last_t = $time;
    end
  end

  task automatic prof_burst();
    rd_t rq[$];
    rq.delete();
    bp_r = 0; bp_b = 0; w_gap = 0;
    repeat (2) @(negedge clk);
    w_first_t = -1;
    dma_write(BASE + 4 * DMA_LO, 256);
    write_cycles = int'((w_last_t - w_first_t) / 10) + 1;
    for (int i = 0; i < 4; i++) begin
      rd_t r;
      r.a = BASE + 4 * (DMA_LO + 64 * i); r.beats = 64; r.size = 3'd2; r.burst = 2'b01; r.id = 2'(i);
      rq.push_back(r);
    end
    r_first_t = -1;
    dma_read_batch(rq, 0);
    read_cycles = int'((r_last_t - r_first_t) / 10) + 1;
    // first to last beat, inclusive: 256 beats in 256 cycles is one beat per cycle
    if (write_cycles != 256) fail($sformatf("256-beat write took %0d cycles", write_cycles));
    if (read_cycles != 256) fail($sformatf("4 chained 64-beat reads took %0d cycles", read_cycles));
  endtask

  task automatic prof_collide();
    // the CPU reads word X in exactly the cycle the DMA writes X: ram.v must report it
    int w = DMA_LO + 5;
    logic [31:0] q;
    w_gap = 0;
    for (int d = 0; d < 6; d++) begin
      cpu_load_check(BASE + 4 * ((w + 64) % DMA_LO), "evict");
      fork
        begin repeat (4 + d % 3) @(negedge clk); cpu_op(0, BASE + 4 * w, 0, 0, q); end
        begin repeat (4) @(negedge clk); dma_write(BASE + 4 * w, 1); end
      join
    end
  endtask

  task automatic prof_break();
    rd_t rq[$];
    rd_t r;
    rq.delete();
    scoreboard = 0;
    case (brk)
      1: dma_write(BASE + 4 * DMA_LO, 8, 3'd2, 2'b01, 1);
      2: dma_write(BASE + 32'h0FF0, 8);                          // crosses 0x0001_1000
      3: fork
           begin r.a = BASE + 4 * DMA_LO; r.beats = 128; r.size = 3'd2; r.burst = 2'b01; r.id = 0;
                 rq.push_back(r); bp_r = 50; dma_read_batch(rq); end
           begin repeat (6) @(negedge clk); dma_write(BASE + 4 * (DMA_LO + 512), 4, 3'd2, 2'b01, 0, 1); end
         join
      4, 6: begin
        r.a = BASE + 4 * DMA_LO; r.beats = 16; r.size = 3'd2; r.burst = 2'b01; r.id = 0;
        rq.push_back(r);
        bp_r = (brk == 4) ? 0 : 30;
        fork
          dma_read_batch(rq);
          if (brk == 4) begin
            // flip RLAST on the 6th beat (RREADY is always high here, so it is accepted)
            repeat (5) begin
              do @(posedge clk); while (!(rvalid && rready));
            end
            @(negedge clk);
            #1 f_rlast_flip = 1;
            @(negedge clk);
            #1 f_rlast_flip = 0;
          end else begin
            // hold RREADY low on a valid beat, then change RDATA before it is accepted
            do @(negedge clk); while (!rvalid);
            #1 rready = 1'b0;
            @(negedge clk);
            #1 begin rready = 1'b0; f_rdata_flip = 1; end
            @(negedge clk);
            #1 f_rdata_flip = 0;
          end
        join
      end
      5: begin
        repeat (3) @(negedge clk);
        f_bvalid_extra = 1;
        @(negedge clk);
        f_bvalid_extra = 0;
      end
      7: begin
        r.a = BASE + 4 * DMA_LO; r.beats = 3; r.size = 3'd2; r.burst = 2'b10; r.id = 0;
        rq.push_back(r);
        dma_read_batch(rq);
      end
      default: $display("[FAIL] unknown +break=%0d", brk);
    endcase
    repeat (20) @(negedge clk);
  endtask

  // ------------------------------------------------ main
  initial begin
    if (!$value$plusargs("seed=%d", seed)) seed = 1;
    if (!$value$plusargs("n=%d", n_bursts)) n_bursts = 200;
    if (!$value$plusargs("profile=%s", profile)) profile = "rand";
    if (!$value$plusargs("break=%d", brk)) brk = 0;
    void'($urandom(seed));
    for (int i = 0; i < WORDS; i++) mem[i] = 32'h0;
    {c_req, c_we} = '0;
    {awid, awaddr, awlen, awsize, awburst, wdata, wstrb, arid, araddr, arlen, arsize, arburst} = '0;
    {c_addr, c_wdata, c_be} = '0;
    {f_rlast_flip, f_bvalid_extra, f_rdata_flip} = '0;
    repeat (3) @(negedge clk);
    rst_n = 1'b1;
    repeat (2) @(negedge clk);
    if (brk != 0) prof_break();
    else case (profile)
      "rand": begin cpu_run = 1; prof_rand(0); cpu_stop(); end
      "mix": begin cpu_run = 1; prof_rand(1); cpu_stop(); end
      "snoop": prof_snoop();
      "race": prof_race();
      "burst": prof_burst();
      "collide": prof_collide();
      default: fail({"unknown profile ", profile});
    endcase
    repeat (10) @(negedge clk);
    if (profile != "race" && profile != "collide" && u_ram.g_dma_port.collisions != 0)
      fail($sformatf("%0d same-word CPU/DMA collisions", u_ram.g_dma_port.collisions));
    if (profile == "collide" && u_ram.g_dma_port.collisions == 0)
      fail("collide: no collision reported");
    else if (profile == "collide") begin
      errors++;   // the expected outcome: the assertion fired
      $display("[FAIL] collide: %0d collisions reported by ram.v (expected)", u_ram.g_dma_port.collisions);
    end
    $display("STATS bursts_w=%0d bursts_r=%0d beats_w=%0d beats_r=%0d slverr=%0d cpu_loads=%0d cpu_stores=%0d snoops=%0d alias=%0d stale=%0d races=%0d collisions=%0d write_cycles=%0d read_cycles=%0d sva_aw=%0d sva_ar=%0d sva_4k_limited=%0d check_failures=%0d assert_failures=%0d",
             n_wbursts, n_rbursts, n_wbeats, n_rbeats, n_slverr, n_cpu_ld, n_cpu_st, n_snoops, n_alias, n_stale,
             n_race, u_ram.g_dma_port.collisions, write_cycles, read_cycles, u_sva.n_aw, u_sva.n_ar,
             u_sva.n_4k_limited, errors, sva_pkg::fail_count);
    if (errors == 0 && sva_pkg::fail_count == 0) $display("RESULT: PASS");
    else $display("RESULT: FAIL (%0d check failures, %0d assertion failures)", errors, sva_pkg::fail_count);
    $finish;
  end

  initial begin
    longint unsigned lim_us;
    if (!$value$plusargs("timeout_us=%d", lim_us)) lim_us = 50000;
    #(lim_us * 1us);
    $display("[FAIL] simulation timeout: port state %0d, r_q %0d, b_q %0d, wvalid %0d arvalid %0d awvalid %0d c_req %0d",
             u_port.state, r_q.size(), b_q.size(), wvalid, arvalid, awvalid, c_req);
    $finish;
  end
endmodule

`default_nettype wire
