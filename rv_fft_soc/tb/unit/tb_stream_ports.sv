// tb_stream_ports.sv -- Phase 5 bench: axil2axis_tx and axis2axil_rx through
// the two Project 1 FIFOs, as in the SoC, with a clk_dsp-domain echo in place
// of the FFT:
//
//   AXI4-Lite BFM (clk_cpu) -> axil2axis_tx -> TX axis_async_fifo (cpu -> dsp)
//     -> echo (1-entry register with random input stalls, clk_dsp)
//     -> RX axis_async_fifo (dsp -> cpu) -> axis2axil_rx -> BFM
//
// +t_cpu / +t_dsp set the two clock periods in ps (equal values with
// +same_clock = one clock driving both sides: the single-clock loopback).
// Checks:
//   * every beat pushed through DATA / DATA_LAST comes out of RX DATA exactly
//     once, in order, with its TLAST (LAST_POPPED);
//   * blocking: a TX write waits while the TX FIFO is full, an RX read waits
//     while the RX FIFO is empty (counted), and nothing is lost;
//   * TX STATUS: after FREE = f, f pushes complete without a full stall;
//     FULL agrees with the FIFO;
//   * RX STATUS: after LEVEL = l, l pops complete without an empty stall;
//     HEAD_LAST predicts the next popped beat's TLAST; LAST_POPPED is the
//     TLAST of the last popped beat;
//   * error accesses (TX reads of DATA, TX writes of STATUS, partial strobes,
//     RX writes, unmapped offsets) answer SLVERR and neither push nor pop;
//   * axil_protocol_sva on both AXI4-Lite ports; Project 1's checkers on both
//     FIFOs (fifo_binds.sv) and axis_protocol_sva on the echo's ports.
// Outstanding beats (pushed, not yet popped) are kept <= TX_DEPTH + RX_DEPTH,
// so the path can always absorb them (the SoC deadlock rule, scaled).
//
// Plusargs: +seed +n=<operations> +profile=rand|stall|fast|frames
//           +t_cpu=<ps> +t_dsp=<ps> [+same_clock]

