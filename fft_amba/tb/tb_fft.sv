// tb_fft.sv -- self-checking testbench for the complete accelerator.
//
// Stimulus and expected outputs come from the Python reference
// (python/run_reference.py) through frame_generator.  Outputs are compared
// bit-exactly with the fixed-point model; per-frame SAT_COUNT/PEAK_EXP
// statistics are compared with the model too.  Every protocol and design
// checker is bound (tb/assertions/fft_binds.sv); their failures are counted.
//
// Plusargs
//   +vec=DIR +n_stim= +n_exp= +n_frames=    vector set (written by the runner)
//   +seed=S            PRNG seed for valid/ready/AXI-Lite timing
//   +p_in=P +p_out=P   TVALID / TREADY probability in percent
//   +test=NAME         label copied into the JSON summary
//   +json=FILE         JSON summary (default result.json)
//   +out=FILE          dump of every received beat (hex), for Python analysis
//   +regs=1            run the register-map tests before streaming
//   +tlast_ignore=1    set CONFIG.TLAST_IGNORE before streaming
//   +enable_toggle=1   pulse CONTROL.ENABLE low at random times
//   +reset=soft|hard +reset_frame=K +reset_beat=B
//                      reset after B beats of frame K were accepted; the
//                      stream resumes at frame K+1 (vector set must use a
//                      fixed shift)
//   +axil_gap=G        max random gap inside AXI-Lite transactions
//   +sva_fatal=1       stop at the first assertion failure
//   +vcd=FILE [+vcd_start=C] [+vcd_stop=C]
//                      dump fft_top's ports and top-level internal signals
//                      (needs a build with --trace)

// Time unit: 1 ns (Verilator --timescale 1ns/1ps).

