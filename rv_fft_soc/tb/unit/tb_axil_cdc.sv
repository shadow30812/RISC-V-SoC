// tb_axil_cdc.sv -- Phase 6 bench: rtl/axil_cdc.sv across two clocks.
//
// Master (s_clk): random reads and writes, AW / W skew both ways. Profile
// "single" keeps one transaction outstanding (the SoC's interconnect); "pipe"
// keeps up to 4 outstanding of one kind (all writes or all reads) to stress
// the FIFOs and the per-channel ordering. Slave (m_clk): fft_amba's
// axi_lite_slave (the FFT's own front end) with a register bank that answers
// after 0..3 random wait states:
//   0x00..0x7C  word memory (0x78: every write also counts; 0x7C: every read
//               returns and increments a counter: a lost or duplicated
//               transaction breaks the sequence)
//   0x80..0xFC  SLVERR
// Checks: every request gets exactly one response, in order, with the
// expected code and data; the bank sees exactly one access per request;
// axil_protocol_sva on both sides; Project 1's checkers on all five FIFOs.
//
// Plusargs: +seed +n +profile=single|pipe +t_s=<ps> +t_m=<ps>

`default_nettype none

module tb_axil_cdc;
  parameter int FAW = 1;  // FIFO_ADDR_W of the DUT (depth 2^FAW per channel)
  localparam logic [1:0] OKAY = 2'b00, SLVERR = 2'b10;

  int unsigned t_s, t_m, seed, n_txn;
  string       profile;
  logic        s_clk = 1'b0, m_clk = 1'b0;
  initial begin
    if (!$value$plusargs("t_s=%d", t_s)) t_s = 10000;
    if (!$value$plusargs("t_m=%d", t_m)) t_m = 7000;
    if (!$value$plusargs("seed=%d", seed)) seed = 1;
    void'($urandom(seed));
  end
  initial begin
    #(1ps * ($urandom % 5000));
    forever #(1ps * (t_s / 2)) s_clk = ~s_clk;
  end
  initial begin
    #(1ps * ($urandom % 5000));
    forever #(1ps * (t_m / 2)) m_clk = ~m_clk;
  end

  logic ext_rst_n = 1'b1, s_rst_n, m_rst_n;
  rst_sync #(.STAGES(2)) u_rst_s (.clk(s_clk), .arst_n(ext_rst_n), .rst_n(s_rst_n));
  rst_sync #(.STAGES(2)) u_rst_m (.clk(m_clk), .arst_n(ext_rst_n), .rst_n(m_rst_n));
  initial begin  // power-on as in Project 1's bench
    u_rst_s.sync_chain = '1;
    u_rst_m.sync_chain = '1;
    #1ps ext_rst_n = 1'b0;
  end

  // s side
  logic [7:0]  awaddr, araddr;
  logic [2:0]  awprot, arprot;
  logic [31:0] wdata, rdata;
  logic [3:0]  wstrb;
  logic [1:0]  bresp, rresp;
  logic        awvalid, awready, wvalid, wready, bvalid, bready, arvalid, arready, rvalid, rready;
  // m side
  logic [7:0]  m_awaddr, m_araddr;
  logic [2:0]  m_awprot, m_arprot;
  logic [31:0] m_wdata, m_rdata;
  logic [3:0]  m_wstrb;
  logic [1:0]  m_bresp, m_rresp;
  logic        m_awvalid, m_awready, m_wvalid, m_wready, m_bvalid, m_bready, m_arvalid, m_arready, m_rvalid, m_rready;

  axil_cdc #(.ADDR_W(8), .FIFO_ADDR_W(FAW), .SYNC_STAGES(2)) dut (
      .s_clk(s_clk), .s_rst_n(s_rst_n),
      .s_axil_awaddr(awaddr), .s_axil_awprot(awprot), .s_axil_awvalid(awvalid), .s_axil_awready(awready),
      .s_axil_wdata(wdata), .s_axil_wstrb(wstrb), .s_axil_wvalid(wvalid), .s_axil_wready(wready),
      .s_axil_bresp(bresp), .s_axil_bvalid(bvalid), .s_axil_bready(bready),
      .s_axil_araddr(araddr), .s_axil_arprot(arprot), .s_axil_arvalid(arvalid), .s_axil_arready(arready),
      .s_axil_rdata(rdata), .s_axil_rresp(rresp), .s_axil_rvalid(rvalid), .s_axil_rready(rready),
      .m_clk(m_clk), .m_rst_n(m_rst_n),
      .m_axil_awaddr(m_awaddr), .m_axil_awprot(m_awprot), .m_axil_awvalid(m_awvalid), .m_axil_awready(m_awready),
      .m_axil_wdata(m_wdata), .m_axil_wstrb(m_wstrb), .m_axil_wvalid(m_wvalid), .m_axil_wready(m_wready),
      .m_axil_bresp(m_bresp), .m_axil_bvalid(m_bvalid), .m_axil_bready(m_bready),
      .m_axil_araddr(m_araddr), .m_axil_arprot(m_arprot), .m_axil_arvalid(m_arvalid), .m_axil_arready(m_arready),
      .m_axil_rdata(m_rdata), .m_axil_rresp(m_rresp), .m_axil_rvalid(m_rvalid), .m_axil_rready(m_rready));

  axil_protocol_sva #(.ADDR_W(8), .MAX_OUTSTANDING(8), .NAME("cdc.s")) u_sva_s (
      .clk(s_clk), .rst_n(s_rst_n), .awaddr(awaddr), .awprot(awprot), .awvalid(awvalid), .awready(awready),
      .wdata(wdata), .wstrb(wstrb), .wvalid(wvalid), .wready(wready), .bresp(bresp), .bvalid(bvalid),
      .bready(bready), .araddr(araddr), .arprot(arprot), .arvalid(arvalid), .arready(arready),
      .rdata(rdata), .rresp(rresp), .rvalid(rvalid), .rready(rready));
  axil_protocol_sva #(.ADDR_W(8), .MAX_OUTSTANDING(8), .NAME("cdc.m")) u_sva_m (
      .clk(m_clk), .rst_n(m_rst_n), .awaddr(m_awaddr), .awprot(m_awprot), .awvalid(m_awvalid),
      .awready(m_awready), .wdata(m_wdata), .wstrb(m_wstrb), .wvalid(m_wvalid), .wready(m_wready),
      .bresp(m_bresp), .bvalid(m_bvalid), .bready(m_bready), .araddr(m_araddr), .arprot(m_arprot),
      .arvalid(m_arvalid), .arready(m_arready), .rdata(m_rdata), .rresp(m_rresp), .rvalid(m_rvalid),
      .rready(m_rready));

  // ------------------------------------------------- slave (m_clk domain)
  logic [7:0]  wr_addr, rd_addr;
  logic [31:0] wr_data, rd_data;
  logic [3:0]  wr_strb;
  logic        wr_req, wr_ack, wr_err, rd_req, rd_ack, rd_err;

  axi_lite_slave #(.ADDR_W(8), .DATA_W(32)) u_slave (
      .clk(m_clk), .rst_n(m_rst_n),
      .s_axil_awaddr(m_awaddr), .s_axil_awprot(m_awprot), .s_axil_awvalid(m_awvalid), .s_axil_awready(m_awready),
      .s_axil_wdata(m_wdata), .s_axil_wstrb(m_wstrb), .s_axil_wvalid(m_wvalid), .s_axil_wready(m_wready),
      .s_axil_bresp(m_bresp), .s_axil_bvalid(m_bvalid), .s_axil_bready(m_bready),
      .s_axil_araddr(m_araddr), .s_axil_arprot(m_arprot), .s_axil_arvalid(m_arvalid), .s_axil_arready(m_arready),
      .s_axil_rdata(m_rdata), .s_axil_rresp(m_rresp), .s_axil_rvalid(m_rvalid), .s_axil_rready(m_rready),
      .wr_req(wr_req), .wr_addr(wr_addr), .wr_data(wr_data), .wr_strb(wr_strb), .wr_ack(wr_ack), .wr_err(wr_err),
      .rd_req(rd_req), .rd_addr(rd_addr), .rd_ack(rd_ack), .rd_data(rd_data), .rd_err(rd_err));

  logic [31:0] bank[32];
  int          wr_wait, rd_wait, bank_writes, bank_reads;
  logic [31:0] write_counter, read_counter;
  assign wr_ack  = wr_req && (wr_wait == 0);
  assign rd_ack  = rd_req && (rd_wait == 0);
  assign wr_err  = wr_addr[7];
  assign rd_err  = rd_addr[7];
  assign rd_data = (rd_addr[6:2] == 5'd31) ? read_counter : bank[rd_addr[6:2]];
  always_ff @(posedge m_clk) begin
    if (!m_rst_n) begin
      wr_wait <= 0; rd_wait <= 0; bank_writes <= 0; bank_reads <= 0; write_counter <= 0; read_counter <= 32'h100;
      for (int i = 0; i < 32; i++) bank[i] <= 32'h0;
    end else begin
      if (wr_req && !wr_ack) wr_wait <= wr_wait - 1;
      else if (wr_ack) begin
        bank_writes <= bank_writes + 1;
        if (!wr_err) begin
          for (int b = 0; b < 4; b++) if (wr_strb[b]) bank[wr_addr[6:2]][8*b+:8] <= wr_data[8*b+:8];
          if (wr_addr[6:2] == 5'd30) write_counter <= write_counter + 1;
        end
        wr_wait <= int'($urandom % 4);
      end
      if (rd_req && !rd_ack) rd_wait <= rd_wait - 1;
      else if (rd_ack) begin
        bank_reads <= bank_reads + 1;
        if (!rd_err && rd_addr[6:2] == 5'd31) read_counter <= read_counter + 1;
        rd_wait <= int'($urandom % 4);
      end
    end
  end

  // ------------------------------------------------ master (s_clk domain)

  int          errors, txns, writes, reads, slverrs, max_out;
  logic [31:0] model[32];
  logic [31:0] model_read_counter, model_write_counter;

  task automatic fail(string msg);
    errors++;
    if (errors <= 20) $display("[FAIL] t=%0t txn %0d: %s", $time, txns, msg);
  endtask

  function automatic int urange(int lo, int hi);
    return lo + int'($urandom % (hi - lo + 1));
  endfunction

  function automatic logic [7:0] rand_addr();
    int r = urange(0, 99);
    if (r < 10) return {1'b1, 5'($urandom), 2'b00};  // SLVERR region
    if (r < 25) return {1'b0, 5'd31, 2'b00};          // read counter
    if (r < 35) return {1'b0, 5'd30, 2'b00};          // write counter
    return {1'b0, 2'b00, 3'($urandom), 2'b00};        // 8 words: plenty of reuse
  endfunction

  // a batch of k writes (or reads) issued back to back, responses checked in order
  task automatic batch(bit wr, int k);
    logic [7:0]  q_addr[$];
    logic [31:0] q_data[$], e_data[$];
    logic [3:0]  q_strb[$];
    logic [1:0]  e_resp[$];
    int   n_aw = 0, n_w = 0, n_ar = 0, n_b = 0, n_r = 0;
    int   d_aw = urange(0, 2), d_w = urange(0, 2), t = 0;
    bit   aw_hs = 0, w_hs = 0, ar_hs = 0;
    logic [7:0]  a;
    logic [31:0] d, ed;
    logic [3:0]  s;
    logic [1:0]  er;
    // cleared explicitly: under Verilator 5.030 these locals kept the previous
    // call's contents
    q_addr.delete(); q_data.delete(); q_strb.delete(); e_resp.delete(); e_data.delete();
    for (int i = 0; i < k; i++) begin
      a = rand_addr();
      d = $urandom;
      s = (urange(0, 4) == 0) ? 4'($urandom) : 4'hF;
      if (a[7]) begin
        er = SLVERR;
        ed = 32'h0;
        slverrs++;
      end else if (wr) begin
        er = OKAY;
        ed = 32'h0;
        for (int b = 0; b < 4; b++) if (s[b]) model[a[6:2]][8*b+:8] = d[8*b+:8];
        if (a[6:2] == 5'd30) model_write_counter++;
      end else begin
        er = OKAY;
        if (a[6:2] == 5'd31) begin
          ed = model_read_counter;
          model_read_counter++;
        end else ed = model[a[6:2]];
      end
      q_addr.push_back(a);
      q_data.push_back(d);
      q_strb.push_back(s);
      e_resp.push_back(er);
      e_data.push_back(ed);
      if ($test$plusargs("debug")) begin
        $display("  req %0d: %s 0x%02h data 0x%08h strb %h -> expect %0d / 0x%08h", i, wr ? "W" : "R", a, d, s, er, ed);
        $fflush;
      end
    end
    // Drive only at the falling edge, observe only at the rising edge (a VALID
    // dropped by a non-blocking assignment at the rising edge itself was seen
    // inconsistently by the RTL and its checkers under Verilator 5.030)
    while ((wr ? n_b : n_r) < k) begin
      @(negedge s_clk);
      if (aw_hs) awvalid <= 1'b0;
      if (w_hs) wvalid <= 1'b0;
      if (ar_hs) arvalid <= 1'b0;
      if (wr) begin
        if ((!awvalid || aw_hs) && n_aw < k && t >= d_aw) begin
          awaddr <= q_addr[n_aw]; awprot <= 3'($urandom); awvalid <= 1'b1;
        end
        if ((!wvalid || w_hs) && n_w < k && t >= d_w) begin
          wdata <= q_data[n_w]; wstrb <= q_strb[n_w]; wvalid <= 1'b1;
        end
        bready <= (urange(0, 3) != 0);
      end else begin
        if ((!arvalid || ar_hs) && n_ar < k) begin araddr <= q_addr[n_ar]; arprot <= 3'($urandom); arvalid <= 1'b1; end
        rready <= (urange(0, 3) != 0);
      end
      @(posedge s_clk);
      aw_hs = awvalid && awready;
      w_hs  = wvalid && wready;
      ar_hs = arvalid && arready;
      if (aw_hs) n_aw++;
      if (w_hs) n_w++;
      if (ar_hs) n_ar++;
      if (bvalid && bready) begin
        if (bresp !== e_resp[n_b]) fail($sformatf("write %0d to 0x%02h: BRESP %0d, expected %0d", n_b,
                                                  q_addr[n_b], bresp, e_resp[n_b]));
        n_b++;
        txns++;
      end
      if (rvalid && rready) begin
        if (rresp !== e_resp[n_r] || rdata !== e_data[n_r])
          fail($sformatf("read %0d of 0x%02h: %0d / 0x%08h, expected %0d / 0x%08h", n_r, q_addr[n_r], rresp,
                         rdata, e_resp[n_r], e_data[n_r]));
        n_r++;
        txns++;
      end
      t++;
      if ($test$plusargs("debug") && t < 40) begin
        $display("[%0t] t=%0d aw %0d/%0b/%0b w %0d/%0b/%0b b %0d/%0b/%0b | m: awv %0b awr %0b wv %0b wr %0b bv %0b br %0b wr_req %0b",
                 $time, t, n_aw, awvalid, awready, n_w, wvalid, wready, n_b, bvalid, bready,
                 m_awvalid, m_awready, m_wvalid, m_wready, m_bvalid, m_bready, wr_req);
        $fflush;
      end
    end
    @(negedge s_clk);
    {awvalid, wvalid, arvalid, bready, rready} <= '0;
    if (wr) writes += k;
    else reads += k;
  endtask

  initial begin
    if (!$value$plusargs("n=%d", n_txn)) n_txn = 3000;
    if (!$value$plusargs("profile=%s", profile)) profile = "single";
    max_out = (profile == "pipe") ? 4 : 1;
    errors = 0; txns = 0; writes = 0; reads = 0; slverrs = 0;
    model_read_counter = 32'h100; model_write_counter = 0;
    foreach (model[i]) model[i] = 32'h0;
    {awvalid, wvalid, arvalid, bready, rready} = '0;
    awaddr = 0; araddr = 0; wdata = 0; wstrb = 0; awprot = 0; arprot = 0;
    if ($test$plusargs("debug")) $display("[%0t] t_s=%0d t_m=%0d: releasing reset", $time, t_s, t_m);
    #(1ps * (20 * (t_s > t_m ? t_s : t_m)));
    ext_rst_n = 1'b1;
    repeat (10) @(posedge s_clk);
    if ($test$plusargs("debug")) $display("[%0t] reset released", $time);
    while (txns < int'(n_txn)) begin
      // (assigned, not initialized: a declaration initializer in an initial
      //  block runs once, since its variables are static)
      bit wr;
      int k;
      wr = (urange(0, 1) == 1);
      k  = urange(1, max_out);
      if ($test$plusargs("debug")) begin $display("[%0t] batch %s x%0d (txns %0d)", $time, wr ? "write" : "read", k, txns); $fflush; end
      batch(wr, k);
    end
    repeat (40) @(posedge s_clk);
    if (bank_writes != writes || bank_reads != reads)
      fail($sformatf("slave saw %0d writes / %0d reads for %0d / %0d issued", bank_writes, bank_reads, writes, reads));
    if (write_counter != model_write_counter)
      fail($sformatf("write counter %0d, expected %0d", write_counter, model_write_counter));
    if (|{awvalid, wvalid, arvalid, bvalid, rvalid, m_awvalid, m_wvalid, m_arvalid, m_bvalid, m_rvalid})
      fail("channels not idle at the end");
    $display("STATS transactions=%0d writes=%0d reads=%0d slverr=%0d max_outstanding=%0d check_failures=%0d assert_failures=%0d cycles=%0d",
             txns, writes, reads, slverrs, max_out, errors, sva_pkg::fail_count, longint'($time) * 1000 / t_s);
    if (errors == 0 && sva_pkg::fail_count == 0) $display("RESULT: PASS");
    else $display("RESULT: FAIL (%0d check failures, %0d assertion failures)", errors, sva_pkg::fail_count);
    $finish;
  end
endmodule

`default_nettype wire
