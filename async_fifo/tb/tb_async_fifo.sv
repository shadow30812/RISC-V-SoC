// tb_async_fifo.sv -- golden self-checking testbench for the async FIFO
// (simulation only; Verilator 5 --binary --timing --assert)
//
// Structure
//   clock generators   two free-running clocks with independent nominal
//                      periods, random initial phase and per-half-period
//                      random jitter; no relationship between them is assumed
//   reset              one asynchronous external reset (arst_n), synchronized
//                      into each domain by its own rst_sync, so every run also
//                      exercises rst_sync (checked by rst_sync_sva)
//   DUT                selected by DUT_KIND (fifo_types_pkg::dut_kind_e)
//   environment        fifo_agent_pkg::fifo_env (shaper, drivers, monitors,
//                      scoreboard); checkers are attached by tb/sva/fifo_binds.sv
//   sequencer          traffic until +WRITES accepted writes, then a drain
//                      phase, end-of-run checks and a JSON summary
//
// Plusargs (all optional)
//   +PROFILE=<n>     fifo_types_pkg::profile_e            (default 10, mix)
//   +WRITES=<n>      accepted writes before draining      (default 2000)
//   +WPER_PS=<n>     write-clock period in ps             (default 10000)
//   +RPER_PS=<n>     read-clock period in ps              (default 13000)
//   +JITTER_PPM=<n>  half-period jitter, ppm of the period (default 10000 = 1 %)
//   +SEED=<n>        recorded in the JSON; pass the same value as +verilator+seed+<n>,
//                    which is what actually seeds every $urandom stream
//   +JSON=<path>     summary file                          (default run.json)
//   +STOP_ON_FAIL    end the run at the first scoreboard or assertion failure
//   +TIMEOUT_CYC=<n> watchdog: slow-clock cycles without progress (default 20000)
//   +MAX_ERRORS=<n>  end the run once scoreboard + assertion errors exceed n
//                    (default 100; a broken design can keep "making progress"
//                    while every transfer is wrong, which the watchdog cannot see)
//   +MAX_SLOW_CYC=<n> absolute limit on simulated slow-clock cycles
//                    (default 400 x WRITES + 100000)
//   +SKEW_PS=<n>     read by cdc_skew_model (fault variants only)
//   +LAT_WORDS=<n>   PROF_LATENCY: words per latency experiment (default 200)
//
// Time base: 1 ns / 100 fs. Clock edges land on whole picoseconds; resets are
// asserted and released at half-picosecond offsets so they never coincide with
// a clock edge (a same-instant reset/clock race is a simulator artefact, not a
// property of the design).

`timescale 1ns / 100fs
`default_nettype none

