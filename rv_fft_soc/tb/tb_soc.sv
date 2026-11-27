// tb_soc.sv -- system bench for rtl/soc_top.sv (Phase 7 onwards).
//
// Two independent clocks (+t_cpu / +t_dsp in ps, random initial phase), one
// external reset through the two rst_sync instances (power-on convention of
// Project 1: synchronizers start released, ext_rst_n falls 1 ps after time 0;
// +rst_order=cpu_first|dsp_first delays one domain's clock start so its reset
// releases first). Firmware: +hex / +dhex (sw/build_fw.py). The run ends on a
// TIMER.TEST signature (0x600D_C0DE PASS, 0xFAcc_iiii FAIL), a halt of the
// hart, or +max_cycles (clk_cpu cycles). MISO is looped back to MOSI.
//
// Checks during the run: every bound checker (Project 1 FIFO / reset / stream
// checkers, Project 2 FFT checkers, mmio2axil_sva, tb/sva/soc_binds.sv), the
// RV32I MMIO contract C2 against the real core, and at the end exactly one AR
// per retired MMIO load and one AW + W per retired MMIO store.
// Scoreboards on both stream FIFOs: every beat written into the TX FIFO
// (clk_cpu) must come out at the FFT input (clk_dsp) once, in order, with its
// TLAST, and every FFT output beat must come out of the RX FIFO likewise.
// STATS: cycles, MMIO counts, the longest MMIO stall (clk_cpu cycles an MMIO
// instruction spent in MEM), frames and samples through the FFT ports, and
// per detection layer (firmware signature, scoreboard, assertions) whether
// and at which clk_cpu cycle it first flagged a problem (fault campaign).

