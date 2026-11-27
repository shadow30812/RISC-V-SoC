// tb_axi4_dma.sv -- Project 5 Phase 3 bench: rtl/axi4_dma.sv.
//
// One clock. The bench is the CPU (AXI4-Lite register accesses), a
// behavioural AXI4 slave with a word memory (random AWREADY / WREADY /
// ARREADY / BVALID / R-beat timing, an SLVERR region and a DECERR region),
// a random-TREADY sink on the MM2S stream and a random-gap source on the
// S2MM stream. axi4_protocol_sva checks the master port, axis_protocol_sva
// both streams.
//
// Profiles (+profile):
//   mm2s    random transfers (address, 1-1500 beats, burst 1-256, 1-4
//           outstanding, IRQ_EN): every beat equals memory, TLAST exactly on
//           the last one, every burst <= 2^BURST_LOG2 beats, outstanding
//           reads <= MAX_OUTSTANDING, DONE / BUSY / interrupt correct; a third
//           of the transfers queue a second one (NEXT_*), which must follow
//           as its own frame
//   s2mm    random frames into memory: LENGTH = frame (normal), LENGTH >
//           frame (TLAST ends it early), LENGTH < frame (overflow: OVERFLOW,
//           ERROR, DROPPED); memory, ACTUAL_LENGTH and the guard words around
//           the buffer are checked; queued second transfers
//   both    MM2S and S2MM at once on disjoint memory
//   err     transfers that hit the SLVERR / DECERR regions: ERROR, the
//           response code, ERR_ADDR (MM2S: the first failing beat; S2MM: the
//           failing burst), MM2S frame cut with TLAST at the end of the
//           failing burst and later bursts drained; S2MM stops accepting and a
//           new transfer takes the rest of the frame; the channels work after
//   abort   ABORT at a random time: ABORTED, BUSY clears, the stream data is a
//           correct prefix ending on a burst boundary, the channels work after
//   badcfg  misaligned ADDR, LENGTH 0 or > 65535: BAD_CONFIG, ERROR, no bus traffic
//   regs    reset values, read-back, the BURST_LOG2 clamp, W1C, SLVERR for
//           unknown offsets, partial strobes and misaligned addresses
//   mode    MODE changes only when both channels and the routers are idle
//   perf    unthrottled: MM2S 256 beats and S2MM 256 beats at one beat per cycle
//
// Plusargs: +seed +profile +n