module tb_fft;
  parameter int LOG2_N        = 8;
  parameter int W_IN          = 16;
  parameter int W_INT         = 22;
  parameter int TW_W          = 16;
  parameter int OUT_W         = 16;
  parameter int ROUND_MODE    = 2;
  parameter int SCHEDULE      = 0;
  parameter int NATURAL_ORDER = 1;

  localparam int N     = 1 << LOG2_N;
  localparam int S_MAX = W_INT - OUT_W;
  localparam int AW    = 8;
  localparam logic [7:0] R_CONTROL = 8'h00, R_STATUS = 8'h04, R_CONFIG = 8'h08,
                         R_SCALE   = 8'h0C, R_VERSION = 8'h10, R_FCOUNT = 8'h14,
                         R_SATCNT  = 8'h18, R_PEAK = 8'h1C;
  localparam logic [1:0] OKAY = 2'b00, SLVERR = 2'b10;
  localparam logic [31:0] VERSION_EXP = 32'h4601_0000;

  // ---------------------------------------------------------------- clocks
  logic clk = 1'b0;
  logic rst_n = 1'b0;
  always #5 clk = ~clk;
  longint unsigned cycle = 0;
  always @(posedge clk) cycle <= cycle + 1;

  // ---------------------------------------------------------------- DUT
  axis_if #(2 * W_IN)  s_if (clk);
  axis_if #(2 * OUT_W) m_if (clk);

  logic [AW-1:0] awaddr, araddr;
  logic [2:0]    awprot, arprot;
  logic          awvalid, awready, wvalid, wready, bvalid, bready;
  logic          arvalid, arready, rvalid, rready;
  logic [31:0]   wdata, rdata;
  logic [3:0]    wstrb;
  logic [1:0]    bresp, rresp;

  fft_top #(
    .LOG2_N(LOG2_N), .W_IN(W_IN), .W_INT(W_INT), .TW_W(TW_W), .OUT_W(OUT_W),
    .ROUND_MODE(ROUND_MODE), .SCHEDULE(SCHEDULE), .NATURAL_ORDER(NATURAL_ORDER),
    .AXIL_ADDR_W(AW)
  ) dut (
    .clk(clk), .rst_n(rst_n),
    .s_axis_tvalid(s_if.tvalid), .s_axis_tready(s_if.tready),
    .s_axis_tdata(s_if.tdata), .s_axis_tlast(s_if.tlast),
    .m_axis_tvalid(m_if.tvalid), .m_axis_tready(m_if.tready),
    .m_axis_tdata(m_if.tdata), .m_axis_tlast(m_if.tlast),
    .s_axil_awaddr(awaddr), .s_axil_awprot(awprot), .s_axil_awvalid(awvalid),
    .s_axil_awready(awready), .s_axil_wdata(wdata), .s_axil_wstrb(wstrb),
    .s_axil_wvalid(wvalid), .s_axil_wready(wready), .s_axil_bresp(bresp),
    .s_axil_bvalid(bvalid), .s_axil_bready(bready), .s_axil_araddr(araddr),
    .s_axil_arprot(arprot), .s_axil_arvalid(arvalid), .s_axil_arready(arready),
    .s_axil_rdata(rdata), .s_axil_rresp(rresp), .s_axil_rvalid(rvalid),
    .s_axil_rready(rready)
  );

  axis_driver  #(2 * W_IN)  drv (s_if.master);
  axis_monitor #(2 * OUT_W) mon (m_if.slave);
  axi_lite_driver #(AW) axil (
    .clk(clk), .awaddr(awaddr), .awprot(awprot), .awvalid(awvalid), .awready(awready),
    .wdata(wdata), .wstrb(wstrb), .wvalid(wvalid), .wready(wready), .bresp(bresp),
    .bvalid(bvalid), .bready(bready), .araddr(araddr), .arprot(arprot),
    .arvalid(arvalid), .arready(arready), .rdata(rdata), .rresp(rresp),
    .rvalid(rvalid), .rready(rready));
  frame_generator gen ();
  axis_scoreboard #(2 * OUT_W) sb ();

  // ---------------------------------------------------------------- options
  longint unsigned seed = 1;
  int    p_in = 100, p_out = 100, axil_gap = 3;
  int    do_regs = 0, tlast_ignore = 0, enable_toggle = 0, sva_fatal = 0;
  int    reset_frame = -1, reset_beat = 0;
  string reset_kind = "none", test_name = "unnamed", json_path = "result.json", out_path = "";

  int    errors = 0;                 // testbench-level check failures
  int    scale_writes = 0;
  int    resume_frame = 0;           // first frame expected after a reset
  bit    stale_beat = 1'b0;          // one beat survives a soft reset
  bit    stale_was_last = 1'b0;
  longint unsigned skipped = 0;
  bit    done_stream = 1'b0;

  task automatic check(input bit cond, input string msg);
    if (!cond) begin
      errors++;
      $display("[%0t] CHECK FAIL: %s", $time, msg);
    end
  endtask

  task automatic wr(input logic [7:0] a, input logic [31:0] d,
                    input logic [3:0] s = 4'hF, input logic [1:0] exp_resp = OKAY);
    logic [1:0] r;
    axil.write(a, d, s, r);
    check(r == exp_resp, $sformatf("write %02h: resp %0d, expected %0d", a, r, exp_resp));
  endtask

  task automatic rd(input logic [7:0] a, output logic [31:0] d,
                    input logic [1:0] exp_resp = OKAY);
    logic [1:0] r;
    axil.read(a, d, r);
    check(r == exp_resp, $sformatf("read %02h: resp %0d, expected %0d", a, r, exp_resp));
  endtask

  // ---------------------------------------------------------------- stats checker
  // Every frame's statistics pulse (sampled at negedge, where the registered
  // pulse is stable) is compared with the model's peak/sat for that frame.
  int              stat_idx = 0;
  longint unsigned stat_checks = 0, stat_mismatch = 0;
  always @(negedge clk) begin
    if (rst_n && dut.ev_stats && !dut.clr) begin
      if (stat_idx < gen.n_frames) begin
        logic [7:0]  pk;
        logic [23:0] sc;
        pk = gen.exp_stats[stat_idx][31:24];
        sc = gen.exp_stats[stat_idx][23:0];
        stat_checks++;
        if (32'(dut.stat_peak_exp) != 32'(pk) || 32'(dut.stat_sat_count) != 32'(sc)) begin
          stat_mismatch++;
          if (stat_mismatch <= 10)
            $display("[%0t] STAT MISMATCH frame %0d: peak %0d/%0d sat %0d/%0d", $time,
                     stat_idx, dut.stat_peak_exp, pk, dut.stat_sat_count, sc);
        end
      end
      stat_idx++;
    end
  end

  // ---------------------------------------------------------------- output checker
  int fd_out = 0;
  longint unsigned frame_last_cycle[$];   // handshake cycle of each frame's last output
  initial begin
    forever begin
      @(negedge clk);
      #2;                                   // after the monitor's sample at +1
      while (mon.q.size() > 0) begin
        tb_pkg::obs_t o;
        o = mon.q.pop_front();
        if (fd_out != 0) $fdisplay(fd_out, "%09h", {o.last, o.data[2*OUT_W-1:0]});
        if (stale_beat) begin               // presented across a soft reset
          stale_beat = 1'b0;
          stale_was_last = o.last;
          continue;
        end
        if (o.last) frame_last_cycle.push_back(o.cycle);
        if (sb.idx < gen.n_exp) sb.check(gen.exp_beats[sb.idx], o.data[2*OUT_W-1:0], o.last);
        else                    sb.extra(o.data[2*OUT_W-1:0], o.last);
      end
      if (dut.clr || !rst_n) begin
        // datapath reset this cycle: frames in flight are discarded
        int target;
        target = resume_frame * N;
        if (target > sb.idx) skipped += longint'(target - sb.idx);
        sb.skip_to(target);
        if (stat_idx < resume_frame) stat_idx = resume_frame;
        if (dut.clr && m_if.tvalid && !m_if.tready) stale_beat = 1'b1;
        mon.resync();
      end
    end
  end

  // ---------------------------------------------------------------- SCALE scheduler
  // Writes the next frame's OUT_SHIFT in the middle of the current frame
  // (after its first beat was accepted), then releases the next frame.
  int cur_shift;
  int release_limit = 32'h7FFF_FFFF;     // frames beyond this wait (reset tests)
  task automatic scale_scheduler();
    for (int f = 0; f < gen.n_frames - 1; f++) begin
      while (drv.last_frame_started < f || f + 1 > release_limit) @(negedge clk);
      if (int'(gen.shifts[f + 1]) != cur_shift) begin
        repeat (tb_pkg::rng_range(axil.rs, 0, N / 2)) @(negedge clk);
        wr(R_SCALE, 32'(gen.shifts[f + 1]));
        scale_writes++;
        cur_shift = int'(gen.shifts[f + 1]);
      end
      drv.allowed_frame = f + 1;
    end
  endtask

  // ---------------------------------------------------------------- ENABLE toggler
  task automatic enable_toggler();
    longint unsigned r;
    r = tb_pkg::rng_seed(seed, 404);
    while (!done_stream) begin
      repeat (tb_pkg::rng_range(r, 50, 400)) @(negedge clk);
      if (done_stream) break;
      wr(R_CONTROL, 32'h0);
      repeat (tb_pkg::rng_range(r, 1, 100)) @(negedge clk);
      wr(R_CONTROL, 32'h1);
    end
  endtask

  // ---------------------------------------------------------------- reset injection
  task automatic reset_injector();
    int target_beats;
    while (drv.last_frame_started < reset_frame) @(negedge clk);
    target_beats = gen.frame_first_beat[reset_frame] + reset_beat;
    while (int'(drv.beats) < target_beats) @(negedge clk);
    drv.pause = 1'b1;
    resume_frame = reset_frame + 1;
    if (reset_kind == "hard") begin
      axil.lock();                           // no AXI-Lite transaction in flight
      @(negedge clk);
      drv_drop_frames(reset_frame);
      drv.withdraw_req = 1'b1;               // a master drops TVALID in reset
      rst_n = 1'b0;
      repeat (4) @(negedge clk);
      rst_n = 1'b1;
      axil.busy = 1'b0;
      repeat (2) @(negedge clk);
      if (tlast_ignore != 0) wr(R_CONFIG, 32'h1);
      wr(R_SCALE, 32'(gen.shifts[resume_frame < gen.n_frames ? resume_frame : 0]));
    end else begin
      // wait until the presented beat (if any) has been accepted
      while (s_if.tvalid) @(negedge clk);
      drv_drop_frames(reset_frame);
      wr(R_CONTROL, 32'h3);                  // ENABLE=1, SOFT_RESET=1
    end
    drv.allowed_frame = resume_frame;
    release_limit = 32'h7FFF_FFFF;
    drv.pause = 1'b0;
  endtask

  function automatic void drv_drop_frames(int upto);
    while (drv.q.size() > 0 && drv.q[0].frame <= upto) void'(drv.q.pop_front());
  endfunction

  // ---------------------------------------------------------------- register tests
  task automatic register_tests();
    logic [31:0] v;
    rd(R_CONTROL, v);  check(v == 32'h1, $sformatf("CONTROL reset %h", v));
    rd(R_STATUS, v);   check(v == 32'h0, $sformatf("STATUS reset %h", v));
    rd(R_CONFIG, v);
    check(v[0] == 1'b0 && v[7:4] == 4'(LOG2_N) && v[8] == 1'(NATURAL_ORDER) &&
          v[10:9] == 2'(ROUND_MODE) && v[15:11] == 5'(W_IN) && v[20:16] == 5'(W_INT) &&
          v[25:21] == 5'(TW_W) && v[29:26] == 4'(S_MAX) && v[30] == 1'(SCHEDULE),
          $sformatf("CONFIG fields %h", v));
    rd(R_SCALE, v);    check(v == 32'(S_MAX), $sformatf("SCALE reset %h", v));
    rd(R_VERSION, v);  check(v == VERSION_EXP, $sformatf("VERSION %h", v));
    rd(R_FCOUNT, v);   check(v == 0, "FRAME_COUNT reset");
    rd(R_SATCNT, v);   check(v == 0, "SAT_COUNT reset");
    rd(R_PEAK, v);     check(v == 0, "PEAK_EXP reset");
    // SCALE: every value, clamped to S_MAX
    for (int s = 0; s < 16; s++) begin
      wr(R_SCALE, 32'(s));
      rd(R_SCALE, v);
      check(v == 32'((s > S_MAX) ? S_MAX : s), $sformatf("SCALE write %0d read %0d", s, v));
    end
    // byte strobes: a write with WSTRB=0 changes nothing
    wr(R_SCALE, 32'h0);
    wr(R_SCALE, 32'h1, 4'h0);
    rd(R_SCALE, v);    check(v == 0, "WSTRB=0 write modified SCALE");
    // CONFIG.TLAST_IGNORE RW, RO fields unaffected
    wr(R_CONFIG, 32'hFFFF_FFFF);
    rd(R_CONFIG, v);   check(v[0] == 1'b1 && v[7:4] == 4'(LOG2_N), $sformatf("CONFIG RW %h", v));
    wr(R_CONFIG, 32'h0);
    // RO registers ignore writes
    wr(R_VERSION, 32'h1234_5678);
    rd(R_VERSION, v);  check(v == VERSION_EXP, "VERSION writable");
    wr(R_FCOUNT, 32'hFFFF);
    rd(R_FCOUNT, v);   check(v == 0, "FRAME_COUNT writable");
    // CONTROL.ENABLE RW; self-clearing bits read 0
    wr(R_CONTROL, 32'h0);
    rd(R_CONTROL, v);  check(v == 0, "CONTROL ENABLE clear");
    wr(R_CONTROL, 32'h5);                      // ENABLE + CLEAR_COUNT
    rd(R_CONTROL, v);  check(v == 1, "CONTROL readback");
    // unmapped offsets answer SLVERR
    rd(8'h20, v, SLVERR);
    rd(8'hFC, v, SLVERR);
    wr(8'h24, 32'h1, 4'hF, SLVERR);
    // W1C on an all-clear STATUS is harmless
    wr(R_STATUS, 32'hFFFF_FFFF);
    rd(R_STATUS, v);   check(v == 0, "STATUS after W1C");
    wr(R_SCALE, 32'(S_MAX));
  endtask

  // ---------------------------------------------------------------- main
  initial begin
    logic [31:0] v;
    longint unsigned timeout, t0;
    int exp_fcount;

    void'($value$plusargs("seed=%d", seed));
    void'($value$plusargs("p_in=%d", p_in));
    void'($value$plusargs("p_out=%d", p_out));
    void'($value$plusargs("axil_gap=%d", axil_gap));
    void'($value$plusargs("regs=%d", do_regs));
    void'($value$plusargs("tlast_ignore=%d", tlast_ignore));
    void'($value$plusargs("enable_toggle=%d", enable_toggle));
    void'($value$plusargs("reset=%s", reset_kind));
    void'($value$plusargs("reset_frame=%d", reset_frame));
    void'($value$plusargs("reset_beat=%d", reset_beat));
    void'($value$plusargs("test=%s", test_name));
    void'($value$plusargs("json=%s", json_path));
    void'($value$plusargs("out=%s", out_path));
    void'($value$plusargs("sva_fatal=%d", sva_fatal));

    begin
      string vcd;
      int vs, ve;
      vs = 0; ve = 0;
      if ($value$plusargs("vcd=%s", vcd)) begin
        void'($value$plusargs("vcd_start=%d", vs));
        void'($value$plusargs("vcd_stop=%d", ve));
        $dumpfile(vcd);
        $dumpvars(1, dut);
        $dumpvars(1, dut.u_ctrl);
        if (vs > 0) begin
          $dumpoff;
          fork begin
            while (cycle < longint'(vs)) @(posedge clk);
            $dumpon;
          end join_none
        end
        if (ve > 0) fork begin
          while (cycle < longint'(ve)) @(posedge clk);
          $dumpoff;
        end join_none
      end
    end
    drv.configure(seed, p_in);
    mon.configure(seed, p_out);
    axil.configure(seed, axil_gap);
    if (!gen.load()) $fatal(1, "vector set could not be loaded");
    sb.n_expected = gen.n_exp;
    if (out_path != "") fd_out = $fopen(out_path, "w");

    rst_n = 1'b0;
    repeat (8) @(negedge clk);
    rst_n = 1'b1;
    repeat (2) @(negedge clk);

    if (do_regs != 0) register_tests();
    if (tlast_ignore != 0) wr(R_CONFIG, 32'h1);
    cur_shift = int'(gen.shifts[0]);
    wr(R_SCALE, 32'(cur_shift));

    // queue every beat, tagged with its frame
    begin
      int f = -1;
      for (int i = 0; i < gen.n_stim; i++) begin
        logic [33:0] b;
        b = gen.stim[i];
        if (b[33]) f++;
        drv.push(b[31:0], b[32], b[33], f);
      end
    end
    drv.allowed_frame = 0;

    fork
      scale_scheduler();
    join_none
    if (enable_toggle != 0) fork enable_toggler(); join_none
    if (reset_kind != "none" && reset_frame >= 0) begin
      release_limit = reset_frame;
      fork reset_injector(); join_none
    end

    timeout = longint'(gen.n_stim + gen.n_exp + 8 * N) * 400 / longint'((p_in < p_out ? p_in : p_out) + 1)
              + 20000;
    t0 = cycle;
    while (sb.idx < gen.n_exp && (cycle - t0) < timeout) begin
      @(negedge clk);
      if (sva_fatal != 0 && sva_pkg::fail_count != 0) break;
    end
    done_stream = 1'b1;
    check(sb.idx >= gen.n_exp, $sformatf("timeout: %0d of %0d expected beats received", sb.idx, gen.n_exp));
    // grace period: no further (unexpected) beats may appear
    repeat (4 * N + 200) @(negedge clk);
    while (axil.busy) @(negedge clk);

    // ---- end-of-run register checks ----
    rd(R_STATUS, v);
    check(v[0] == 1'b0, $sformatf("BUSY still set at end (STATUS=%h)", v));
    if (gen.n_frames > resume_frame) check(v[1] == 1'b1, "DONE not set");
    if (reset_kind == "none") begin
      int exp_early, exp_missing, exp_sat;
      void'($value$plusargs("exp_early=%d", exp_early));
      void'($value$plusargs("exp_missing=%d", exp_missing));
      void'($value$plusargs("exp_sat=%d", exp_sat));
      check(v[4] == (exp_early != 0),   $sformatf("ERR_EARLY_TLAST=%0b expected %0b", v[4], exp_early != 0));
      check(v[5] == (exp_missing != 0), $sformatf("ERR_MISSING_TLAST=%0b expected %0b", v[5], exp_missing != 0));
      check(v[2] == (exp_early != 0 || exp_missing != 0), "ERROR summary bit");
      check(v[3] == (exp_sat != 0),     $sformatf("SAT=%0b expected %0b", v[3], exp_sat != 0));
    end
    // W1C: clear each sticky bit on its own; the others must be untouched
    begin
      logic [31:0] st_prev, st_now;
      int sticky [4] = '{1, 3, 4, 5};
      rd(R_STATUS, st_prev);
      foreach (sticky[i]) begin
        wr(R_STATUS, 32'(1) << sticky[i]);
        rd(R_STATUS, st_now);
        check(st_now[sticky[i]] == 1'b0, $sformatf("STATUS[%0d] not cleared by W1C", sticky[i]));
        foreach (sticky[j])
          if (j != i)
            check(st_now[sticky[j]] == st_prev[sticky[j]],
                  $sformatf("W1C of bit %0d disturbed bit %0d (%h -> %h)",
                            sticky[i], sticky[j], st_prev, st_now));
        check(st_now[2] == (st_now[4] || st_now[5]), "ERROR summary bit st_now W1C");
        st_prev = st_now;
      end
      check(st_now[5:1] == 5'b0, $sformatf("sticky bits remain st_now W1C (STATUS=%h)", st_now));
    end
    rd(R_FCOUNT, v);
    exp_fcount = gen.n_frames - resume_frame + ((reset_kind == "soft" && stale_was_last) ? 1 : 0);
    check(v == 32'(exp_fcount), $sformatf("FRAME_COUNT=%0d expected %0d", v, exp_fcount));
    if (gen.n_frames > resume_frame) begin
      rd(R_SATCNT, v);
      check(v == 32'(gen.exp_stats[gen.n_frames - 1][23:0]), $sformatf("SAT_COUNT reg %0d", v));
      rd(R_PEAK, v);
      check(v == {1'b1, 26'd0, 5'(gen.exp_stats[gen.n_frames - 1][31:24])}, $sformatf("PEAK_EXP reg %h", v));
    end
    rd(R_VERSION, v);
    check(v == VERSION_EXP, "VERSION");

    write_summary();
    if (fd_out != 0) $fclose(fd_out);
    $finish;
  end

  // ---------------------------------------------------------------- summary
  function automatic real rate(longint unsigned beats, longint unsigned c0, longint unsigned c1);
    if (beats < 2 || c1 <= c0) return 0.0;
    return real'(beats - 1) / real'(c1 - c0);
  endfunction

  task automatic write_summary();
    int fd;
    longint unsigned lat_min = 0, lat_max = 0, flat_min = 0, flat_max = 0;
    real lat_mean = 0.0;
    int nlat = 0, nfl = 0;
    bit pass;
    // first-sample latency per frame: first output TVALID - first input handshake
    for (int f = resume_frame; f < gen.n_frames; f++) begin
      int k;
      k = f - resume_frame;
      if (drv.sof_cycle.exists(f) && k < mon.frame_valid_cycle.size()) begin
        longint unsigned l;
        l = mon.frame_valid_cycle[k] - drv.sof_cycle[f];
        if (nlat == 0 || l < lat_min) lat_min = l;
        if (nlat == 0 || l > lat_max) lat_max = l;
        lat_mean += real'(l);
        nlat++;
      end
    end
    if (nlat > 0) lat_mean = lat_mean / real'(nlat);
    // frame latency: first input handshake -> last output handshake
    for (int f = resume_frame; f < gen.n_frames; f++) begin
      int k;
      k = f - resume_frame;
      if (drv.sof_cycle.exists(f) && k < frame_last_cycle.size()) begin
        longint unsigned l;
        l = frame_last_cycle[k] - drv.sof_cycle[f];
        if (nfl == 0 || l < flat_min) flat_min = l;
        if (nfl == 0 || l > flat_max) flat_max = l;
        nfl++;
      end
    end
    pass = (errors == 0) && (sb.mismatches == 0) && (sb.unexpected == 0) &&
           (sb.missing() == 0) && (stat_mismatch == 0) && (sva_pkg::fail_count == 0);
    fd = $fopen(json_path, "w");
    $fdisplay(fd, "{");
    $fdisplay(fd, "  \"schema\": \"rtl-regression-v1\",");
    $fdisplay(fd, "  \"project\": \"fft_amba\",");
    $fdisplay(fd, "  \"bench\": \"tb_fft\",");
    $fdisplay(fd, "  \"test\": \"%s\",", test_name);
    $fdisplay(fd, "  \"seed\": %0d,", seed);
    $fdisplay(fd, "  \"config\": {\"log2n\": %0d, \"n\": %0d, \"w_in\": %0d, \"w_int\": %0d, \"tw_width\": %0d, \"out_width\": %0d, \"round_mode\": %0d, \"schedule\": %0d, \"natural_order\": %0d, \"p_in\": %0d, \"p_out\": %0d, \"reset\": \"%s\", \"enable_toggle\": %0d, \"tlast_ignore\": %0d, \"regs\": %0d},",
              LOG2_N, N, W_IN, W_INT, TW_W, OUT_W, ROUND_MODE, SCHEDULE, NATURAL_ORDER, p_in, p_out,
              reset_kind, enable_toggle, tlast_ignore, do_regs);
    $fdisplay(fd, "  \"counts\": {\"frames_in\": %0d, \"frames_out\": %0d, \"samples_in\": %0d, \"samples_out\": %0d, \"compared\": %0d, \"mismatches\": %0d, \"unexpected\": %0d, \"missing\": %0d, \"skipped\": %0d, \"tlast_errors\": %0d, \"stat_checks\": %0d, \"stat_mismatches\": %0d, \"assert_failures\": %0d, \"check_failures\": %0d, \"axil_writes\": %0d, \"axil_reads\": %0d, \"scale_writes\": %0d},",
              gen.n_frames, sb.frames_done, drv.beats, mon.beats, sb.compared, sb.mismatches,
              sb.unexpected, sb.missing(), skipped, sb.last_errors, stat_checks, stat_mismatch,
              sva_pkg::fail_count, errors, axil.n_wr, axil.n_rd, scale_writes);
    $fdisplay(fd, "  \"timing\": {\"cycles\": %0d, \"in_first\": %0d, \"in_last\": %0d, \"out_first\": %0d, \"out_last\": %0d, \"in_rate\": %0.6f, \"out_rate\": %0.6f, \"latency_first_min\": %0d, \"latency_first_max\": %0d, \"latency_first_mean\": %0.3f, \"frame_latency_min\": %0d, \"frame_latency_max\": %0d, \"drain_cycles\": %0d},",
              cycle, drv.first_hs_cycle, drv.last_hs_cycle, mon.first_hs_cycle, mon.last_hs_cycle,
              rate(drv.beats, drv.first_hs_cycle, drv.last_hs_cycle),
              rate(mon.beats, mon.first_hs_cycle, mon.last_hs_cycle),
              lat_min, lat_max, lat_mean, flat_min, flat_max,
              (mon.last_hs_cycle > drv.last_hs_cycle) ? (mon.last_hs_cycle - drv.last_hs_cycle) : 0);
    $fdisplay(fd, "  \"result\": \"%s\"", pass ? "PASS" : "FAIL");
    $fdisplay(fd, "}");
    $fclose(fd);
    $display("tb_fft %s: test=%s seed=%0d frames=%0d compared=%0d mismatches=%0d unexpected=%0d missing=%0d stat_mm=%0d sva=%0d checks=%0d",
             pass ? "PASS" : "FAIL", test_name, seed, gen.n_frames, sb.compared, sb.mismatches,
             sb.unexpected, sb.missing(), stat_mismatch, sva_pkg::fail_count, errors);
  endtask
endmodule : tb_fft