`default_nettype none

module tb_soc;
  parameter int LOG2_N         = 8;
  parameter int RX_ADDR_W      = LOG2_N;
  parameter int ALLOW_SMALL_RX = 0;
  parameter int WDT_CYCLES     = 64 << LOG2_N;
  parameter int PRECISE        = 0;  // core configuration (soc_top; scripts/soclib.py CORES)
  parameter int EN_M           = 0;
  parameter int EN_C           = 0;
  parameter int EN_DMA         = 0;  // Project 5: DMA, interrupt controller, stream routers
  parameter int EN_KF          = 0;  // Project 6: kf_accel, its stream ports and (SOC_PLANT_IO) the plant
  parameter     DMA_COHERENCY  = "snoop";
  parameter int EN_SDRAM       = 0;  // Project 7: crossbar, window bridge, SDRAM controller and the device(s)
  parameter int SDRAM_DQ       = 16;
  parameter     SDRAM_GRADE    = "6A";
  parameter int EN_DEBUG       = 0;  // Project 8: JTAG debug; +jtag_rbb=<port> lets OpenOCD drive the pins

  int unsigned t_cpu, t_dsp, max_cycles;
  string       rst_order, hex_file, dhex_file;
  logic        clk_cpu = 1'b0, clk_dsp = 1'b0;
  logic        ext_rst_n = 1'b1;
  int unsigned delay_cpu, delay_dsp;

  initial begin
    int unsigned seed;
    if (!$value$plusargs("t_cpu=%d", t_cpu)) t_cpu = 10000;
    if (!$value$plusargs("t_dsp=%d", t_dsp)) t_dsp = 7000;
    if (!$value$plusargs("seed=%d", seed)) seed = 1;
    if (!$value$plusargs("rst_order=%s", rst_order)) rst_order = "any";
    void'($urandom(seed));
    delay_cpu = $urandom % 5000;
    delay_dsp = $urandom % 5000;
    // one domain's clock starts late, so it is still in reset when the other releases
    if (rst_order == "cpu_first") delay_dsp += 40 * t_dsp;
    if (rst_order == "dsp_first") delay_cpu += 40 * t_cpu;
  end
  initial begin
    #1;  // after the plusargs
    #(1ps * delay_cpu);
    forever #(1ps * (t_cpu / 2)) clk_cpu = ~clk_cpu;
  end
  initial begin
    #1;
    #(1ps * delay_dsp);
    forever #(1ps * (t_dsp / 2)) clk_dsp = ~clk_dsp;
  end

  logic        spi_mosi, spi_sclk, spi_cs_n;
  logic        halted, test_we, console_we;
  logic [3:0]  halt_cause;
  logic [31:0] halt_pc, test_value;
  logic [7:0]  console_char;

  // SDRAM pins (EN_SDRAM; the devices are below)
  wire                  sd_clk, sd_cke, sd_cs_n, sd_ras_n, sd_cas_n, sd_we_n;
  wire [1:0]            sd_ba;
  wire [12:0]           sd_a;
  wire [SDRAM_DQ/8-1:0] sd_dqm;
  wire [SDRAM_DQ-1:0]   sd_dq;

  // ----------------------------------------------- debug halt latency (EN_DEBUG): clk_cpu cycles from the
  // debug module's halt request to the hart's halted flag, for every request that finds the hart running
  if (EN_DEBUG != 0) begin : g_halt_lat
    longint unsigned n_halt = 0, lat_min = '1, lat_max = 0, lat_sum = 0, lat_now = 0;
    logic waiting = 1'b0;
    always @(posedge clk_cpu) begin
      if (u_soc.dbg_halted) begin
        if (waiting) begin
          n_halt++; lat_sum += lat_now;
          if (lat_now < lat_min) lat_min = lat_now;
          if (lat_now > lat_max) lat_max = lat_now;
        end
        waiting = 1'b0;
      end else if (u_soc.dbg_halt_req) begin
        if (!waiting) lat_now = 0;
        waiting = 1'b1;
        lat_now++;
      end else waiting = 1'b0;
    end
    final if (n_halt > 0)
      $display("DBG_HALT_STATS halts=%0d lat_min=%0d lat_max=%0d lat_mean_x100=%0d", n_halt, lat_min, lat_max,
               lat_sum * 100 / n_halt);
  end

  // ----------------------------------------------- JTAG (EN_DEBUG): OpenOCD over remote_bitbang (rv_debug)
  // +jtag_rbb=<port>: wait for OpenOCD, then apply its pin commands, one per +jtag_edge_ps (default
  // 2 clk_cpu periods, TCK = clk_cpu / 4), letting +jtag_idle_ps pass whenever it sends nothing. The run
  // then ends only when OpenOCD quits (the firmware's end is still checked and reported).
  logic tck = 1'b0, tms = 1'b1, tdi = 1'b0, trst_n = 1'b1, jtag_srst = 1'b0, jtag_on = 1'b0, jtag_done = 1'b0;
  wire  tdo;
  import "DPI-C" function int rbb_open(input int port);
  import "DPI-C" function int rbb_step(input int tdo_v);
  import "DPI-C" function longint rbb_commands();
  int unsigned jtag_edge_ps, jtag_idle_ps;
  longint unsigned tck_rises = 0;      // TCK cycles OpenOCD spent (rv_debug Phase 6 cost metrics)
  initial begin
    int port, c;
    if (EN_DEBUG != 0 && $value$plusargs("jtag_rbb=%d", port)) begin
      jtag_on = 1'b1;
      #2;
      if (!$value$plusargs("jtag_edge_ps=%d", jtag_edge_ps)) jtag_edge_ps = 2 * t_cpu;
      if (!$value$plusargs("jtag_idle_ps=%d", jtag_idle_ps)) jtag_idle_ps = 50 * t_cpu;
      void'(rbb_open(port));
      forever begin
        c = rbb_step(int'(tdo));
        if (c < 0) #(1ps * jtag_idle_ps);
        else if (c < 8) begin
          if (c[2] && !tck) tck_rises++;
          {tck, tms, tdi} = c[2:0];
          #(1ps * jtag_edge_ps);
        end else if (c >= 16 && c < 20) begin
          trst_n = !c[1];
          jtag_srst = c[0];
          #(1ps * jtag_edge_ps);
        end else break;
      end
      $display("RBB_STATS commands=%0d tck_cycles=%0d", rbb_commands(), tck_rises);
      jtag_done = 1'b1;
    end
  end

  // the debug block's reset synchronizers follow the same power-on convention as u_rst_cpu / u_rst_dsp below
  // (they start released, so ext_rst_n's first assertion is a real reset edge for the flops they reset)
  generate
    if (EN_DEBUG != 0) begin : g_dbg_por
      initial begin
        u_soc.g_debug.u_rst_dbg.sync_chain = '1;
        u_soc.g_debug.u_debug.u_rst_tck.sync_chain = '1;
      end
    end
  endgenerate

  soc_top #(.LOG2_N(LOG2_N), .RX_ADDR_W(RX_ADDR_W), .ALLOW_SMALL_RX(ALLOW_SMALL_RX), .WDT_CYCLES(WDT_CYCLES),
            .PRECISE(PRECISE), .EN_M(EN_M), .EN_C(EN_C), .EN_DMA(EN_DMA), .EN_KF(EN_KF),
            .DMA_COHERENCY(DMA_COHERENCY), .EN_SDRAM(EN_SDRAM), .SDRAM_DQ(SDRAM_DQ), .SDRAM_GRADE(SDRAM_GRADE),
            .EN_DEBUG(EN_DEBUG))
      u_soc (
      .clk_cpu(clk_cpu), .clk_dsp(clk_dsp), .ext_rst_n(ext_rst_n && !jtag_srst),
      .tck(tck), .tms(tms), .tdi(tdi), .trst_n(trst_n), .tdo(tdo),
      .spi_miso(spi_mosi), .spi_mosi(spi_mosi), .spi_sclk(spi_sclk), .spi_cs_n(spi_cs_n),
      .halted(halted), .halt_cause(halt_cause), .halt_pc(halt_pc),
      .test_we(test_we), .test_value(test_value), .console_we(console_we), .console_char(console_char),
      .sdram_clk(sd_clk), .sdram_cke(sd_cke), .sdram_cs_n(sd_cs_n), .sdram_ras_n(sd_ras_n), .sdram_cas_n(sd_cas_n),
      .sdram_we_n(sd_we_n), .sdram_ba(sd_ba), .sdram_a(sd_a), .sdram_dqm(sd_dqm), .sdram_dq(sd_dq));

  // ----------------------------------------------- the SDRAM device(s) (EN_SDRAM)
  // The behavioural model of deps/sdram_ctrl (data sheet behaviour, no timing checks; the bus checkers and
  // the controller's own block regression check timing). Micron's MT48LC16M16A2 model cannot be used here:
  // this simulator (Verilator 5.030) rejects its delayed tri-state assignment to DQ ("Dq_reg <= #tOH 'z":
  // unsupported tristate construct), so it runs only in the controller's xsim regression (ctrl_micron).
  // The controller's timing and refresh interval are in cycles of 125 MHz: SDRAM tests run with +t_cpu=8000.
  generate
    if (EN_SDRAM != 0) begin : g_sdram_dev
      for (genvar d = 0; d < SDRAM_DQ / 16; d++) begin : g_dev
        sdram_model u_dev (.clk(sd_clk), .cke(sd_cke), .cs_n(sd_cs_n), .ras_n(sd_ras_n), .cas_n(sd_cas_n),
                           .we_n(sd_we_n), .ba(sd_ba), .a(sd_a), .dqm(sd_dqm[2 * d +: 2]), .dq(sd_dq[16 * d +: 16]));
      end
    end
  endgenerate

  // ------------------------------------------------------- run monitoring
  int          errors, cycles, mmio_loads, mmio_stores, ar_hs, aw_hs, w_hs, b2b, n_wdt, n_orphan, n_err;
  int          stall, max_stall, max_stall_pc;
  int          fft_in, fft_out, frames_out;
  logic        prev_ready;
  logic [31:0] prev_mem_pc;

  task automatic fail(string msg);
    errors++;
    if (errors <= 20) $display("[FAIL] t=%0t: %s", $time, msg);
  endtask

  always_ff @(posedge clk_cpu) begin
    if (!u_soc.cpu_rst_n) begin
      cycles <= 0; mmio_loads <= 0; mmio_stores <= 0; ar_hs <= 0; aw_hs <= 0; w_hs <= 0; b2b <= 0;
      n_wdt <= 0; n_orphan <= 0; n_err <= 0; prev_ready <= 1'b0; prev_mem_pc <= '0; stall <= 0;
      max_stall <= 0; max_stall_pc <= 0;
    end else begin
      cycles <= cycles + 1;
      if (u_soc.br_arvalid && u_soc.br_arready) ar_hs <= ar_hs + 1;
      if (u_soc.br_awvalid && u_soc.br_awready) aw_hs <= aw_hs + 1;
      if (u_soc.br_wvalid && u_soc.br_wready) w_hs <= w_hs + 1;
      if (u_soc.wdt_event) n_wdt <= n_wdt + 1;
      if (u_soc.orphan_event) n_orphan <= n_orphan + 1;
      if (u_soc.err_valid) n_err <= n_err + 1;
      if (u_soc.mmio_req) begin
        if (u_soc.mmio_ready) begin
          if (u_soc.mmio_wr_en) mmio_stores <= mmio_stores + 1;
          else mmio_loads <= mmio_loads + 1;
          if (stall + 1 > max_stall) begin
            max_stall    <= stall + 1;
            max_stall_pc <= u_soc.u_core.ex_mem_pc;
          end
          stall <= 0;
        end else stall <= stall + 1;
      end
      prev_ready  <= u_soc.mmio_req && u_soc.mmio_ready;
      prev_mem_pc <= u_soc.u_core.ex_mem_pc;
      if (prev_ready && u_soc.mmio_req) begin
        b2b <= b2b + 1;
        if (u_soc.u_core.ex_mem_pc == prev_mem_pc)
          fail($sformatf("C2: MMIO instruction at PC 0x%08h still in MEM after mmio_ready", prev_mem_pc));
      end
      if (console_we) $write("%c", console_char);
    end
  end

  always_ff @(posedge clk_dsp) begin
    if (!u_soc.dsp_rst_n) begin
      fft_in <= 0; fft_out <= 0; frames_out <= 0;
    end else begin
      if (u_soc.fi_tvalid && u_soc.fi_tready) fft_in <= fft_in + 1;
      if (u_soc.fo_tvalid && u_soc.fo_tready) begin
        fft_out <= fft_out + 1;
        if (u_soc.fo_tlast) frames_out <= frames_out + 1;
      end
    end
  end

  // ------------------------------------------- MMIO latency histograms
  // latency = clk_cpu cycles an MMIO instruction spends in MEM, per slave
  // (0-4 as in memory_map.md, 5 = unmapped) and direction; 1..255, 256 = more
  int          lat_hist[10][2][257];   // 0-4 the v1.0 slaves, 5 any other address, 6-9 the v2.1 kf slaves
  int          lat_start;
  bit          lat_active;
  function automatic int slave_idx(logic [31:0] a);
    if ((a & 32'hFFFF_FFF0) == 32'h8000_0000) return 0;
    if ((a & 32'hFFFF_FF00) == 32'h8001_0000) return 1;
    if ((a & 32'hFFFF_FFF0) == 32'h8002_0000) return 2;
    if ((a & 32'hFFFF_FFF0) == 32'h8003_0000) return 3;
    if ((a & 32'hFFFF_FFC0) == 32'h8004_0000) return 4;
    if ((a & 32'hFFFF_C000) == 32'h8008_0000) return 6;   // kf_top
    if ((a & 32'hFFFF_FFF0) == 32'h8008_4000) return 7;   // kf TX port
    if ((a & 32'hFFFF_FFF0) == 32'h8008_4010) return 8;   // kf RX port
    if ((a & 32'hFFFF_0000) == 32'h8009_0000) return 9;   // plant_io
    return 5;
  endfunction
  initial lat_active = 0;
  always @(posedge clk_cpu) begin
    if (u_soc.cpu_rst_n && u_soc.mmio_req) begin
      if (!lat_active) begin
        lat_active = 1;
        lat_start = cycles;
      end
      if (u_soc.mmio_ready) begin
        int l = cycles - lat_start + 1;
        lat_hist[slave_idx(u_soc.mmio_addr)][u_soc.mmio_wr_en ? 1 : 0][l > 256 ? 256 : l]++;
        lat_active = 0;  // a request in the next cycle is a new instruction (C5)
      end
    end
  end

  // ------------------------------------------------- frame timeline (+dma_trace, Project 5 benchmarks)
  // One line per event, stamped with the TIMER's own cycle count (what the firmware's
  // TIMER_CYCLE_LO reads), so scripts/dma_phases.py can line them up with the firmware's
  // per-frame cycle counts: first / last beat into the TX FIFO, first / last beat out of the
  // RX FIFO, the external interrupt line rising, and every trap the core takes.
  bit dma_trace;
  logic in_tx, in_rx, irq_q;
  int rx_stall, rx_empty;
  initial dma_trace = $test$plusargs("dma_trace");
  always @(posedge clk_cpu) begin
    if (dma_trace && u_soc.cpu_rst_n) begin
      if (u_soc.tf_tvalid && u_soc.tf_tready) begin
        if (!in_tx) $display("TRACE %0d tx_first", u_soc.u_timer.cycle);
        if (u_soc.tf_tlast) $display("TRACE %0d tx_last", u_soc.u_timer.cycle);
        in_tx <= !u_soc.tf_tlast;
      end
      if (u_soc.rf_tvalid && u_soc.rf_tready) begin
        if (!in_rx) begin
          $display("TRACE %0d rx_first", u_soc.u_timer.cycle);
          rx_stall = 0; rx_empty = 0;
        end
        if (u_soc.rf_tlast) $display("TRACE %0d rx_last stalled %0d empty %0d", u_soc.u_timer.cycle, rx_stall, rx_empty);
        in_rx <= !u_soc.rf_tlast;
      end else if (in_rx) begin
        // inside an output frame: why no beat this cycle
        if (u_soc.rf_tvalid) rx_stall++;
        else rx_empty++;
      end
      if (u_soc.irq_external && !irq_q) $display("TRACE %0d irq_rise", u_soc.u_timer.cycle);
      irq_q <= u_soc.irq_external;
      if (u_soc.u_core.trap_taken) $display("TRACE %0d trap", u_soc.u_timer.cycle);
    end else begin
      in_tx <= 1'b0; in_rx <= 1'b0; irq_q <= 1'b0;
    end
  end

  // +axi_trace (Project 7, sdram_ctrl Phase 1): every handshake on the DMA's AXI4 link to the data
  // RAM port, stamped with the TIMER cycle, for sdram_ctrl/scripts/record_traces.py:
  //   AXTR <cycle> AR|AW <id> <addr hex> <len> <size>   request accepted
  //   AXTR <cycle> W1 / WL                              first / last W beat of a burst
  //   AXTR <cycle> RL <id> / B <id>                      last R beat / write response
  // Simulation only, and silent without the plusarg (every earlier run is unchanged).
  bit axi_trace;
  logic tr_w_mid;
  initial axi_trace = $test$plusargs("axi_trace");
  always @(posedge clk_cpu) begin
    if (axi_trace && u_soc.cpu_rst_n) begin
      if (u_soc.d_arvalid && u_soc.d_arready)
        $display("AXTR %0d AR %0d %h %0d %0d", u_soc.u_timer.cycle, u_soc.d_arid, u_soc.d_araddr, u_soc.d_arlen, u_soc.d_arsize);
      if (u_soc.d_awvalid && u_soc.d_awready)
        $display("AXTR %0d AW %0d %h %0d %0d", u_soc.u_timer.cycle, u_soc.d_awid, u_soc.d_awaddr, u_soc.d_awlen, u_soc.d_awsize);
      if (u_soc.d_wvalid && u_soc.d_wready) begin
        if (!tr_w_mid) $display("AXTR %0d W1", u_soc.u_timer.cycle);
        if (u_soc.d_wlast) $display("AXTR %0d WL", u_soc.u_timer.cycle);
        tr_w_mid <= !u_soc.d_wlast;
      end
      if (u_soc.d_rvalid && u_soc.d_rready && u_soc.d_rlast) $display("AXTR %0d RL %0d", u_soc.u_timer.cycle, u_soc.d_rid);
      if (u_soc.d_bvalid && u_soc.d_bready) $display("AXTR %0d B %0d", u_soc.u_timer.cycle, u_soc.d_bid);
    end else tr_w_mid <= 1'b0;
  end

  // +dbg_rx=<from>: per clk_cpu cycle for 400 cycles, the RX FIFO's state (debugging aid)
  int dbg_from;
  initial if (!$value$plusargs("dbg_rx=%d", dbg_from)) dbg_from = -1;
  always @(posedge clk_cpu)
    if (dbg_from >= 0 && u_soc.u_timer.cycle >= dbg_from && u_soc.u_timer.cycle < dbg_from + 400)
      $display("DBG %0d rf_v %0d rf_r %0d rd_level %0d wr_level %0d fo_v %0d fo_r %0d", u_soc.u_timer.cycle,
               u_soc.rf_tvalid, u_soc.rf_tready, u_soc.rx_rd_level, u_soc.rx_wr_level, u_soc.fo_tvalid, u_soc.fo_tready);

  // the FFT's own ports (clk_dsp), stamped with the same clk_cpu TIMER count
  logic in_fi, in_fo;
  always @(posedge clk_dsp) begin
    if (dma_trace && u_soc.dsp_rst_n) begin
      if (u_soc.fi_tvalid && u_soc.fi_tready) begin
        if (!in_fi) $display("TRACE %0d fft_in_first", u_soc.u_timer.cycle);
        if (u_soc.fi_tlast) $display("TRACE %0d fft_in_last", u_soc.u_timer.cycle);
        in_fi <= !u_soc.fi_tlast;
      end
      if (u_soc.fo_tvalid && u_soc.fo_tready) begin
        if (!in_fo) $display("TRACE %0d fft_out_first", u_soc.u_timer.cycle);
        if (u_soc.fo_tlast) $display("TRACE %0d fft_out_last", u_soc.u_timer.cycle);
        in_fo <= !u_soc.fo_tlast;
      end
    end else begin
      in_fi <= 1'b0; in_fo <= 1'b0;
    end
  end

  generate
    if (EN_DMA != 0) begin : g_dma_trace
      // DMA builds: channel starts (register writes) and completions (DONE rising)
      logic done_q0, done_q1;
      always @(posedge clk_cpu) begin
        if (dma_trace && u_soc.cpu_rst_n) begin
          if (u_soc.g_dma.u_dma.start_p[1] && !u_soc.g_dma.u_dma.busy[1]) $display("TRACE %0d s2mm_start", u_soc.u_timer.cycle);
          if (u_soc.g_dma.u_dma.start_p[0] && !u_soc.g_dma.u_dma.busy[0]) $display("TRACE %0d mm2s_start", u_soc.u_timer.cycle);
          if (u_soc.g_dma.u_dma.done[0] && !done_q0) $display("TRACE %0d mm2s_done", u_soc.u_timer.cycle);
          if (u_soc.g_dma.u_dma.done[1] && !done_q1) $display("TRACE %0d s2mm_done", u_soc.u_timer.cycle);
        end
        done_q0 <= u_soc.g_dma.u_dma.done[0];
        done_q1 <= u_soc.g_dma.u_dma.done[1];
      end
    end
  endgenerate

  // ------------------------------------------------- stream scoreboards
  logic [32:0] tx_sb[$], rx_sb[$];
  int          sb_mismatches, sb_first_cycle, sva_first_cycle;
  int unsigned sva_seen;
  initial begin
    sb_mismatches = 0;
    sb_first_cycle = -1;
    sva_first_cycle = -1;
    sva_seen = 0;
  end
  task automatic sb_fail(string msg);
    sb_mismatches++;
    if (sb_first_cycle < 0) sb_first_cycle = cycles;
    if (sb_mismatches <= 10) $display("[FAIL] t=%0t scoreboard: %s", $time, msg);
  endtask
  always @(posedge clk_cpu) begin
    if (u_soc.cpu_rst_n) begin
      // at the FIFOs' clk_cpu ports (tf_*, rf_*): the PIO ports, or with EN_DMA whichever side the
      // stream routers select, so the same check covers programmed I/O and DMA frames
      if (u_soc.tf_tvalid && u_soc.tf_tready) tx_sb.push_back({u_soc.tf_tlast, u_soc.tf_tdata});
      if (u_soc.rf_tvalid && u_soc.rf_tready) begin
        if (rx_sb.size() == 0) sb_fail($sformatf("RX FIFO delivered 0x%08h with nothing written", u_soc.rf_tdata));
        else begin
          logic [32:0] e = rx_sb.pop_front();
          if ({u_soc.rf_tlast, u_soc.rf_tdata} !== e)
            sb_fail($sformatf("RX FIFO delivered %0b/0x%08h, expected %0b/0x%08h", u_soc.rf_tlast, u_soc.rf_tdata,
                              e[32], e[31:0]));
        end
      end
      if (sva_pkg::fail_count != sva_seen) begin
        if (sva_first_cycle < 0) sva_first_cycle = cycles;
        sva_seen = sva_pkg::fail_count;
      end
    end else begin
      // a reset (the power-on one, or v2.3's debugger ndmreset in the middle of a run) empties both stream
      // FIFOs, so their expected contents go too (empty at power-on: no change for runs without a debugger)
      tx_sb.delete();
      rx_sb.delete();
    end
  end
  always @(posedge clk_dsp) begin
    if (u_soc.dsp_rst_n) begin
      if (u_soc.fo_tvalid && u_soc.fo_tready) rx_sb.push_back({u_soc.fo_tlast, u_soc.fo_tdata});
      if (u_soc.fi_tvalid && u_soc.fi_tready) begin
        if (tx_sb.size() == 0) sb_fail($sformatf("TX FIFO delivered 0x%08h with nothing written", u_soc.fi_tdata));
        else begin
          logic [32:0] e = tx_sb.pop_front();
          if ({u_soc.fi_tlast, u_soc.fi_tdata} !== e)
            sb_fail($sformatf("TX FIFO delivered %0b/0x%08h, expected %0b/0x%08h", u_soc.fi_tlast, u_soc.fi_tdata,
                              e[32], e[31:0]));
        end
      end
    end
  end

  // ------------------------------------------------------------------ main
  string       end_reason;
  logic [31:0] signature;
  bit          have_sig;
  int          fw_cycle = -1;

  initial begin
    errors = 0;
    have_sig = 0;
    u_soc.u_rst_cpu.sync_chain = '1;  // power-on convention (Project 1)
    u_soc.u_rst_dsp.sync_chain = '1;
    #1ps ext_rst_n = 1'b0;
    if (!$value$plusargs("hex=%s", hex_file)) begin
      $display("[FAIL] usage: +hex=<file> [+dhex=<file>] [+max_cycles=<n>] [+t_cpu] [+t_dsp] [+rst_order]");
      $finish;
    end
    if (!$value$plusargs("max_cycles=%d", max_cycles)) max_cycles = 5000000;
    #1 $readmemh(hex_file, u_soc.u_core.u_ram.iram);
    if ($value$plusargs("dhex=%s", dhex_file)) $readmemh(dhex_file, u_soc.u_core.u_ram.dram);
    #(1ps * (20 * (t_cpu > t_dsp ? t_cpu : t_dsp)));
    ext_rst_n = 1'b1;

    end_reason = "timeout";
    while (cycles < int'(max_cycles)) begin
      @(posedge clk_cpu);
      if (jtag_on && jtag_done) break;
      if (test_we && (test_value == 32'h600D_C0DE || test_value[31:24] == 8'hFA)) begin
        signature = test_value;
        have_sig = 1;
        end_reason = "signature";
        fw_cycle = cycles;
        break;
      end
      if (test_we) $display("[%0d] TEST progress 0x%08h", cycles, test_value);
      if (halted) begin
        end_reason = "halt";
        break;
      end
    end
    repeat (50) @(posedge clk_cpu);
    if (jtag_on) begin
      $display("[%0d] end of program (%s); waiting for OpenOCD to quit", cycles, end_reason);
      wait (jtag_done);
    end

    if (end_reason == "timeout")
      fail($sformatf("no end of program after %0d cycles (MEM PC 0x%08h)", max_cycles, u_soc.u_core.ex_mem_pc));
    if (have_sig && signature != 32'h600D_C0DE)
      fail($sformatf("firmware reported FAIL: code %0d, index %0d (0x%08h)", signature[23:16], signature[15:0],
                     signature));
    if (halted && !(have_sig && halt_cause == 4'd11))
      fail($sformatf("hart halted with cause %0d at PC 0x%08h", halt_cause, halt_pc));
    if (sb_mismatches) errors += sb_mismatches;
    if (ar_hs != mmio_loads || aw_hs != mmio_stores || w_hs != mmio_stores)
      fail($sformatf("exactly-once: %0d AR / %0d AW / %0d W handshakes for %0d MMIO loads and %0d stores",
                     ar_hs, aw_hs, w_hs, mmio_loads, mmio_stores));
    $display("STATS cycles=%0d t_cpu_ps=%0d t_dsp_ps=%0d mmio_loads=%0d mmio_stores=%0d back_to_back=%0d error_responses=%0d watchdog=%0d orphan=%0d max_mmio_stall=%0d max_stall_pc=0x%08h fft_samples_in=%0d fft_samples_out=%0d fft_frames_out=%0d signature=0x%08h end=%s fw_detect=%0d fw_cycle=%0d sb_mismatches=%0d sb_cycle=%0d sva_cycle=%0d check_failures=%0d assert_failures=%0d",
             cycles, t_cpu, t_dsp, mmio_loads, mmio_stores, b2b, n_err, n_wdt, n_orphan, max_stall, max_stall_pc,
             fft_in, fft_out, frames_out, have_sig ? signature : 32'h0, end_reason,
             (!have_sig || signature != 32'h600D_C0DE) ? 1 : 0, fw_cycle, sb_mismatches, sb_first_cycle,
             sva_first_cycle, errors, sva_pkg::fail_count);
    for (int s = 0; s < 10; s++)
      for (int d = 0; d < 2; d++)
        for (int l = 1; l <= 256; l++)
          if (lat_hist[s][d][l] != 0)
            $display("MMIOLAT slave=%0d dir=%s latency=%0d count=%0d", s, d ? "w" : "r", l, lat_hist[s][d][l]);
    if (errors == 0 && sva_pkg::fail_count == 0) $display("RESULT: PASS");
    else $display("RESULT: FAIL (%0d check failures, %0d assertion failures)", errors, sva_pkg::fail_count);
    $finish;
  end
endmodule

`default_nettype wire