`default_nettype none

module tb_stream_ports;
  parameter int TX_AW = 4;
  parameter int RX_AW = 6;
  localparam int TX_DEPTH = 1 << TX_AW;
  localparam int RX_DEPTH = 1 << RX_AW;
  localparam logic [1:0] OKAY = 2'b00, SLVERR = 2'b10;

  // ----------------------------------------------------------------- clocks
  int unsigned t_cpu, t_dsp, seed, n_ops;
  bit          same_clock;
  logic        clk_cpu = 1'b0, clk_dsp_own = 1'b0, clk_dsp;
  initial begin
    if (!$value$plusargs("t_cpu=%d", t_cpu)) t_cpu = 10000;
    if (!$value$plusargs("t_dsp=%d", t_dsp)) t_dsp = 7000;
    if (!$value$plusargs("seed=%d", seed)) seed = 1;
    same_clock = $test$plusargs("same_clock");
    void'($urandom(seed));
  end
  initial begin
    #(1ps * ($urandom % 5000));  // random initial phase
    forever #(1ps * (t_cpu / 2)) clk_cpu = ~clk_cpu;
  end
  initial begin
    #(1ps * ($urandom % 5000));
    forever #(1ps * (t_dsp / 2)) clk_dsp_own = ~clk_dsp_own;
  end
  assign clk_dsp = same_clock ? clk_cpu : clk_dsp_own;

  // power-on reset as in Project 1's bench: high at time 0, falling 1 ps later,
  // so every asynchronous reset sees an edge before the first clock edge
  // The synchronizers' power-up state is unknown in hardware: start them
  // released (Project 1's convention), so the domain resets fall as well.
  logic ext_rst_n = 1'b1, cpu_rst_n, dsp_rst_n;
  initial begin
    u_rst_cpu.sync_chain = '1;
    u_rst_dsp.sync_chain = '1;
    #1ps ext_rst_n = 1'b0;
  end
  rst_sync #(.STAGES(2)) u_rst_cpu (.clk(clk_cpu), .arst_n(ext_rst_n), .rst_n(cpu_rst_n));
  rst_sync #(.STAGES(2)) u_rst_dsp (.clk(clk_dsp), .arst_n(ext_rst_n), .rst_n(dsp_rst_n));

  // ------------------------------------------------- AXI4-Lite, two ports
  // index 0: TX port, 1: RX port
  logic [1:0][3:0]  awaddr, araddr;
  logic [1:0][2:0]  awprot, arprot;
  logic [1:0][31:0] wdata, rdata;
  logic [1:0][3:0]  wstrb;
  logic [1:0][1:0]  bresp, rresp;
  logic [1:0]       awvalid, awready, wvalid, wready, bvalid, bready, arvalid, arready, rvalid, rready;

  // TX port -> TX FIFO
  logic             tx_tvalid, tx_tready, tx_tlast;
  logic [31:0]      tx_tdata;
  logic [TX_AW:0]   tx_wr_level, tx_rd_level_unused;
  // TX FIFO -> echo -> RX FIFO (dsp)
  logic             d_in_tvalid, d_in_tready, d_in_tlast, d_out_tvalid, d_out_tready, d_out_tlast;
  logic [31:0]      d_in_tdata, d_out_tdata;
  // RX FIFO -> RX port
  logic             rx_tvalid, rx_tready, rx_tlast;
  logic [31:0]      rx_tdata;
  logic [RX_AW:0]   rx_rd_level, rx_wr_level_unused;

  axil2axis_tx #(.DEPTH(TX_DEPTH), .LEVEL_W(TX_AW + 1)) u_tx (
      .clk(clk_cpu), .rst_n(cpu_rst_n),
      .s_axil_awaddr(awaddr[0]), .s_axil_awprot(awprot[0]), .s_axil_awvalid(awvalid[0]), .s_axil_awready(awready[0]),
      .s_axil_wdata(wdata[0]), .s_axil_wstrb(wstrb[0]), .s_axil_wvalid(wvalid[0]), .s_axil_wready(wready[0]),
      .s_axil_bresp(bresp[0]), .s_axil_bvalid(bvalid[0]), .s_axil_bready(bready[0]),
      .s_axil_araddr(araddr[0]), .s_axil_arprot(arprot[0]), .s_axil_arvalid(arvalid[0]), .s_axil_arready(arready[0]),
      .s_axil_rdata(rdata[0]), .s_axil_rresp(rresp[0]), .s_axil_rvalid(rvalid[0]), .s_axil_rready(rready[0]),
      .m_axis_tvalid(tx_tvalid), .m_axis_tready(tx_tready), .m_axis_tdata(tx_tdata), .m_axis_tlast(tx_tlast),
      .wr_level(tx_wr_level));

  axis_async_fifo #(.DATA_WIDTH(32), .ADDR_WIDTH(TX_AW), .SYNC_STAGES(2), .HAS_TLAST(1), .EN_LEVEL(1)) u_tx_fifo (
      .wr_clk(clk_cpu), .wr_rst_n(cpu_rst_n), .s_axis_tvalid(tx_tvalid), .s_axis_tready(tx_tready),
      .s_axis_tdata(tx_tdata), .s_axis_tlast(tx_tlast), .wr_level(tx_wr_level),
      .rd_clk(clk_dsp), .rd_rst_n(dsp_rst_n), .m_axis_tvalid(d_in_tvalid), .m_axis_tready(d_in_tready),
      .m_axis_tdata(d_in_tdata), .m_axis_tlast(d_in_tlast), .rd_level(tx_rd_level_unused));

  // echo: one register, input accepted only while `allow` (random stalls)
  logic echo_full, allow;
  int   stall_left;
  assign d_in_tready  = allow && (!echo_full || d_out_tready);
  assign d_out_tvalid = echo_full;
  logic  d_out_last_q;
  assign d_out_tlast  = echo_full && d_out_last_q;  // TLAST only with TVALID
  always_ff @(posedge clk_dsp) begin
    if (!dsp_rst_n) begin
      echo_full <= 1'b0;
      d_out_tdata <= '0;
      d_out_last_q <= 1'b0;
    end else begin
      if (d_in_tvalid && d_in_tready) begin
        echo_full   <= 1'b1;
        d_out_tdata <= d_in_tdata;
        d_out_last_q <= d_in_tlast;
      end else if (d_out_tvalid && d_out_tready) echo_full <= 1'b0;
    end
  end

  axis_async_fifo #(.DATA_WIDTH(32), .ADDR_WIDTH(RX_AW), .SYNC_STAGES(2), .HAS_TLAST(1), .EN_LEVEL(1)) u_rx_fifo (
      .wr_clk(clk_dsp), .wr_rst_n(dsp_rst_n), .s_axis_tvalid(d_out_tvalid), .s_axis_tready(d_out_tready),
      .s_axis_tdata(d_out_tdata), .s_axis_tlast(d_out_tlast), .wr_level(rx_wr_level_unused),
      .rd_clk(clk_cpu), .rd_rst_n(cpu_rst_n), .m_axis_tvalid(rx_tvalid), .m_axis_tready(rx_tready),
      .m_axis_tdata(rx_tdata), .m_axis_tlast(rx_tlast), .rd_level(rx_rd_level));

  axis2axil_rx #(.LEVEL_W(RX_AW + 1)) u_rx (
      .clk(clk_cpu), .rst_n(cpu_rst_n),
      .s_axil_awaddr(awaddr[1]), .s_axil_awprot(awprot[1]), .s_axil_awvalid(awvalid[1]), .s_axil_awready(awready[1]),
      .s_axil_wdata(wdata[1]), .s_axil_wstrb(wstrb[1]), .s_axil_wvalid(wvalid[1]), .s_axil_wready(wready[1]),
      .s_axil_bresp(bresp[1]), .s_axil_bvalid(bvalid[1]), .s_axil_bready(bready[1]),
      .s_axil_araddr(araddr[1]), .s_axil_arprot(arprot[1]), .s_axil_arvalid(arvalid[1]), .s_axil_arready(arready[1]),
      .s_axil_rdata(rdata[1]), .s_axil_rresp(rresp[1]), .s_axil_rvalid(rvalid[1]), .s_axil_rready(rready[1]),
      .s_axis_tvalid(rx_tvalid), .s_axis_tready(rx_tready), .s_axis_tdata(rx_tdata), .s_axis_tlast(rx_tlast),
      .rd_level(rx_rd_level));

  for (genvar i = 0; i < 2; i++) begin : g_sva
    axil_protocol_sva #(.ADDR_W(4), .MAX_OUTSTANDING(1), .NAME(i == 0 ? "tx_port" : "rx_port")) u_sva (
        .clk(clk_cpu), .rst_n(cpu_rst_n), .awaddr(awaddr[i]), .awprot(awprot[i]), .awvalid(awvalid[i]),
        .awready(awready[i]), .wdata(wdata[i]), .wstrb(wstrb[i]), .wvalid(wvalid[i]), .wready(wready[i]),
        .bresp(bresp[i]), .bvalid(bvalid[i]), .bready(bready[i]), .araddr(araddr[i]), .arprot(arprot[i]),
        .arvalid(arvalid[i]), .arready(arready[i]), .rdata(rdata[i]), .rresp(rresp[i]), .rvalid(rvalid[i]),
        .rready(rready[i]));
  end
  axis_protocol_sva #(.W(32), .NAME("tx_port.m_axis")) u_sva_tx (
      .clk(clk_cpu), .rst_n(cpu_rst_n), .tvalid(tx_tvalid), .tready(tx_tready), .tdata(tx_tdata), .tlast(tx_tlast));
  axis_protocol_sva #(.W(32), .NAME("echo.m_axis")) u_sva_echo (
      .clk(clk_dsp), .rst_n(dsp_rst_n), .tvalid(d_out_tvalid), .tready(d_out_tready), .tdata(d_out_tdata),
      .tlast(d_out_tlast));

  // --------------------------------------------------------- stall control
  string profile;
  int    p_stall_start, max_stall;  // per-mille per dsp cycle, dsp cycles
  always_ff @(posedge clk_dsp) begin
    if (!dsp_rst_n) begin
      allow      <= 1'b1;
      stall_left <= 0;
    end else if (stall_left > 0) begin
      stall_left <= stall_left - 1;
      allow      <= (stall_left == 1);
    end else if (int'($urandom % 1000) < p_stall_start) begin
      stall_left <= 1 + int'($urandom % max_stall);
      allow      <= 1'b0;
    end else allow <= (profile == "fast") ? 1'b1 : (int'($urandom % 100) < 80);
  end

  // stall observation at the ports (clk_cpu)
  int tx_full_stall, rx_empty_stall;  // cycles a port waited on its FIFO
  always_ff @(posedge clk_cpu) begin
    if (!cpu_rst_n) begin
      tx_full_stall  <= 0;
      rx_empty_stall <= 0;
    end else begin
      if (tx_tvalid && !tx_tready) tx_full_stall <= tx_full_stall + 1;
      if (rx_tready && !rx_tvalid) rx_empty_stall <= rx_empty_stall + 1;
    end
  end

  // ------------------------------------------------------------------ BFM
  int errors, ops, pushed, popped, blocked_writes, blocked_reads, status_checks, err_checks, frames;
  logic [32:0] model_q[$];  // {tlast, data}
  logic        last_popped_model;

  task automatic fail(string msg);
    errors++;
    if (errors <= 20) $display("[FAIL] t=%0t op %0d: %s", $time, ops, msg);
  endtask

  function automatic int urange(int lo, int hi);
    return lo + int'($urandom % (hi - lo + 1));
  endfunction

  task automatic axil_write(int p, logic [3:0] a, logic [31:0] d, logic [3:0] s, output logic [1:0] r);
    @(negedge clk_cpu);
    awaddr[p] <= a; awprot[p] <= 3'b000; awvalid[p] <= 1'b1;
    wdata[p] <= d; wstrb[p] <= s; wvalid[p] <= 1'b1;
    bready[p] <= 1'b1;
    begin
      bit aw_done = 0, w_done = 0;
      while (!(aw_done && w_done)) begin
        @(posedge clk_cpu);
        if (awvalid[p] && awready[p]) aw_done = 1;
        if (wvalid[p] && wready[p]) w_done = 1;
        @(negedge clk_cpu);
        if (aw_done) awvalid[p] <= 1'b0;
        if (w_done) wvalid[p] <= 1'b0;
      end
    end
    do @(posedge clk_cpu); while (!bvalid[p]);
    r = bresp[p];
    @(negedge clk_cpu) bready[p] <= 1'b0;
  endtask

  task automatic axil_read(int p, logic [3:0] a, output logic [1:0] r, output logic [31:0] d);
    @(negedge clk_cpu);
    araddr[p] <= a; arprot[p] <= 3'b000; arvalid[p] <= 1'b1; rready[p] <= 1'b1;
    do @(posedge clk_cpu); while (!arready[p]);
    @(negedge clk_cpu) arvalid[p] <= 1'b0;
    do @(posedge clk_cpu); while (!rvalid[p]);
    r = rresp[p];
    d = rdata[p];
    @(negedge clk_cpu) rready[p] <= 1'b0;
  endtask

  task automatic push(bit last, output bit stalled);
    logic [1:0]  r;
    logic [31:0] d = $urandom;
    int          s0 = tx_full_stall;
    axil_write(0, last ? 4'h4 : 4'h0, d, 4'hF, r);
    if (r !== OKAY) fail($sformatf("TX push: response %0d", r));
    model_q.push_back({last, d});
    pushed++;
    stalled = (tx_full_stall != s0);
    if (stalled) blocked_writes++;
  endtask

  task automatic pop(output bit stalled);
    logic [1:0]  r;
    logic [31:0] d;
    logic [32:0] e;
    int          s0 = rx_empty_stall;
    axil_read(1, 4'h0, r, d);
    stalled = (rx_empty_stall != s0);
    if (stalled) blocked_reads++;
    if (r !== OKAY) fail($sformatf("RX pop: response %0d", r));
    if (model_q.size() == 0) begin
      fail("RX pop returned data with nothing outstanding");
      return;
    end
    e = model_q.pop_front();
    popped++;
    if (d !== e[31:0]) fail($sformatf("RX beat %0d: 0x%08h, expected 0x%08h", popped, d, e[31:0]));
    last_popped_model = e[32];
  endtask

  // read TX STATUS; then f pushes must not stall
  task automatic tx_status_check(int max_push);
    logic [1:0]  r;
    logic [31:0] st;
    bit          stalled;
    int          f, room;
    axil_read(0, 4'h8, r, st);
    status_checks++;
    if (r !== OKAY) fail($sformatf("TX STATUS: response %0d", r));
    f = int'(st[15:0]);
    if (f > TX_DEPTH) fail($sformatf("TX STATUS FREE %0d > depth %0d", f, TX_DEPTH));
    if (st[16] && f != 0) fail($sformatf("TX STATUS FULL with FREE %0d", f));
    room = TX_DEPTH + RX_DEPTH - model_q.size();  // outstanding limit
    for (int i = 0; i < f && i < max_push && i < room; i++) begin
      push(1'b0, stalled);
      if (stalled) fail($sformatf("TX push %0d of FREE = %0d stalled on a full FIFO", i + 1, f));
    end
  endtask

  // read RX STATUS; then l pops must not stall, HEAD_LAST must predict TLAST
  task automatic rx_status_check(int max_pop);
    logic [1:0]  r;
    logic [31:0] st;
    bit          stalled;
    int          l;
    bit          head_last, empty;
    axil_read(1, 4'h4, r, st);
    status_checks++;
    if (r !== OKAY) fail($sformatf("RX STATUS: response %0d", r));
    l = int'(st[15:0]);
    empty = st[16];
    head_last = st[17];
    if (st[18] !== last_popped_model) fail($sformatf("RX LAST_POPPED %0b, expected %0b", st[18], last_popped_model));
    if (l > model_q.size()) fail($sformatf("RX LEVEL %0d > %0d beats outstanding", l, model_q.size()));
    if (!empty && model_q.size() > 0 && head_last !== model_q[0][32])
      fail($sformatf("RX HEAD_LAST %0b, head beat TLAST %0b", head_last, model_q[0][32]));
    if (empty && head_last) fail("RX HEAD_LAST set while EMPTY");
    if (l > 0 && empty) fail("RX LEVEL > 0 while EMPTY");
    for (int i = 0; i < l && i < max_pop; i++) begin
      pop(stalled);
      if (stalled) fail($sformatf("RX pop %0d of LEVEL = %0d stalled on an empty FIFO", i + 1, l));
    end
  endtask

  task automatic error_access();
    logic [1:0]  r;
    logic [31:0] d;
    int k = urange(0, 5);
    int q0 = model_q.size();
    case (k)
      0: axil_read(0, 4'h0, r, d);               // TX DATA is write-only
      1: axil_write(0, 4'h8, $urandom, 4'hF, r); // TX STATUS is read-only
      2: axil_write(0, 4'h0, $urandom, 4'h3, r); // partial strobe: no push
      3: axil_write(1, 4'h0, $urandom, 4'hF, r); // RX is read-only
      4: axil_read(1, 4'h8, r, d);               // unmapped RX offset
      default: axil_read(0, 4'hC, r, d);         // unmapped TX offset
    endcase
    err_checks++;
    if (r !== SLVERR) fail($sformatf("error access %0d: response %0d, expected SLVERR", k, r));
    if (model_q.size() != q0) fail("error access changed the stream");
  endtask

  // progress watchdog: a lost beat (a broken port) would leave a pop waiting forever
  int last_progress, idle_cycles;
  always @(posedge clk_cpu) begin
    if (pushed + popped != last_progress) begin
      last_progress = pushed + popped;
      idle_cycles = 0;
    end else if (++idle_cycles > 200000) begin
      fail($sformatf("no push or pop completed for 200000 cycles (%0d beats outstanding)", model_q.size()));
      $display("RESULT: FAIL (hang)");
      $finish;
    end
  end

  // ------------------------------------------------------------------ main
  initial begin
    bit stalled;
    if (!$value$plusargs("n=%d", n_ops)) n_ops = 3000;
    if (!$value$plusargs("profile=%s", profile)) profile = "rand";
    p_stall_start = 5; max_stall = 60;
    case (profile)
      "rand", "frames": ;
      "stall": begin p_stall_start = 20; max_stall = 600; end
      "fast": p_stall_start = 0;
      default: begin $display("[FAIL] unknown profile %s", profile); $finish; end
    endcase
    if (p_stall_start == 0) max_stall = 1;
    errors = 0; ops = 0; pushed = 0; popped = 0; blocked_writes = 0; blocked_reads = 0; status_checks = 0;
    err_checks = 0; frames = 0; last_popped_model = 1'b0;
    awvalid = '0; wvalid = '0; arvalid = '0; bready = '0; rready = '0;
    awaddr = '0; araddr = '0; awprot = '0; arprot = '0; wdata = '0; wstrb = '0;
    #(1ps * (20 * (t_cpu > t_dsp ? t_cpu : t_dsp)));
    ext_rst_n = 1'b1;
    repeat (10) @(posedge clk_cpu);

    for (ops = 0; ops < int'(n_ops); ops++) begin
      int room = TX_DEPTH + RX_DEPTH - model_q.size();
      int op = urange(0, 99);
      if (profile == "frames") begin
        // frames of 2..RX_DEPTH beats: push all (last on DATA_LAST), then pop all
        int len = urange(2, RX_DEPTH);
        for (int i = 0; i < len; i++) push(i == len - 1, stalled);
        if (op < 30) rx_status_check(0);
        for (int i = 0; i < len; i++) pop(stalled);
        if (!last_popped_model) fail("frame's last popped beat has no TLAST");
        frames++;
      end else if (op < 35 && room > 0) begin
        int k = urange(1, room < 24 ? room : 24);
        for (int i = 0; i < k; i++) push(urange(0, 9) == 0, stalled);
      end else if (op < 70 && model_q.size() > 0) begin
        int k = urange(1, model_q.size() < 24 ? model_q.size() : 24);
        for (int i = 0; i < k; i++) pop(stalled);  // may block until the beats arrive
      end else if (op < 80) tx_status_check(urange(0, 8));
      else if (op < 92) rx_status_check(urange(0, 8));
      else error_access();
    end
    while (model_q.size() > 0) pop(stalled);
    repeat (50) @(posedge clk_cpu);
    if (rx_tvalid || d_in_tvalid || echo_full) fail("path not empty after the final pops");
    $display("STATS operations=%0d pushed=%0d popped=%0d blocked_writes=%0d blocked_reads=%0d status_checks=%0d error_checks=%0d frames=%0d tx_full_stall_cycles=%0d rx_empty_stall_cycles=%0d check_failures=%0d assert_failures=%0d cycles=%0d",
             ops, pushed, popped, blocked_writes, blocked_reads, status_checks, err_checks, frames, tx_full_stall,
             rx_empty_stall, errors, sva_pkg::fail_count, longint'($time) * 1000 / t_cpu);  // $time in ns
    if (errors == 0 && sva_pkg::fail_count == 0) $display("RESULT: PASS");
    else $display("RESULT: FAIL (%0d check failures, %0d assertion failures)", errors, sva_pkg::fail_count);
    $finish;
  end
endmodule

`default_nettype wire