module tb_async_fifo #(
    parameter int unsigned DATA_WIDTH  = 32,
    parameter int unsigned ADDR_WIDTH  = 4,
    parameter int unsigned SYNC_STAGES = 2,
    parameter int unsigned EN_LEVEL    = 1,
    parameter int unsigned DUT_KIND    = 0
);

  import fifo_types_pkg::*;
  import fifo_agent_pkg::*;

  localparam int unsigned DEPTH = 1 << ADDR_WIDTH;

  initial begin
    if (DATA_WIDTH > MAX_DW) $fatal(1, "[TB_ERR] DATA_WIDTH %0d > MAX_DW %0d", DATA_WIDTH, MAX_DW);
    if (DUT_KIND == DUT_AXIS && DATA_WIDTH < 2)
      $fatal(1, "[TB_ERR] DUT_AXIS needs DATA_WIDTH >= 2 (payload + TLAST)");
  end

  // ------------------------------------------------------------------ signals
  fifo_wr_if wif ();
  fifo_rd_if rif ();
  logic arst_n;

  logic [ADDR_WIDTH:0] wr_level_w, rd_level_w;
  assign wif.wr_level = 32'(wr_level_w);
  assign rif.rd_level = 32'(rd_level_w);

  // ------------------------------------------------------------ configuration
  run_cfg_t    cfg;
  string       json_path;
  bit          stop_on_fail;
  int unsigned timeout_cyc;
  int unsigned max_errors;
  longint unsigned max_slow_cyc;
  int unsigned lat_words;
  string       vcd_path;

  initial begin
    int unsigned v;
    cfg.seed       = 0;
    cfg.profile    = PROF_MIX;
    cfg.target_writes = 2000;
    cfg.wper_ps    = 10000;
    cfg.rper_ps    = 13000;
    cfg.jitter_ppm = 10000;
    cfg.depth      = DEPTH;
    cfg.data_width = DATA_WIDTH;
    if ($value$plusargs("SEED=%d", v)) cfg.seed = v;
    if ($value$plusargs("PROFILE=%d", v)) cfg.profile = profile_e'(v);
    if ($value$plusargs("WRITES=%d", v)) cfg.target_writes = v;
    if ($value$plusargs("WPER_PS=%d", v)) cfg.wper_ps = v;
    if ($value$plusargs("RPER_PS=%d", v)) cfg.rper_ps = v;
    if ($value$plusargs("JITTER_PPM=%d", v)) cfg.jitter_ppm = v;
    if (!$value$plusargs("JSON=%s", json_path)) json_path = "run.json";
    stop_on_fail = $test$plusargs("STOP_ON_FAIL");
    if (!$value$plusargs("TIMEOUT_CYC=%d", timeout_cyc)) timeout_cyc = 20000;
    if (!$value$plusargs("MAX_ERRORS=%d", max_errors)) max_errors = 100;
    if (!$value$plusargs("MAX_SLOW_CYC=%d", max_slow_cyc)) begin
      max_slow_cyc = 400 * longint'(cfg.target_writes) + 100000;
      // long_idle: bursts of 1..DEPTH words between 200..1000-cycle gaps on
      // each side, so a small FIFO needs ~1200/(DEPTH+1) cycles per word
      if (cfg.profile == PROF_LONG_IDLE)
        max_slow_cyc += 2400 * longint'(cfg.target_writes) / longint'(DEPTH + 1);
    end
    if (!$value$plusargs("LAT_WORDS=%d", lat_words)) lat_words = 200;
    if ($value$plusargs("VCD=%s", vcd_path)) begin
      $dumpfile(vcd_path);
      $dumpvars(0, tb_async_fifo);
    end
  end

  // ------------------------------------------------------------------- clocks
  int unsigned wphase_ps, rphase_ps;

  task automatic run_clock(input bit is_w, input int unsigned per_ps, input int unsigned ppm,
                           input int unsigned phase_ps);
    int unsigned h0, h1, jmax;
    h0   = per_ps / 2;
    h1   = per_ps - h0;
    jmax = int'((longint'(h0) * ppm) / 1000000);
    #(phase_ps * 1ps);
    forever begin
      int j0, j1;
      j0 = (jmax == 0) ? 0 : int'($urandom_range(2 * jmax, 0)) - int'(jmax);
      j1 = (jmax == 0) ? 0 : int'($urandom_range(2 * jmax, 0)) - int'(jmax);
      #((h0 + j0) * 1ps);
      if (is_w) wif.wclk = 1'b1;
      else rif.rclk = 1'b1;
      #((h1 + j1) * 1ps);
      if (is_w) wif.wclk = 1'b0;
      else rif.rclk = 1'b0;
    end
  endtask

  initial begin
    wif.wclk  = 1'b0;
    rif.rclk  = 1'b0;
    #0;  // let the configuration block run first
    wphase_ps = $urandom_range(cfg.wper_ps - 1, 0);
    rphase_ps = $urandom_range(cfg.rper_ps - 1, 0);
    fork
      run_clock(1'b1, cfg.wper_ps, cfg.jitter_ppm, wphase_ps);
      run_clock(1'b0, cfg.rper_ps, cfg.jitter_ppm, rphase_ps);
    join_none
  end

  // ------------------------------------------------------------------- resets
  rst_sync #(.STAGES(SYNC_STAGES)) u_wrst_sync (.clk(wif.wclk), .arst_n(arst_n), .rst_n(wif.wrst_n));
  rst_sync #(.STAGES(SYNC_STAGES)) u_rrst_sync (.clk(rif.rclk), .arst_n(arst_n), .rst_n(rif.rrst_n));

  // ---------------------------------------------------------------------- DUT
  // Every variant keeps binary pointers named wptr_bin / rptr_bin; they are
  // exported for the end-of-run monitor consistency check
  logic [ADDR_WIDTH:0] dut_wptr_bin, dut_rptr_bin;

  generate
    if (DUT_KIND == DUT_ASYNC_FIFO) begin : g_dut
      async_fifo #(
          .DATA_WIDTH(DATA_WIDTH), .ADDR_WIDTH(ADDR_WIDTH), .SYNC_STAGES(SYNC_STAGES),
          .EN_LEVEL(EN_LEVEL)
      ) dut (
          .wclk(wif.wclk), .wrst_n(wif.wrst_n), .winc(wif.winc),
          .wdata(wif.wdata[DATA_WIDTH-1:0]), .wfull(wif.wfull), .wr_level(wr_level_w),
          .rclk(rif.rclk), .rrst_n(rif.rrst_n), .rinc(rif.rinc),
          .rdata(rif.rdata[DATA_WIDTH-1:0]), .rempty(rif.rempty), .rd_level(rd_level_w));
      assign dut_wptr_bin = dut.wptr_bin;
      assign dut_rptr_bin = dut.rptr_bin;
    end else if (DUT_KIND == DUT_AXIS) begin : g_dut
      // AXI4-Stream view: the harness word is {TLAST, TDATA}
      logic s_tready, m_tvalid;
      axis_async_fifo #(
          .DATA_WIDTH(DATA_WIDTH - 1), .ADDR_WIDTH(ADDR_WIDTH), .SYNC_STAGES(SYNC_STAGES),
          .HAS_TLAST(1), .EN_LEVEL(EN_LEVEL)
      ) dut (
          .wr_clk(wif.wclk), .wr_rst_n(wif.wrst_n),
          .s_axis_tvalid(wif.winc), .s_axis_tready(s_tready),
          .s_axis_tdata(wif.wdata[DATA_WIDTH-2:0]), .s_axis_tlast(wif.wdata[DATA_WIDTH-1]),
          .wr_level(wr_level_w),
          .rd_clk(rif.rclk), .rd_rst_n(rif.rrst_n),
          .m_axis_tvalid(m_tvalid), .m_axis_tready(rif.rinc),
          .m_axis_tdata(rif.rdata[DATA_WIDTH-2:0]), .m_axis_tlast(rif.rdata[DATA_WIDTH-1]),
          .rd_level(rd_level_w));
      assign wif.wfull  = !s_tready;
      assign rif.rempty = !m_tvalid;
      assign dut_wptr_bin = dut.u_fifo.wptr_bin;
      assign dut_rptr_bin = dut.u_fifo.rptr_bin;
    end else if (DUT_KIND == DUT_SKEWED_GRAY) begin : g_dut
      skewed_gray_cdc #(
          .DATA_WIDTH(DATA_WIDTH), .ADDR_WIDTH(ADDR_WIDTH), .SYNC_STAGES(SYNC_STAGES),
          .EN_LEVEL(EN_LEVEL)
      ) dut (
          .wclk(wif.wclk), .wrst_n(wif.wrst_n), .winc(wif.winc),
          .wdata(wif.wdata[DATA_WIDTH-1:0]), .wfull(wif.wfull), .wr_level(wr_level_w),
          .rclk(rif.rclk), .rrst_n(rif.rrst_n), .rinc(rif.rinc),
          .rdata(rif.rdata[DATA_WIDTH-1:0]), .rempty(rif.rempty), .rd_level(rd_level_w));
      assign dut_wptr_bin = dut.wptr_bin;
      assign dut_rptr_bin = dut.rptr_bin;
    end else if (DUT_KIND == DUT_BROKEN_BINARY) begin : g_dut
      broken_binary_cdc #(
          .DATA_WIDTH(DATA_WIDTH), .ADDR_WIDTH(ADDR_WIDTH), .SYNC_STAGES(SYNC_STAGES),
          .EN_LEVEL(EN_LEVEL)
      ) dut (
          .wclk(wif.wclk), .wrst_n(wif.wrst_n), .winc(wif.winc),
          .wdata(wif.wdata[DATA_WIDTH-1:0]), .wfull(wif.wfull), .wr_level(wr_level_w),
          .rclk(rif.rclk), .rrst_n(rif.rrst_n), .rinc(rif.rinc),
          .rdata(rif.rdata[DATA_WIDTH-1:0]), .rempty(rif.rempty), .rd_level(rd_level_w));
      assign dut_wptr_bin = dut.wptr_bin;
      assign dut_rptr_bin = dut.rptr_bin;
    end else begin : g_dut
      broken_sync_cdc #(
          .DATA_WIDTH(DATA_WIDTH), .ADDR_WIDTH(ADDR_WIDTH), .SYNC_STAGES(SYNC_STAGES),
          .EN_LEVEL(EN_LEVEL)
      ) dut (
          .wclk(wif.wclk), .wrst_n(wif.wrst_n), .winc(wif.winc),
          .wdata(wif.wdata[DATA_WIDTH-1:0]), .wfull(wif.wfull), .wr_level(wr_level_w),
          .rclk(rif.rclk), .rrst_n(rif.rrst_n), .rinc(rif.rinc),
          .rdata(rif.rdata[DATA_WIDTH-1:0]), .rempty(rif.rempty), .rd_level(rd_level_w));
      assign dut_wptr_bin = dut.wptr_bin;
      assign dut_rptr_bin = dut.rptr_bin;
    end
  endgenerate

  // Unused upper bits of the harness buses
  if (DATA_WIDTH < MAX_DW) begin : g_pad
    assign rif.rdata[MAX_DW-1:DATA_WIDTH] = '0;
  end

  // Trace mirrors of the driven interface signals. Verilator 5.030 does not
  // flag trace activity for interface variables written by class code through a
  // virtual interface, so in a VCD those signals appear up to a clock period
  // late (simulation itself is unaffected). These module-level copies are
  // re-evaluated whenever the interface signal changes and trace correctly;
  // scripts/make_waveforms.py plots them.
  // (an event-triggered process with a side effect, so the simulator cannot
  // collapse the copies into aliases of the interface signals)
  logic            mon_winc, mon_rinc;
  logic [127:0]    mon_wdata;
  longint unsigned mon_events;
  initial mon_events = 0;
  always @(wif.winc or wif.wdata or rif.rinc) begin
    mon_winc   = wif.winc;
    mon_rinc   = rif.rinc;
    mon_wdata  = wif.wdata;
    mon_events = mon_events + 1;
  end

  // ------------------------------------------------------------- environment
  fifo_env env;

  // Reset coverage and bookkeeping
  longint unsigned reset_during_traffic;
  realtime         t_release;  // last arst_n release
  realtime         t_sva_fail;  // first assertion failure
  int unsigned     sva_fail_seen;

  // Latency / throughput results
  int unsigned     lat_w2r_edges[$];   // write -> rempty low, in rclk edges
  real             lat_w2r_ns[$];
  int unsigned     lat_full_edges[$];  // read from full -> wfull low, in wclk edges
  real             lat_full_ns[$];
  real             thr_words_per_s;
  real             thr_efficiency;
  longint unsigned thr_words, thr_slow_edges;

  bit              deadlock;
  bit              ended_early;
  bit              stop_resets;

  // Half-picosecond offset keeps reset events off the clock edges
  task automatic set_arst(input bit v);
    #0.5ps;
    if (!v && env != null) begin
      if (env.sb.model.size() != 0) reset_during_traffic++;
    end
    arst_n = v;
    if (!v && env != null) env.sb.on_reset($realtime);
    if (v) t_release = $realtime;
  endtask

  function automatic int unsigned slow_ps();
    return (cfg.wper_ps > cfg.rper_ps) ? cfg.wper_ps : cfg.rper_ps;
  endfunction

  // Wait for a number of slow-clock periods (whole picoseconds)
  task automatic wait_slow(input int unsigned n);
    longint unsigned d_ps;
    d_ps = longint'(n) * slow_ps();
    #(d_ps * 1ps);
  endtask

  // Random fraction of a slow period, so events land at arbitrary phases
  task automatic wait_random_phase();
    int unsigned d_ps;
    d_ps = $urandom_range(slow_ps(), 0);
    #(d_ps * 1ps);
  endtask

  // First assertion failure time (polled; sva_pkg has no callback)
  always @(posedge wif.wclk or posedge rif.rclk)
    if (sva_pkg::fail_count != sva_fail_seen) begin
      if (sva_fail_seen == 0) t_sva_fail = $realtime;
      sva_fail_seen = sva_pkg::fail_count;
    end

  // Random resets during traffic (PROF_RANDOM_RESET)
  task automatic reset_injector();
    while (!stop_resets) begin
      wait_slow($urandom_range(3000, 300));
      wait_random_phase();
      if (stop_resets) break;
      set_arst(1'b0);
      wait_slow($urandom_range(20, 1));
      wait_random_phase();
      set_arst(1'b1);
    end
  endtask

  // Watchdog: no accepted operation for timeout_cyc slow cycles while work is
  // outstanding is a deadlock (or a broken design that stopped moving data)
  task automatic watchdog();
    longint unsigned last, now, elapsed;
    int unsigned     idle;
    last    = 0;
    idle    = 0;
    elapsed = 0;
    forever begin
      wait_slow(1);
      elapsed++;
      if (env.sb.errors() + sva_pkg::fail_count > max_errors) begin
        ended_early = 1;
        `FIFO_ERR($sformatf("error limit: more than %0d errors, ending the run", max_errors));
        return;
      end
      if (elapsed > max_slow_cyc) begin
        deadlock = 1;
        `FIFO_ERR($sformatf("run limit: %0d slow cycles simulated, ending the run", max_slow_cyc));
        return;
      end
      now = env.sb.c.wr_accepted + env.sb.c.rd_accepted + env.sb.wq.size() + env.sb.rq.size();
      if (now != last) begin
        last = now;
        idle = 0;
      end else if (++idle >= timeout_cyc) begin
        deadlock = 1;
        `FIFO_ERR($sformatf("watchdog: no progress for %0d slow cycles (deadlock)", timeout_cyc));
        return;
      end
    end
  endtask

  // ---------------------------------------------------------- latency bench
  // Phase A: isolated words into an empty FIFO; count rclk edges from the
  //          accepting wclk edge until rempty is low (sampled at an rclk edge,
  //          i.e. the first edge at which a read of that word can be accepted,
  //          minus one: "visible after edge k").
  // Phase B: fill to full, free one slot with a single read; count wclk edges
  //          until wfull is low (flag release latency).
  task automatic latency_bench();
    realtime t0;
    int unsigned n;
    // Phase A
    for (int unsigned k = 0; k < lat_words; k++) begin
      repeat ($urandom_range(12, 4)) @(posedge wif.wclk);
      #(DRIVE_SKEW);
      wif.winc  = 1'b1;
      wif.wdata = rand_word('1);
      @(posedge wif.wclk);  // write accepted at this edge (FIFO is empty)
      t0 = $realtime;
      #(DRIVE_SKEW);
      wif.winc = 1'b0;
      n = 0;
      do begin
        @(posedge rif.rclk);
        if ($realtime > t0) n++;
      end while (rif.rempty && !deadlock);
      lat_w2r_edges.push_back(n - 1);
      lat_w2r_ns.push_back($realtime - t0);
      #(DRIVE_SKEW);
      rif.rinc = 1'b1;
      @(posedge rif.rclk);
      #(DRIVE_SKEW);
      rif.rinc = 1'b0;
      // wait until the read is reflected back (FIFO looks empty to the writer)
      repeat (2 * SYNC_STAGES + 4) @(posedge wif.wclk);
    end
    // Phase B
    for (int unsigned k = 0; k < lat_words; k++) begin
      @(posedge wif.wclk);
      #(DRIVE_SKEW);
      wif.winc = 1'b1;
      do begin
        @(posedge wif.wclk);
        #(DRIVE_SKEW);
        wif.wdata = rand_word('1);
      end while (!wif.wfull && !deadlock);
      wif.winc = 1'b0;
      // the reader must SEE the data before it can free a slot: wait for rempty
      // low (SYNC_STAGES + 1 read edges after the first write), then a random
      // extra delay (docs/bug_postmortem.md, H7)
      do @(posedge rif.rclk); while (rif.rempty && !deadlock);
      repeat ($urandom_range(4, 0)) @(posedge rif.rclk);
      #(DRIVE_SKEW);
      rif.rinc = 1'b1;
      @(posedge rif.rclk);  // one read accepted at this edge
      t0 = $realtime;
      #(DRIVE_SKEW);
      rif.rinc = 1'b0;
      n = 0;
      do begin
        @(posedge wif.wclk);
        if ($realtime > t0) n++;
      end while (wif.wfull && !deadlock);
      lat_full_edges.push_back(n - 1);
      lat_full_ns.push_back($realtime - t0);
      // drain completely
      #(DRIVE_SKEW);
      rif.rinc = 1'b1;
      do @(posedge rif.rclk); while (!rif.rempty && !deadlock);
      #(DRIVE_SKEW);
      rif.rinc = 1'b0;
      repeat (2 * SYNC_STAGES + 4) @(posedge wif.wclk);
    end
  endtask

  // ------------------------------------------------------- throughput bench
  task automatic throughput_bench();
    longint unsigned w0, w1, e0, e1;
    realtime t0, t1;
    bit slow_is_w;
    slow_is_w = (cfg.wper_ps >= cfg.rper_ps);
    wait_slow(8 * DEPTH + 50);  // warm-up: reach steady state
    w0 = env.sb.c.wr_accepted + env.sb.wq.size();
    e0 = slow_is_w ? env.wmon.cycles : env.rmon.cycles;
    t0 = $realtime;
    wait_slow(cfg.target_writes);
    w1 = env.sb.c.wr_accepted + env.sb.wq.size();
    e1 = slow_is_w ? env.wmon.cycles : env.rmon.cycles;
    t1 = $realtime;
    thr_words       = w1 - w0;
    thr_slow_edges  = e1 - e0;
    thr_words_per_s = real'(thr_words) / ((t1 - t0) * 1.0e-9);
    thr_efficiency  = real'(thr_words) / real'(thr_slow_edges);
  endtask

  // --------------------------------------------------------------- sequencer
  initial begin
    // Power-on: arst_n starts high and falls half a picosecond later, so the
    // asynchronous resets see a real falling edge (a 2-state simulator starts
    // every variable at 0, which would otherwise leave the async-reset flops
    // un-reset until their first clock edge)
    arst_n               = 1'b1;
    // The reset synchronizers' power-up state is unknown in hardware; start
    // them released so the power-on assertion is a real falling edge on the
    // domain resets as well
    u_wrst_sync.sync_chain = '1;
    u_rrst_sync.sync_chain = '1;
    wif.winc             = 1'b0;
    wif.wdata            = '0;
    rif.rinc             = 1'b0;
    reset_during_traffic = 0;
    deadlock             = 0;
    ended_early          = 0;
    stop_resets          = 0;
    t_sva_fail           = -1.0;
    sva_fail_seen        = 0;
    thr_words_per_s      = 0.0;
    thr_efficiency       = 0.0;
    thr_words            = 0;
    thr_slow_edges       = 0;
    #0;
    env = new(wif, rif, cfg, DUT_KIND == DUT_AXIS);
    set_arst(1'b0);
    `FIFO_INFO($sformatf(
               "tb_async_fifo: dut=%s DW=%0d AW=%0d SYNC=%0d profile=%s wper=%0dps rper=%0dps seed=%0d",
               dut_name(dut_kind_e'(DUT_KIND)), DATA_WIDTH, ADDR_WIDTH, SYNC_STAGES,
               profile_name(cfg.profile), cfg.wper_ps, cfg.rper_ps, cfg.seed));

    // Reset: hold for a random time of at least 3 slow periods, release at a
    // random phase
    wait_slow(3);
    wait_random_phase();
    set_arst(1'b1);

    fork
      watchdog();
    join_none

    if (cfg.profile == PROF_LATENCY) begin
      // Monitors and scoreboard still check every transfer
      fork
        env.wmon.run();
        env.rmon.run();
      join_none
      wait_slow(SYNC_STAGES + 4);
      latency_bench();
    end else begin
      env.start();
      if (cfg.profile == PROF_RANDOM_RESET) fork reset_injector(); join_none
      if (cfg.profile == PROF_THROUGHPUT) throughput_bench();
      else begin
        // Traffic phase
        while (env.sb.c.wr_accepted + env.sb.wq.size() < cfg.target_writes && !deadlock &&
               !ended_early) begin
          @(posedge wif.wclk);
          if (stop_on_fail && (env.sb.errors() != 0 || sva_pkg::fail_count != 0)) begin
            ended_early = 1;
            break;
          end
        end
      end
      // Drain phase: no more writes, reader always ready
      stop_resets = 1;
      wait (arst_n);
      env.sh.stop_writes = 1;
      env.sh.force_reads = 1;
    end

    // Wait until both domains agree the FIFO is empty and nothing is in flight
    begin
      int unsigned quiet;
      quiet = 0;
      while (quiet < 4 * SYNC_STAGES + 8 && !deadlock && !ended_early) begin
        wait_slow(1);
        if (rif.rempty && !wif.winc) quiet++;
        else quiet = 0;
      end
    end
    env.sb.finish($realtime);
    check_monitor_consistency();
    write_json();
    $finish;
  end

  // Guard against monitor sampling races: the operations the monitors counted
  // since the last reset must equal the DUT's own binary pointers (mod 2^(N+1)).
  int unsigned monitor_inconsistent;
  task automatic check_monitor_consistency();
    logic [ADDR_WIDTH:0] w_exp, r_exp, w_dut, r_dut;
    monitor_inconsistent = 0;
    w_exp = (ADDR_WIDTH + 1)'(env.sb.wr_since_reset);
    r_exp = (ADDR_WIDTH + 1)'(env.sb.rd_since_reset);
    w_dut = dut_wptr_bin;
    r_dut = dut_rptr_bin;
    if (w_dut != w_exp || r_dut != r_exp) begin
      monitor_inconsistent = 1;
      `FIFO_ERR($sformatf("monitor/DUT pointer mismatch: writes %0d vs wptr %0d, reads %0d vs rptr %0d",
                          w_exp, w_dut, r_exp, r_dut));
    end
  endtask

  // ----------------------------------------------------------------- summary
  function automatic string jnum_list_i(int unsigned q[$]);
    string s;
    s = "[";
    foreach (q[i]) s = {s, (i == 0) ? "" : ",", $sformatf("%0d", q[i])};
    return {s, "]"};
  endfunction

  function automatic string jnum_list_r(real q[$]);
    string s;
    s = "[";
    foreach (q[i]) s = {s, (i == 0) ? "" : ",", $sformatf("%0.3f", q[i])};
    return {s, "]"};
  endfunction

  function automatic string hex128(word_t v);
    return $sformatf("\"%0h\"", v);
  endfunction

  task automatic write_json();
    int fd;
    sb_counts_t c;
    int unsigned bins_hit, bins_def, occ_hit;
    bit pass;
    longint unsigned errs;
    string res;
    c = env.sb.c;

    occ_hit  = env.sb.occ_levels_hit();
    bins_def = 8 + DEPTH + 1;
    bins_hit = occ_hit + (env.wmon.full_asserted != 0) + (env.rmon.empty_asserted != 0) +
               (c.wr_rejected_full != 0) + (c.rd_rejected_empty != 0) +
               (env.sb.simultaneous != 0) + (env.sb.wrap_w != 0) + (env.sb.wrap_r != 0) +
               (reset_during_traffic != 0);

    errs = env.sb.errors();
    pass = (errs == 0) && (sva_pkg::fail_count == 0) && !deadlock && (c.wr_accepted != 0) &&
           (monitor_inconsistent == 0);
    res  = pass ? "PASS" : "FAIL";

    fd = $fopen(json_path, "w");
    if (fd == 0) $fatal(1, "[TB_ERR] cannot open %s", json_path);
    $fwrite(fd, "{\n");
    $fwrite(fd, " \"schema\": \"rtl-regression-v1\",\n");
    $fwrite(fd, " \"project\": \"async_fifo\",\n");
    $fwrite(fd, " \"bench\": \"tb_async_fifo\",\n");
    $fwrite(fd, " \"test\": \"%s\",\n", profile_name(cfg.profile));
    $fwrite(fd, " \"seed\": %0d,\n", cfg.seed);
    $fwrite(fd, " \"config\": {\"dut\": \"%s\", \"data_width\": %0d, \"addr_width\": %0d, ",
            dut_name(dut_kind_e'(DUT_KIND)), DATA_WIDTH, ADDR_WIDTH);
    $fwrite(fd, "\"depth\": %0d, \"sync_stages\": %0d, \"en_level\": %0d, ", DEPTH, SYNC_STAGES,
            EN_LEVEL);
    $fwrite(fd, "\"profile\": %0d, \"wper_ps\": %0d, \"rper_ps\": %0d, \"jitter_ppm\": %0d, ",
            cfg.profile, cfg.wper_ps, cfg.rper_ps, cfg.jitter_ppm);
    $fwrite(fd, "\"wphase_ps\": %0d, \"rphase_ps\": %0d, \"target_writes\": %0d},\n", wphase_ps,
            rphase_ps, cfg.target_writes);
    $fwrite(fd, " \"counts\": {\"wr_attempted\": %0d, \"wr_accepted\": %0d, ", c.wr_attempted,
            c.wr_accepted);
    $fwrite(fd, "\"wr_rejected_full\": %0d, \"rd_attempted\": %0d, \"rd_accepted\": %0d, ",
            c.wr_rejected_full, c.rd_attempted, c.rd_accepted);
    $fwrite(fd, "\"rd_rejected_empty\": %0d, \"compared\": %0d, \"mismatches\": %0d, ",
            c.rd_rejected_empty, c.compared, c.mismatches);
    $fwrite(fd, "\"overflows\": %0d, \"underflows\": %0d, \"missing\": %0d, \"flushed\": %0d, ",
            c.overflows, c.underflows, c.missing, c.flushed);
    $fwrite(fd, "\"resets\": %0d, \"occ_max\": %0d, \"occ_min\": %0d, ", c.resets, c.occ_max,
            c.occ_min);
    $fwrite(fd, "\"assert_failures\": %0d, \"check_failures\": %0d, \"deadlock\": %0d, ",
            sva_pkg::fail_count, errs, deadlock);
    $fwrite(fd, "\"monitor_inconsistent\": %0d},\n", monitor_inconsistent);
    $fwrite(fd, " \"coverage\": {\"full_asserted\": %0d, \"empty_asserted\": %0d, ",
            env.wmon.full_asserted, env.rmon.empty_asserted);
    $fwrite(fd, "\"write_while_full\": %0d, \"read_while_empty\": %0d, \"simultaneous\": %0d, ",
            c.wr_rejected_full, c.rd_rejected_empty, env.sb.simultaneous);
    $fwrite(fd, "\"wrap_w\": %0d, \"wrap_r\": %0d, \"reset_during_traffic\": %0d, ",
            env.sb.wrap_w, env.sb.wrap_r, reset_during_traffic);
    $fwrite(fd, "\"occupancy_hist\": [");
    foreach (env.sb.occ_hist[i]) $fwrite(fd, "%s%0d", (i == 0) ? "" : ",", env.sb.occ_hist[i]);
    $fwrite(fd, "], \"bins_hit\": %0d, \"bins_defined\": %0d},\n", bins_hit, bins_def);
    $fwrite(fd, " \"sva\": {\"properties\": %0d, \"evaluations\": %0d, \"failures\": %0d, ",
            sva_stats_pkg::n_props, sva_stats_pkg::n_evals, sva_pkg::fail_count);
    $fwrite(fd, "\"gray_transitions\": %0d, \"gray_src_transitions\": %0d, ",
            sva_stats_pkg::gray_transitions, sva_stats_pkg::gray_src_transitions);
    $fwrite(fd, "\"gray_violations\": %0d, \"gray_multistep\": %0d},\n",
            sva_stats_pkg::gray_violations, sva_stats_pkg::gray_multistep);
    $fwrite(fd, " \"timing\": {\"sim_time_ns\": %0.3f, \"wclk_cycles\": %0d, \"rclk_cycles\": %0d, ",
            $realtime, env.wmon.cycles, env.rmon.cycles);
    $fwrite(fd, "\"first_fail_ns\": %0.3f, \"first_sva_fail_ns\": %0.3f, \"release_ns\": %0.3f",
            env.sb.first_fail.valid ? env.sb.first_fail.t : -1.0, t_sva_fail, t_release);
    if (cfg.profile == PROF_THROUGHPUT)
      $fwrite(fd, ", \"thr_words\": %0d, \"thr_slow_edges\": %0d, \"thr_words_per_s\": %0.1f, \"thr_efficiency\": %0.6f",
              thr_words, thr_slow_edges, thr_words_per_s, thr_efficiency);
    if (cfg.profile == PROF_LATENCY) begin
      $fwrite(fd, ", \"lat_w2r_edges\": %s, \"lat_w2r_ns\": %s", jnum_list_i(lat_w2r_edges),
              jnum_list_r(lat_w2r_ns));
      $fwrite(fd, ", \"lat_full_edges\": %s, \"lat_full_ns\": %s", jnum_list_i(lat_full_edges),
              jnum_list_r(lat_full_ns));
    end
    $fwrite(fd, "},\n");
    $fwrite(fd, " \"first_failure\": {\"valid\": %0d, \"kind\": \"%s\", \"expected\": %s, ",
            env.sb.first_fail.valid, env.sb.first_fail.kind, hex128(env.sb.first_fail.expected));
    $fwrite(fd, "\"actual\": %s, \"wr_index\": %0d, \"rd_index\": %0d},\n",
            hex128(env.sb.first_fail.actual), env.sb.first_fail.wr_index,
            env.sb.first_fail.rd_index);
    $fwrite(fd, " \"txn_hash\": \"%016h\",\n", env.sb.hash);
    $fwrite(fd, " \"result\": \"%s\"\n", res);
    $fwrite(fd, "}\n");
    $fclose(fd);
    `FIFO_INFO($sformatf(
               "%s: writes %0d reads %0d compared %0d mismatches %0d sva_fail %0d deadlock %0d cov %0d/%0d -> %s",
               profile_name(cfg.profile), c.wr_accepted, c.rd_accepted, c.compared, c.mismatches,
               sva_pkg::fail_count, deadlock, bins_hit, bins_def, json_path));
  endtask

endmodule : tb_async_fifo

`default_nettype wire