`default_nettype none

module tb_axi4_dma;
  localparam logic [1:0] OKAY = 2'b00, SLVERR = 2'b10, DECERR = 2'b11;
  localparam int MEMW = 1 << 16;                       // slave memory: 64 Ki words at 0x0000_0000
  // error regions start off 4 KB boundaries, so a failing beat need not begin a burst (bursts
  // are cut at 4 KB): otherwise a burst-granular ERR_ADDR would pass (mutation finding P15)
  localparam int ERR_LO = 16'hC010, ERR_HI = 16'hC110;  // SLVERR words
  localparam int DEC_LO = 16'hD008, DEC_HI = 16'hD048;  // DECERR words
  // register offsets
  localparam logic [7:0] CTRL = 8'h00, STAT = 8'h04, ADDR = 8'h08, LEN = 8'h0C, NADDR = 8'h10, NLEN = 8'h14,
                         ACT = 8'h18, EADDR = 8'h1C, BCYC = 8'h20, MODE = 8'h80, VER = 8'h84, DROP = 8'h88;
  localparam logic [7:0] MM = 8'h00, SM = 8'h40;

  int unsigned seed, n_iter;
  string profile;
  logic clk = 1'b0;
  always #5 clk = ~clk;
  logic rst_n = 1'b0;

  // ------------------------------------------------ DUT signals
  logic [7:0]  l_awaddr, l_araddr;
  logic [2:0]  l_awprot = 3'b0, l_arprot = 3'b0;
  logic        l_awvalid, l_awready, l_wvalid, l_wready, l_bvalid, l_bready, l_arvalid, l_arready, l_rvalid, l_rready;
  logic [31:0] l_wdata, l_rdata;
  logic [3:0]  l_wstrb;
  logic [1:0]  l_bresp, l_rresp;
  logic [1:0]  awid, bid, arid, rid;
  logic [31:0] awaddr, wdata, araddr, rdata;
  logic [7:0]  awlen, arlen;
  logic [2:0]  awsize, arsize;
  logic [1:0]  awburst, arburst, bresp, rresp;
  logic        awvalid, awready, wvalid, wready, wlast, bvalid, bready, arvalid, arready, rvalid, rready, rlast;
  logic [3:0]  wstrb;
  logic [31:0] mtdata, stdata;
  logic        mtlast, mtvalid, mtready, stlast, stvalid, stready;
  logic        irq_mm2s, irq_s2mm, irq_err, mode_dma, route_idle;

  axi4_dma u_dut (
      .clk(clk), .rst_n(rst_n),
      .s_axil_awaddr(l_awaddr), .s_axil_awprot(l_awprot), .s_axil_awvalid(l_awvalid), .s_axil_awready(l_awready),
      .s_axil_wdata(l_wdata), .s_axil_wstrb(l_wstrb), .s_axil_wvalid(l_wvalid), .s_axil_wready(l_wready),
      .s_axil_bresp(l_bresp), .s_axil_bvalid(l_bvalid), .s_axil_bready(l_bready),
      .s_axil_araddr(l_araddr), .s_axil_arprot(l_arprot), .s_axil_arvalid(l_arvalid), .s_axil_arready(l_arready),
      .s_axil_rdata(l_rdata), .s_axil_rresp(l_rresp), .s_axil_rvalid(l_rvalid), .s_axil_rready(l_rready),
      .m_axi_awid(awid), .m_axi_awaddr(awaddr), .m_axi_awlen(awlen), .m_axi_awsize(awsize),
      .m_axi_awburst(awburst), .m_axi_awvalid(awvalid), .m_axi_awready(awready),
      .m_axi_wdata(wdata), .m_axi_wstrb(wstrb), .m_axi_wlast(wlast), .m_axi_wvalid(wvalid), .m_axi_wready(wready),
      .m_axi_bid(bid), .m_axi_bresp(bresp), .m_axi_bvalid(bvalid), .m_axi_bready(bready),
      .m_axi_arid(arid), .m_axi_araddr(araddr), .m_axi_arlen(arlen), .m_axi_arsize(arsize),
      .m_axi_arburst(arburst), .m_axi_arvalid(arvalid), .m_axi_arready(arready),
      .m_axi_rid(rid), .m_axi_rdata(rdata), .m_axi_rresp(rresp), .m_axi_rlast(rlast), .m_axi_rvalid(rvalid),
      .m_axi_rready(rready),
      .m_axis_tdata(mtdata), .m_axis_tlast(mtlast), .m_axis_tvalid(mtvalid), .m_axis_tready(mtready),
      .s_axis_tdata(stdata), .s_axis_tlast(stlast), .s_axis_tvalid(stvalid), .s_axis_tready(stready),
      .irq_mm2s_done(irq_mm2s), .irq_s2mm_done(irq_s2mm), .irq_error(irq_err),
      .mode_dma(mode_dma), .route_idle(route_idle));

  axi4_protocol_sva #(.ID_W(2), .MAX_READS(4), .MAX_WRITES(1), .NAME("dma_m")) u_sva (
      .clk(clk), .rst_n(rst_n),
      .awid(awid), .awaddr(awaddr), .awlen(awlen), .awsize(awsize), .awburst(awburst), .awvalid(awvalid),
      .awready(awready), .wdata(wdata), .wstrb(wstrb), .wlast(wlast), .wvalid(wvalid), .wready(wready),
      .bid(bid), .bresp(bresp), .bvalid(bvalid), .bready(bready),
      .arid(arid), .araddr(araddr), .arlen(arlen), .arsize(arsize), .arburst(arburst), .arvalid(arvalid),
      .arready(arready), .rid(rid), .rdata(rdata), .rresp(rresp), .rlast(rlast), .rvalid(rvalid), .rready(rready));
  axil_protocol_sva #(.ADDR_W(8), .MAX_OUTSTANDING(2), .NAME("dma_regs")) u_sva_l (
      .clk(clk), .rst_n(rst_n), .awaddr(l_awaddr), .awprot(l_awprot), .awvalid(l_awvalid), .awready(l_awready),
      .wdata(l_wdata), .wstrb(l_wstrb), .wvalid(l_wvalid), .wready(l_wready), .bresp(l_bresp), .bvalid(l_bvalid),
      .bready(l_bready), .araddr(l_araddr), .arprot(l_arprot), .arvalid(l_arvalid), .arready(l_arready),
      .rdata(l_rdata), .rresp(l_rresp), .rvalid(l_rvalid), .rready(l_rready));
  axis_protocol_sva #(.W(32), .NAME("mm2s")) u_sva_m (.clk(clk), .rst_n(rst_n), .tvalid(mtvalid), .tready(mtready),
      .tdata(mtdata), .tlast(mtlast));
  axis_protocol_sva #(.W(32), .NAME("s2mm")) u_sva_s (.clk(clk), .rst_n(rst_n), .tvalid(stvalid), .tready(stready),
      .tdata(stdata), .tlast(stlast));

  // ------------------------------------------------ bookkeeping
  int errors, n_xfer_m, n_xfer_s, n_beats_m, n_beats_s, n_queued, n_err, n_abort, n_ovf, n_badcfg, n_regs;
  int max_out_seen, n_bursts_r, n_bursts_w, perf_m_cycles, perf_s_cycles;
  int p_rdy = 80, p_sink = 75, p_src = 80;            // ready / valid probabilities (%)
  int cur_bl_m = 8, cur_bl_s = 8, cur_maxout = 4;      // the configuration under test (burst-length checks)

  task automatic fail(string msg);
    errors++;
    if (errors <= 25) $display("[FAIL] t=%0t: %s", $time, msg);
  endtask
  function automatic int urange(int lo, int hi);
    return lo + int'($urandom % (hi - lo + 1));
  endfunction
  function automatic logic [1:0] region_resp(logic [31:0] a);
    int w = int'(a[17:2]);
    if (w >= ERR_LO && w < ERR_HI) return SLVERR;
    if (w >= DEC_LO && w < DEC_HI) return DECERR;
    return OKAY;
  endfunction
  // the RTL's burst split (docs/dma_design.md 5.3), for predicting burst boundaries
  function automatic int burst_len(logic [31:0] a, int left, int bl);
    int to_4k = (4096 - int'(a[11:0])) / 4;
    int b = 1 << bl;
    if (left < b) b = left;
    if (to_4k < b) b = to_4k;
    return b;
  endfunction

  // ------------------------------------------------ AXI4 slave model
  logic [31:0] mem [MEMW];
  typedef struct {logic [31:0] a; int beats;} req_t;
  req_t aw_q[$], ar_q[$];
  logic [1:0] b_q[$];
  int w_beat;                 // beat index in the current write burst
  logic [1:0] w_resp;
  int rd_open;                // AR accepted, last R beat not yet taken

  always @(negedge clk) begin
    awready <= urange(1, 100) <= p_rdy;
    wready  <= urange(1, 100) <= p_rdy;
    arready <= urange(1, 100) <= p_rdy;
  end
  always @(posedge clk) if (rst_n) begin
    if (awvalid && awready) begin
      begin req_t r; r.a = awaddr; r.beats = int'(awlen) + 1; aw_q.push_back(r); end
      n_bursts_w++;
      if (int'(awlen) + 1 > (1 << cur_bl_s)) fail($sformatf("write burst of %0d beats, BURST_LOG2 %0d", awlen + 1, cur_bl_s));
      if (awid != 2'd1) fail($sformatf("S2MM AWID %0d", awid));
    end
    if (wvalid && wready) begin
      if (aw_q.size() == 0) fail("W beat before its AW (legal AXI, but this DMA never does it)");
      else begin
        logic [31:0] a = aw_q[0].a + 4 * w_beat;
        logic [1:0] r = region_resp(a);
        if (r == OKAY) begin
          for (int k = 0; k < 4; k++) if (wstrb[k]) mem[a[17:2]][8*k+:8] = wdata[8*k+:8];
        end else if (w_resp == OKAY) w_resp = r;
        if (wlast != (w_beat == aw_q[0].beats - 1)) fail($sformatf("WLAST %0d on beat %0d of %0d", wlast, w_beat, aw_q[0].beats));
        w_beat++;
        if (w_beat == aw_q[0].beats) begin
          b_q.push_back(w_resp);
          void'(aw_q.pop_front());
          w_beat = 0;
          w_resp = OKAY;
        end
      end
    end
    if (arvalid && arready) begin
      begin req_t r; r.a = araddr; r.beats = int'(arlen) + 1; ar_q.push_back(r); end
      if ($test$plusargs("trace")) $display("[%0t] AR %h x%0d", $time, araddr, arlen + 1);
      n_bursts_r++;
      rd_open++;
      if (rd_open > max_out_seen) max_out_seen = rd_open;
      if (rd_open > cur_maxout) fail($sformatf("%0d reads outstanding, MAX_OUTSTANDING %0d", rd_open, cur_maxout));
      if (int'(arlen) + 1 > (1 << cur_bl_m)) fail($sformatf("read burst of %0d beats, BURST_LOG2 %0d", arlen + 1, cur_bl_m));
      if (arid != 2'd0) fail($sformatf("MM2S ARID %0d", arid));
    end
    if (rvalid && rready && rlast) rd_open--;
    if ($test$plusargs("trace") && rvalid && rready)
      $display("[%0t] R resp %b last %0d | tvalid %0d tlast %0d drain %0d out %0d stop %0d", $time, rresp, rlast,
               mtvalid, mtlast, u_dut.ms_drain, u_dut.mi_out, u_dut.mi_stop);
  end
  initial begin : b_driver
    bvalid = 1'b0; bid = 2'd1; bresp = OKAY;
    forever begin
      @(negedge clk);
      if (b_q.size() == 0 || urange(1, 100) > p_rdy) continue;
      bvalid = 1'b1; bresp = b_q.pop_front();
      do @(posedge clk); while (!bready);
      @(negedge clk);
      bvalid = 1'b0;
    end
  end
  initial begin : r_driver
    rvalid = 1'b0; rid = 2'd0; rlast = 1'b0; rdata = '0; rresp = OKAY;
    @(negedge clk);
    forever begin
      req_t q;
      // at a falling edge here: the next burst may start in this cycle (no gap between bursts)
      if (ar_q.size() == 0) begin
        @(negedge clk);
        continue;
      end
      q = ar_q[0];
      for (int i = 0; i < q.beats; i++) begin
        logic [31:0] a = q.a + 4 * i;
        while (urange(1, 100) > p_rdy) begin
          rvalid = 1'b0;
          @(negedge clk);
        end
        rvalid = 1'b1;
        rresp = region_resp(a);
        rdata = (rresp == OKAY) ? mem[a[17:2]] : 32'hDEAD_BEEF;
        rlast = (i == q.beats - 1);
        do @(posedge clk); while (!rready);
        // the next beat (or a gap) is driven at the next falling edge
        @(negedge clk);
        rvalid = 1'b0;
      end
      rlast = 1'b0;
      void'(ar_q.pop_front());
    end
  end

  // ------------------------------------------------ streams
  typedef struct packed {logic [31:0] d; logic last;} beat_t;
  beat_t sink_q[$], src_q[$];
  always @(negedge clk) mtready <= urange(1, 100) <= p_sink;
  always @(posedge clk) if (rst_n && mtvalid && mtready) sink_q.push_back(beat_t'({mtdata, mtlast}));
  initial begin : src_driver
    stvalid = 1'b0; stlast = 1'b0; stdata = '0;
    forever begin
      beat_t b;
      @(negedge clk);
      if (src_q.size() == 0 || urange(1, 100) > p_src) begin
        stvalid = 1'b0;
        stlast = 1'b0;
        continue;
      end
      b = src_q.pop_front();
      stvalid = 1'b1; stdata = b.d; stlast = b.last;
      do @(posedge clk); while (!stready);
    end
  end
  int n_src_taken;
  always @(posedge clk) if (rst_n && stvalid && stready) n_src_taken++;

  // ------------------------------------------------ AXI4-Lite master
  task automatic reg_wr(logic [7:0] a, logic [31:0] d, logic [3:0] s = 4'hF, logic [1:0] want = OKAY);
    bit aw_done = 0, w_done = 0;
    @(negedge clk);
    l_awaddr = a; l_wdata = d; l_wstrb = s; l_awvalid = 1'b1; l_wvalid = 1'b1; l_bready = 1'b1;
    do begin
      @(posedge clk);
      if (l_awvalid && l_awready) aw_done = 1;
      if (l_wvalid && l_wready) w_done = 1;
      @(negedge clk);
      if (aw_done) l_awvalid = 1'b0;
      if (w_done) l_wvalid = 1'b0;
    end while (!(aw_done && w_done));
    while (!l_bvalid) @(posedge clk);
    if (l_bresp != want) fail($sformatf("register write %h <= %h (strb %h): BRESP %b, expected %b", a, d, s, l_bresp, want));
    @(negedge clk);
    l_bready = 1'b0;
    n_regs++;
  endtask
  task automatic reg_rd(logic [7:0] a, output logic [31:0] d, input logic [1:0] want = OKAY);
    @(negedge clk);
    l_araddr = a; l_arvalid = 1'b1; l_rready = 1'b1;
    do @(posedge clk); while (!l_arready);
    @(negedge clk);
    l_arvalid = 1'b0;
    while (!l_rvalid) @(posedge clk);
    d = l_rdata;
    if (l_rresp != want) fail($sformatf("register read %h: RRESP %b, expected %b", a, l_rresp, want));
    @(negedge clk);
    l_rready = 1'b0;
    n_regs++;
  endtask
  function automatic logic [31:0] ctrl(int bl, int maxout = 4, bit irq = 0, bit start = 0, bit queue = 0, bit abort = 0);
    return {22'b0, 2'(maxout - 1), 4'(bl), queue, irq, abort, start};
  endfunction
  task automatic wait_idle(logic [7:0] ch, output logic [31:0] st, input int limit = 200000);
    int k = 0;
    do begin
      reg_rd(ch + STAT, st);
      k++;
    end while (st[0] && k < limit);
    if (st[0]) fail($sformatf("channel %h still busy", ch));
  endtask

  // ------------------------------------------------ helpers
  function automatic logic [31:0] waddr(int w);
    return 32'(w) << 2;
  endfunction

  // expected MM2S frame: data of [a, a + len); returns the beats taken from the sink
  task automatic check_mm2s_frame(logic [31:0] a, int len, string what);
    for (int i = 0; i < len; i++) begin
      beat_t b;
      int k = 0;
      while (sink_q.size() == 0 && k < 100000) begin @(posedge clk); k++; end
      if (sink_q.size() == 0) begin fail($sformatf("%s: stream ended after %0d of %0d beats", what, i, len)); return; end
      b = sink_q.pop_front();
      if (b.d != mem[(a[17:2] + i) % MEMW]) fail($sformatf("%s beat %0d: %h, memory %h", what, i, b.d, mem[(a[17:2] + i) % MEMW]));
      if (b.last != (i == len - 1)) fail($sformatf("%s beat %0d of %0d: TLAST %0d", what, i, len, b.last));
    end
  endtask

  // pick a buffer of `len` words in [lo, hi) words, avoiding the error regions
  function automatic int pick_buf(int len, int lo, int hi);
    for (int t = 0; t < 1000; t++) begin
      int w = urange(lo, hi - len);
      if ((w + len <= ERR_LO || w >= DEC_HI) && !(w < DEC_HI && w + len > ERR_LO)) return w;
    end
    return lo;
  endfunction

  // ------------------------------------------------ profiles
  task automatic run_mm2s(int lo, int hi, bit check_now = 1);
    logic [31:0] st;
    int len = urange(0, 3) == 0 ? urange(1, 1500) : urange(1, 300);
    int w = pick_buf(len, lo, hi);
    int bl = urange(0, 8), mo = urange(1, 4);
    bit irq = urange(0, 1), q = urange(0, 2) == 0;
    int len2 = urange(1, 200), w2 = pick_buf(len2, lo, hi);
    cur_bl_m = bl; cur_maxout = mo;
    reg_wr(MM + ADDR, waddr(w));
    reg_wr(MM + LEN, len);
    reg_wr(MM + CTRL, ctrl(bl, mo, irq, 1));
    if (q) begin
      reg_wr(MM + NADDR, waddr(w2));
      reg_wr(MM + NLEN, len2);
      reg_wr(MM + CTRL, ctrl(bl, mo, irq, 0, 1));
      n_queued++;
    end
    if (!check_now) return;
    check_mm2s_frame(waddr(w), len, "MM2S");
    if (q) check_mm2s_frame(waddr(w2), len2, "MM2S queued");
    wait_idle(MM, st);
    if (!st[1] || st[2]) fail($sformatf("MM2S status %h after a transfer (DONE, no ERROR expected)", st));
    if (irq_mm2s != irq) fail($sformatf("irq_mm2s_done %0d with IRQ_EN %0d", irq_mm2s, irq));
    reg_wr(MM + STAT, 32'h2);                       // clear DONE
    if (irq_mm2s) fail("irq_mm2s_done still high after DONE was cleared");
    n_xfer_m += 1 + q;
    n_beats_m += len + (q ? len2 : 0);
  endtask

  task automatic run_s2mm(int lo, int hi, bit check_now = 1);
    logic [31:0] st, act, drop0, drop1;
    int frame = urange(0, 3) == 0 ? urange(1, 1500) : urange(1, 300);
    int kind = urange(0, 9);          // 0..6 exact, 7..8 LENGTH > frame, 9 overflow
    int len = kind <= 6 ? frame : (kind <= 8 ? frame + urange(1, 50) : (frame > 1 ? urange(1, frame - 1) : 1));
    int expect_act = (len < frame) ? len : frame;
    // the two buffers come from disjoint halves of [lo, hi), so neither can touch the other's guards
    int w = pick_buf(len + 2, lo, (lo + hi) / 2) + 1;
    int bl = urange(0, 8);
    bit irq = urange(0, 1), q = urange(0, 3) == 0 && kind <= 8;
    int frame2 = urange(1, 200), w2 = pick_buf(frame2 + 2, (lo + hi) / 2, hi) + 1;
    logic [31:0] data[$], data2[$];
    data.delete(); data2.delete();
    if (len < frame) n_ovf++;
    cur_bl_s = bl;
    mem[w - 1] = 32'hA5A5_0001; mem[w + len] = 32'hA5A5_0002;      // guard words
    for (int i = 0; i < frame; i++) data.push_back($urandom);
    for (int i = 0; i < frame2; i++) data2.push_back($urandom);
    reg_rd(DROP, drop0);
    reg_wr(SM + ADDR, waddr(w));
    reg_wr(SM + LEN, len);
    reg_wr(SM + CTRL, ctrl(bl, 4, irq, 1));
    if (q) begin
      mem[w2 - 1] = 32'hA5A5_0003; mem[w2 + frame2] = 32'hA5A5_0004;
      reg_wr(SM + NADDR, waddr(w2));
      reg_wr(SM + NLEN, frame2);
      reg_wr(SM + CTRL, ctrl(bl, 4, irq, 0, 1));
      n_queued++;
    end
    foreach (data[i]) src_q.push_back(beat_t'({data[i], i == frame - 1}));
    if (q) foreach (data2[i]) src_q.push_back(beat_t'({data2[i], i == frame2 - 1}));
    if (!check_now) return;
    wait_idle(SM, st);
    while (src_q.size() != 0 || stvalid) @(posedge clk);   // overflow: the rest of the frame is dropped
    repeat (4) @(posedge clk);
    reg_rd(SM + STAT, st);
    reg_rd(SM + ACT, act);
    if (q) begin
      if (act != frame2) fail($sformatf("S2MM queued ACTUAL_LENGTH %0d, expected %0d", act, frame2));
      for (int i = 0; i < frame2; i++)
        if (mem[w2 + i] != data2[i]) fail($sformatf("S2MM queued word %0d: %h, sent %h", i, mem[w2 + i], data2[i]));
      if (mem[w2 - 1] != 32'hA5A5_0003 || mem[w2 + frame2] != 32'hA5A5_0004) fail("S2MM queued: guard word overwritten");
    end else if (act != expect_act) fail($sformatf("S2MM ACTUAL_LENGTH %0d, expected %0d (frame %0d, LENGTH %0d)", act, expect_act, frame, len));
    for (int i = 0; i < expect_act; i++)
      if (mem[w + i] != data[i]) fail($sformatf("S2MM word %0d: %h, sent %h", i, mem[w + i], data[i]));
    if (mem[w - 1] != 32'hA5A5_0001 || mem[w + len] != 32'hA5A5_0002) fail("S2MM: guard word overwritten");
    if (len < frame) begin
      reg_rd(DROP, drop1);
      if (!st[7] || !st[2]) fail($sformatf("S2MM overflow: status %h, OVERFLOW and ERROR expected", st));
      if (drop1 - drop0 != frame - len) fail($sformatf("DROPPED grew by %0d, expected %0d", drop1 - drop0, frame - len));
      reg_wr(SM + STAT, 32'h86);
    end else begin
      if (!st[1] || st[2]) fail($sformatf("S2MM status %h after a transfer (DONE, no ERROR expected)", st));
      if (irq_s2mm != irq) fail($sformatf("irq_s2mm_done %0d with IRQ_EN %0d", irq_s2mm, irq));
      reg_wr(SM + STAT, 32'h2);
    end
    n_xfer_s += 1 + q;
    n_beats_s += expect_act + (q ? frame2 : 0);
  endtask

  task automatic prof_err();
    logic [31:0] st, ea, act;
    for (int t = 0; t < n_iter; t++) begin
      // MM2S over an error region
      bit dec = urange(0, 1);
      int lo = dec ? DEC_LO : ERR_LO;
      int len = urange(20, 400);
      int w = lo - urange(1, len - 1);         // starts before the region, runs into it
      int bl = urange(0, 6), mo = urange(1, 4);
      int first_bad = lo - w;                  // beat index of the first failing word
      int cut = 0;
      // the stream ends at the end of the burst holding the first failing beat
      begin
        int a = w, left = len;
        while (cut <= first_bad) begin
          int b = burst_len(waddr(a), left, bl);
          cut += b; a += b; left -= b;
        end
      end
      cur_bl_m = bl; cur_maxout = mo;
      reg_wr(MM + ADDR, waddr(w));
      reg_wr(MM + LEN, len);
      if ($test$plusargs("trace")) $display("[%0t] err test: w %h len %0d bl %0d mo %0d first_bad %0d cut %0d", $time, waddr(w), len, bl, mo, first_bad, cut);
      reg_wr(MM + CTRL, ctrl(bl, mo, 1, 1));
      wait_idle(MM, st);
      repeat (20) @(posedge clk);
      if (sink_q.size() != cut) fail($sformatf("MM2S error: %0d beats on the stream, expected %0d", sink_q.size(), cut));
      for (int i = 0; i < sink_q.size(); i++) begin
        if (i < first_bad && sink_q[i].d != mem[w + i]) fail($sformatf("MM2S error: beat %0d data", i));
        if (sink_q[i].last != (i == cut - 1)) fail($sformatf("MM2S error: TLAST on beat %0d of %0d", i, cut));
      end
      sink_q.delete();
      reg_rd(MM + EADDR, ea);
      if (!st[2] || st[1] || st[5:4] != (dec ? DECERR : SLVERR)) fail($sformatf("MM2S error status %h", st));
      if (ea != waddr(lo)) fail($sformatf("MM2S ERR_ADDR %h, expected %h", ea, waddr(lo)));
      if (!irq_err) fail("irq_error low after an MM2S error with IRQ_EN");
      reg_wr(MM + STAT, 32'h6);
      n_err++;
      // S2MM into an error region: the failing burst's address; a new transfer takes the rest
      begin
        int frame = urange(40, 400);
        int ws = lo - urange(1, frame - 1);
        int blk = urange(0, 6);
        int fb = 0;           // first address of the burst holding the first failing word
        logic [31:0] drop0;
        begin
          int a = ws, left = frame;
          while (a + burst_len(waddr(a), left, blk) <= lo) begin
            int b = burst_len(waddr(a), left, blk);
            a += b; left -= b;
          end
          fb = a;
        end
        cur_bl_s = blk;
        reg_wr(SM + ADDR, waddr(ws));
        reg_wr(SM + LEN, frame);
        reg_wr(SM + CTRL, ctrl(blk, 4, 1, 1));
        n_src_taken = 0;
        for (int i = 0; i < frame; i++) src_q.push_back(beat_t'({$urandom, i == frame - 1}));
        wait_idle(SM, st);
        reg_rd(SM + EADDR, ea);
        if (!st[2] || st[5:4] != (dec ? DECERR : SLVERR)) fail($sformatf("S2MM error status %h", st));
        if (ea != waddr(fb)) fail($sformatf("S2MM ERR_ADDR %h, expected %h (burst start)", ea, waddr(fb)));
        reg_wr(SM + STAT, 32'h6);
        // the rest of the frame waits on the stream: a new transfer drains it (ends at TLAST)
        if (src_q.size() != 0 || stvalid) begin
          int rest = frame - n_src_taken;
          int wd = pick_buf(rest + 1, 16'h1000, 16'h8000);
          cur_bl_s = 4;
          reg_wr(SM + ADDR, waddr(wd));
          reg_wr(SM + LEN, 65535);
          reg_wr(SM + CTRL, ctrl(4, 4, 0, 1));
          wait_idle(SM, st);
          reg_rd(SM + ACT, act);
          if (act != rest) fail($sformatf("S2MM drain after error: ACTUAL_LENGTH %0d, expected %0d", act, rest));
          reg_wr(SM + STAT, 32'h6);
        end
        n_err++;
      end
      // both channels still work
      run_mm2s(16'h1000, 16'h8000);
      run_s2mm(16'h1000, 16'h8000);
    end
  endtask

  task automatic prof_abort();
    logic [31:0] st, act;
    for (int t = 0; t < n_iter; t++) begin
      // MM2S: abort a transfer that cannot finish first (>= 600 beats at <= 1 beat per cycle, the abort
      // within 200 cycles); half the runs throttle the stream, so beats are often held at the abort
      int len = urange(600, 1500), bl = urange(0, 6), mo = urange(1, 4);
      int w = pick_buf(len, 16'h1000, 16'h8000);
      int got;
      cur_bl_m = bl; cur_maxout = mo;
      sink_q.delete();
      p_sink = urange(0, 1) ? 25 : 75;
      reg_wr(MM + ADDR, waddr(w));
      reg_wr(MM + LEN, len);
      reg_wr(MM + CTRL, ctrl(bl, mo, 0, 1));
      repeat (urange(0, 200)) @(posedge clk);
      reg_wr(MM + CTRL, ctrl(bl, mo, 0, 0, 0, 1));
      wait_idle(MM, st);
      p_sink = 75;
      repeat (20) @(posedge clk);
      got = sink_q.size();
      if (!st[6] || st[1]) fail($sformatf("MM2S abort: status %h, ABORTED (not DONE) expected", st));
      if (got >= len) fail($sformatf("MM2S abort: the whole transfer (%0d beats) was emitted", got));
      begin
        int a = w, left = len, edge_ok = (got == 0);
        while (left > 0 && !edge_ok) begin
          int b = burst_len(waddr(a), left, bl);
          a += b; left -= b;
          if (a - w == got) edge_ok = 1;
        end
        if (!edge_ok) fail($sformatf("MM2S abort: %0d beats, not a burst boundary", got));
        for (int i = 0; i < got; i++) begin
          if (sink_q[i].d != mem[w + i]) fail($sformatf("MM2S abort: beat %0d data", i));
          if (sink_q[i].last && i != got - 1) fail($sformatf("MM2S abort: TLAST on beat %0d of %0d", i, got));
        end
      end
      sink_q.delete();
      reg_wr(MM + STAT, 32'h46);
      n_abort++;
      // S2MM: abort while a frame streams in, then drain the rest with a new transfer
      begin
        // a frame that cannot complete before the abort (>= 600 beats, abort within 300 cycles)
        int frame = urange(600, 1500), bls = urange(0, 6);
        int ws = pick_buf(frame + 2, 16'h1000, 16'h8000) + 1;
        logic [31:0] data[$], orig[$];
        int k;
        data.delete(); orig.delete();
        cur_bl_s = bls;
        n_src_taken = 0;
        for (int i = 0; i < frame; i++) begin
          data.push_back($urandom);
          orig.push_back(mem[ws + i]);
        end
        reg_wr(SM + ADDR, waddr(ws));
        reg_wr(SM + LEN, frame);
        reg_wr(SM + CTRL, ctrl(bls, 4, 0, 1));
        foreach (data[i]) src_q.push_back(beat_t'({data[i], i == frame - 1}));
        repeat (urange(0, 300)) @(posedge clk);
        reg_wr(SM + CTRL, ctrl(bls, 4, 0, 0, 0, 1));
        wait_idle(SM, st);
        if (!st[6] || st[1]) fail($sformatf("S2MM abort: status %h, ABORTED (not DONE) expected", st));
        // memory holds a prefix of the frame that ends on a burst boundary, the original data after it
        k = 0;
        while (k < frame && mem[ws + k] == data[k]) k++;
        for (int i = k; i < frame; i++)
          if (mem[ws + i] != orig[i]) begin
            fail($sformatf("S2MM abort: word %0d written after the prefix of %0d", i, k));
            break;
          end
        if (k != frame) begin
          int a = ws, left = frame, edge_ok = (k == 0);
          while (left > 0 && !edge_ok) begin
            int b = burst_len(waddr(a), left, bls);
            a += b; left -= b;
            if (a - ws == k) edge_ok = 1;
          end
          if (!edge_ok) fail($sformatf("S2MM abort: %0d words written, not a burst boundary", k));
        end
        reg_wr(SM + STAT, 32'h46);
        if (src_q.size() != 0 || stvalid) begin
          int rest = frame - n_src_taken;
          int wd = pick_buf(rest + 1, 16'h1000, 16'h8000);
          cur_bl_s = 4;
          reg_wr(SM + ADDR, waddr(wd));
          reg_wr(SM + LEN, 65535);
          reg_wr(SM + CTRL, ctrl(4, 4, 0, 1));
          wait_idle(SM, st);
          reg_rd(SM + ACT, act);
          if (act != rest) fail($sformatf("S2MM drain after abort: ACTUAL_LENGTH %0d, expected %0d", act, rest));
          for (int i = 0; i < rest; i++)
            if (mem[wd + i] != data[frame - rest + i]) fail($sformatf("S2MM drain after abort: word %0d", i));
          reg_wr(SM + STAT, 32'h46);
        end
        n_abort++;
      end
      run_mm2s(16'h1000, 16'h8000);
      run_s2mm(16'h1000, 16'h8000);
    end
  endtask

  task automatic prof_badcfg();
    logic [31:0] st;
    int nb_r = n_bursts_r, nb_w = n_bursts_w;
    logic [31:0] a [3] = '{32'h0000_1002, 32'h0000_1000, 32'h0000_1000};
    int l [3] = '{16, 0, 65536};
    for (int ch = 0; ch < 2; ch++)
      for (int k = 0; k < 3; k++) begin
        logic [7:0] b = ch ? SM : MM;
        reg_wr(b + ADDR, a[k]);
        reg_wr(b + LEN, l[k]);
        reg_wr(b + CTRL, ctrl(4, 4, 0, 1));
        repeat (5) @(posedge clk);
        reg_rd(b + STAT, st);
        if (st[0] || !st[8] || !st[2]) fail($sformatf("bad config %0d on %s: status %h", k, ch ? "S2MM" : "MM2S", st));
        reg_wr(b + STAT, 32'h106);
        n_badcfg++;
      end
    if (n_bursts_r != nb_r || n_bursts_w != nb_w) fail("bad configuration started bus traffic");
  endtask

  task automatic prof_regs();
    logic [31:0] d;
    // reset values
    reg_rd(MM + CTRL, d); if (d != {22'b0, 2'd3, 4'd4, 4'b0}) fail($sformatf("MM2S CONTROL reset %h", d));
    reg_rd(SM + CTRL, d); if (d != {22'b0, 2'd0, 4'd4, 4'b0}) fail($sformatf("S2MM CONTROL reset %h", d));
    reg_rd(MM + STAT, d); if (d != 0) fail($sformatf("MM2S STATUS reset %h", d));
    reg_rd(VER, d); if (d != 32'h0002_0000) fail($sformatf("VERSION %h", d));
    reg_rd(MODE, d); if (d != 0) fail($sformatf("MODE reset %h", d));
    // read-back
    for (int ch = 0; ch < 2; ch++) begin
      logic [7:0] b = ch ? SM : MM;
      logic [31:0] v = $urandom & 32'hFFFF_FFFC;
      reg_wr(b + NADDR, v); reg_rd(b + NADDR, d); if (d != v) fail("NEXT_ADDR read-back");
      reg_wr(b + NLEN, 32'd77); reg_rd(b + NLEN, d); if (d != 77) fail("NEXT_LENGTH read-back");
      reg_wr(b + ADDR, v); reg_rd(b + ADDR, d); if (d != v) fail("ADDR read-back");
      reg_wr(b + LEN, 32'd99); reg_rd(b + LEN, d); if (d != 99) fail("LENGTH read-back");
      reg_wr(b + CTRL, ctrl(15, 2, 1)); reg_rd(b + CTRL, d);
      if (d[7:4] != 8 || d[2] != 1) fail($sformatf("CONTROL clamp / IRQ_EN: %h", d));
      if (ch == 0 && d[9:8] != 1) fail($sformatf("MM2S MAX_OUTSTANDING read-back %h", d));
      reg_wr(b + CTRL, ctrl(4, 4, 0));
    end
    // read-only registers accept writes and ignore them
    reg_wr(MM + ACT, 32'h1234); reg_rd(MM + ACT, d); if (d != 0) fail("ACTUAL_LENGTH is writable");
    reg_wr(VER, 32'h0); reg_rd(VER, d); if (d != 32'h0002_0000) fail("VERSION is writable");
    // SLVERR
    reg_rd(8'h28, d, SLVERR); reg_rd(8'h7C, d, SLVERR); reg_rd(8'h8C, d, SLVERR); reg_rd(8'hFC, d, SLVERR);
    reg_rd(8'h02, d, SLVERR);
    reg_wr(8'h28, 0, 4'hF, SLVERR); reg_wr(8'hC0, 0, 4'hF, SLVERR); reg_wr(MM + LEN, 5, 4'h3, SLVERR);
    reg_rd(MM + LEN, d); if (d != 99) fail("a partial-strobe write changed LENGTH");
  endtask

  task automatic prof_mode();
    logic [31:0] d, st;
    route_idle = 1'b0;
    reg_wr(MODE, 1); reg_rd(MODE, d);
    if (d != 32'h2) fail($sformatf("MODE with the routers busy: %h, expected refused (MODE_ERR)", d));
    reg_wr(MODE, 2); reg_rd(MODE, d); if (d != 0) fail("MODE_ERR is not write-1-to-clear");
    route_idle = 1'b1;
    reg_wr(MODE, 1); reg_rd(MODE, d); if (d != 1 || !mode_dma) fail($sformatf("MODE switch while idle: %h", d));
    // busy channel: refused
    reg_wr(MM + ADDR, waddr(16'h2000)); reg_wr(MM + LEN, 1000); p_sink = 5;
    reg_wr(MM + CTRL, ctrl(4, 4, 0, 1));
    reg_wr(MODE, 0); reg_rd(MODE, d); if (d != 3) fail($sformatf("MODE while MM2S busy: %h", d));
    p_sink = 75;
    check_mm2s_frame(waddr(16'h2000), 1000, "MM2S (mode test)");
    wait_idle(MM, st);
    reg_wr(MODE, 2);
    reg_wr(MODE, 0); reg_rd(MODE, d); if (d != 0 || mode_dma) fail($sformatf("MODE back to PIO: %h", d));
    reg_wr(MM + STAT, 32'h6);
  endtask

  task automatic prof_perf();
    logic [31:0] st;
    longint t0, t1;
    p_rdy = 100; p_sink = 100; p_src = 100;
    repeat (4) @(negedge clk);
    cur_bl_m = 4; cur_maxout = 4;
    reg_wr(MM + ADDR, waddr(16'h3000));
    reg_wr(MM + LEN, 256);
    reg_wr(MM + CTRL, ctrl(4, 4, 0, 1));
    while (!(mtvalid && mtready)) @(posedge clk);
    t0 = $time;
    for (int i = 0; i < 255; i++) begin @(posedge clk); while (!(mtvalid && mtready)) @(posedge clk); end
    t1 = $time;
    perf_m_cycles = int'((t1 - t0) / 10) + 1;
    check_mm2s_frame(waddr(16'h3000), 256, "MM2S perf");
    wait_idle(MM, st);
    cur_bl_s = 4;
    reg_wr(SM + ADDR, waddr(16'h4000));
    reg_wr(SM + LEN, 256);
    reg_wr(SM + CTRL, ctrl(4, 4, 0, 1));
    for (int i = 0; i < 256; i++) src_q.push_back(beat_t'({$urandom, i == 255}));
    while (!(stvalid && stready)) @(posedge clk);
    t0 = $time;
    for (int i = 0; i < 255; i++) begin @(posedge clk); while (!(stvalid && stready)) @(posedge clk); end
    t1 = $time;
    perf_s_cycles = int'((t1 - t0) / 10) + 1;
    wait_idle(SM, st);
    if (perf_m_cycles != 256) fail($sformatf("MM2S: 256 beats took %0d cycles", perf_m_cycles));
    if (perf_s_cycles != 256) fail($sformatf("S2MM: 256 beats took %0d cycles", perf_s_cycles));
  endtask

  // ------------------------------------------------ main
  initial begin
    if (!$value$plusargs("seed=%d", seed)) seed = 1;
    if (!$value$plusargs("n=%d", n_iter)) n_iter = 100;
    if (!$value$plusargs("profile=%s", profile)) profile = "mm2s";
    void'($urandom(seed));
    for (int i = 0; i < MEMW; i++) mem[i] = $urandom;
    {l_awvalid, l_wvalid, l_bready, l_arvalid, l_rready} = '0;
    {l_awaddr, l_araddr, l_wdata, l_wstrb} = '0;
    route_idle = 1'b1;
    w_beat = 0; w_resp = OKAY; rd_open = 0;
    repeat (3) @(negedge clk);
    rst_n = 1'b1;
    repeat (2) @(negedge clk);
    case (profile)
      "mm2s":   for (int t = 0; t < n_iter; t++) run_mm2s(0, 16'hB000);
      "s2mm":   for (int t = 0; t < n_iter; t++) run_s2mm(0, 16'hB000);
      "both":   for (int t = 0; t < n_iter; t++) begin
                  // start both, then check both (disjoint halves of the memory)
                  logic [31:0] st;
                  run_s2mm(16'h0000, 16'h5000, 0);
                  run_mm2s(16'h6000, 16'hB000);
                  wait_idle(SM, st);
                  reg_wr(SM + STAT, 32'h86);
                  while (src_q.size() != 0 || stvalid) @(posedge clk);
                end
      "err":    prof_err();
      "abort":  prof_abort();
      "badcfg": prof_badcfg();
      "regs":   prof_regs();
      "mode":   prof_mode();
      "perf":   prof_perf();
      default:  fail({"unknown profile ", profile});
    endcase
    repeat (20) @(negedge clk);
    if (sink_q.size() != 0) fail($sformatf("%0d unexpected MM2S beats left", sink_q.size()));
    if (profile == "mm2s" || profile == "s2mm") begin
      logic [31:0] cm, cs;
      reg_rd(MM + 8'h24, cm);
      reg_rd(SM + 8'h24, cs);
      if (cm != n_xfer_m) fail($sformatf("MM2S COMPLETED %0d, %0d transfers", cm, n_xfer_m));
      // an overflowing S2MM transfer also completes (DONE with OVERFLOW): every transfer counts
      if (cs != n_xfer_s) fail($sformatf("S2MM COMPLETED %0d, %0d transfers", cs, n_xfer_s));
    end
    $display("STATS transfers_m=%0d transfers_s=%0d beats_m=%0d beats_s=%0d queued=%0d errors_tested=%0d aborts=%0d overflows=%0d badcfg=%0d reg_accesses=%0d bursts_r=%0d bursts_w=%0d max_outstanding=%0d perf_m_cycles=%0d perf_s_cycles=%0d check_failures=%0d assert_failures=%0d",
             n_xfer_m, n_xfer_s, n_beats_m, n_beats_s, n_queued, n_err, n_abort, n_ovf, n_badcfg, n_regs,
             n_bursts_r, n_bursts_w, max_out_seen, perf_m_cycles, perf_s_cycles, errors, sva_pkg::fail_count);
    if (errors == 0 && sva_pkg::fail_count == 0) $display("RESULT: PASS");
    else $display("RESULT: FAIL (%0d check failures, %0d assertion failures)", errors, sva_pkg::fail_count);
    $finish;
  end
  initial begin
    longint unsigned lim_us;
    if (!$value$plusargs("timeout_us=%d", lim_us)) lim_us = 200000;
    #(lim_us * 1us);
    $display("[FAIL] simulation timeout");
    $finish;
  end
endmodule

`default_nettype wire
