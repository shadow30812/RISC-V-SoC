// tb_mmio2axil.sv -- unit bench for rtl/mmio2axil.sv (Phase 2).
//
// MEM-stage driver: presents a random sequence of MMIO instructions the way
// rv32i_core does (docs/architecture.md section 4): request, address, data and
// direction are driven from flops and held until the clock edge at which
// mmio_ready is sampled high; the next instruction follows after a random gap,
// or immediately (gap 0: back-to-back, mmio_req stays high across the
// boundary, C5).
//
// Slave model: AXI4-Lite with independent random AWREADY / WREADY / ARREADY,
// random response latency and occasional long stalls. The response is fixed
// by the address region, so the scoreboard can predict it:
//   addr[15:12] = 1  DECERR, read data 0xDEAD_BEEF (the bridge must return 0)
//   addr[15:12] = 2  SLVERR, same
//   addr[15:12] = 3  "pop" register: every read returns the next value of a
//                    counter (a read side effect, like RX DATA); writes OKAY
//   otherwise        OKAY, a word memory (unwritten words read a hash of the
//                    address)
//
// Checks, per instruction at retirement (the mmio_ready edge):
//   * exactly one AR handshake for a load, exactly one AW and one W for a
//     store, since the instruction was presented (exactly-once);
//   * read data against a program-order model (0 on an error response);
//   * err_valid in the same cycle iff the response was an error, with the
//     right address, code and direction;
// and over the run: total handshakes = instructions after a drain period,
// WSTRB = 4'hF on every W and AxPROT = 0 on every request,
// no mmio_ready without a request, a per-instruction timeout, and
// axil_protocol_sva on the master port (MAX_OUTSTANDING 1).
//
// Plusargs: +seed=<n> +n=<instructions> +profile=rand|b2b|stall|err|fast
//           +break_c1=1  checker self-test: the driver changes the address of
//                        instruction 10 mid-transaction (must be flagged by
//                        tb/sva/mmio2axil_sva.sv)
// Prints "STATS k=v ..." and "RESULT: PASS|FAIL" for scripts/run_unit.py.

`default_nettype none

module tb_mmio2axil;
  parameter int DUT_KIND = 0;  // 0: rtl/mmio2axil, 1: fault_injection/mmio2axil_double_issue

  logic clk = 1'b0;
  always #5 clk = ~clk;
  logic rst_n = 1'b0;

  // ---------------------------------------------------------------- signals
  logic        mmio_req, mmio_wr_en, mmio_ready;
  logic [31:0] mmio_addr, mmio_wdata, mmio_rdata;
  logic [31:0] awaddr, wdata, araddr, rdata;
  logic [2:0]  awprot, arprot;
  logic [3:0]  wstrb;
  logic [1:0]  bresp, rresp;
  logic        awvalid, awready, wvalid, wready, bvalid, bready, arvalid, arready, rvalid, rready;
  logic        err_valid, err_write;
  logic [1:0]  err_resp;
  logic [31:0] err_addr;

  generate
    if (DUT_KIND == 0) begin : g_dut
      mmio2axil dut (
          .clk(clk), .rst_n(rst_n),
          .mmio_req(mmio_req), .mmio_wr_en(mmio_wr_en), .mmio_addr(mmio_addr), .mmio_wdata(mmio_wdata),
          .mmio_rdata(mmio_rdata), .mmio_ready(mmio_ready),
          .m_axil_awaddr(awaddr), .m_axil_awprot(awprot), .m_axil_awvalid(awvalid), .m_axil_awready(awready),
          .m_axil_wdata(wdata), .m_axil_wstrb(wstrb), .m_axil_wvalid(wvalid), .m_axil_wready(wready),
          .m_axil_bresp(bresp), .m_axil_bvalid(bvalid), .m_axil_bready(bready),
          .m_axil_araddr(araddr), .m_axil_arprot(arprot), .m_axil_arvalid(arvalid), .m_axil_arready(arready),
          .m_axil_rdata(rdata), .m_axil_rresp(rresp), .m_axil_rvalid(rvalid), .m_axil_rready(rready),
          .err_valid(err_valid), .err_resp(err_resp), .err_addr(err_addr), .err_write(err_write));
    end else begin : g_dut
      mmio2axil_double_issue dut (
          .clk(clk), .rst_n(rst_n),
          .mmio_req(mmio_req), .mmio_wr_en(mmio_wr_en), .mmio_addr(mmio_addr), .mmio_wdata(mmio_wdata),
          .mmio_rdata(mmio_rdata), .mmio_ready(mmio_ready),
          .m_axil_awaddr(awaddr), .m_axil_awprot(awprot), .m_axil_awvalid(awvalid), .m_axil_awready(awready),
          .m_axil_wdata(wdata), .m_axil_wstrb(wstrb), .m_axil_wvalid(wvalid), .m_axil_wready(wready),
          .m_axil_bresp(bresp), .m_axil_bvalid(bvalid), .m_axil_bready(bready),
          .m_axil_araddr(araddr), .m_axil_arprot(arprot), .m_axil_arvalid(arvalid), .m_axil_arready(arready),
          .m_axil_rdata(rdata), .m_axil_rresp(rresp), .m_axil_rvalid(rvalid), .m_axil_rready(rready),
          .err_valid(err_valid), .err_resp(err_resp), .err_addr(err_addr), .err_write(err_write));
    end
  endgenerate

  axil_protocol_sva #(.ADDR_W(32), .DATA_W(32), .MAX_OUTSTANDING(1), .NAME("mmio2axil.m_axil")) u_sva (
      .clk(clk), .rst_n(rst_n),
      .awaddr(awaddr), .awprot(awprot), .awvalid(awvalid), .awready(awready),
      .wdata(wdata), .wstrb(wstrb), .wvalid(wvalid), .wready(wready),
      .bresp(bresp), .bvalid(bvalid), .bready(bready),
      .araddr(araddr), .arprot(arprot), .arvalid(arvalid), .arready(arready),
      .rdata(rdata), .rresp(rresp), .rvalid(rvalid), .rready(rready));

  // --------------------------------------------------------------- settings
  int unsigned seed, n_instr;
  string       profile;
  int          p_ready;        // % chance per cycle that a READY is high
  int          max_lat;        // max response latency (cycles)
  int          p_long;         // per-mille chance per cycle to start a long stall
  int          max_long;       // longest stall (cycles)
  int          p_gap0;         // % of instructions that follow back-to-back
  int          p_err;          // % of accesses to the error regions
  int          p_pop;          // % of accesses to the pop register
  int          timeout_cycles;
  bit          break_c1;

  function automatic int urange(int lo, int hi);  // inclusive
    return lo + int'($urandom % (hi - lo + 1));
  endfunction

  function automatic bit chance(int pct);
    return int'($urandom % 100) < pct;
  endfunction

  function automatic logic [31:0] hash_word(logic [31:0] a);
    return (a * 32'h9E37_79B1) ^ 32'h5A5A_0F0F;
  endfunction

  // ------------------------------------------------------------ slave model
  localparam logic [1:0] OKAY = 2'b00, SLVERR = 2'b10, DECERR = 2'b11;

  function automatic logic [1:0] region_resp(logic [31:0] a);
    case (a[15:12])
      4'h1:    return DECERR;
      4'h2:    return SLVERR;
      default: return OKAY;
    endcase
  endfunction

  logic [31:0] mem[logic [31:0]];
  logic [31:0] pop_counter;
  int unsigned aw_hs, w_hs, ar_hs, b_hs, r_hs;
  int          wstrb_errors;   // WSTRB / AxPROT violations
  int          stall_left;       // long-stall cycles left (all READYs low)
  logic        aw_held, w_held;  // accepted, not yet answered
  logic [31:0] aw_addr_q, w_data_q;
  int          b_wait, r_wait;   // response countdowns (-1: none pending)
  logic [31:0] ar_addr_q;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      awready     <= 1'b0;
      wready      <= 1'b0;
      arready     <= 1'b0;
      bvalid      <= 1'b0;
      rvalid      <= 1'b0;
      bresp       <= OKAY;
      rresp       <= OKAY;
      rdata       <= '0;
      aw_held     <= 1'b0;
      w_held      <= 1'b0;
      b_wait      <= -1;
      r_wait      <= -1;
      stall_left  <= 0;
      pop_counter <= 32'h1000;
      aw_hs <= 0; w_hs <= 0; ar_hs <= 0; b_hs <= 0; r_hs <= 0;
      wstrb_errors <= 0;
    end else begin
      // request handshakes (sampled at this edge)
      if (awvalid && awready) begin
        aw_hs     <= aw_hs + 1;
        aw_held   <= 1'b1;
        aw_addr_q <= awaddr;
      end
      if (wvalid && wready) begin
        w_hs     <= w_hs + 1;
        w_held   <= 1'b1;
        w_data_q <= wdata;
        if (wstrb !== 4'hF) begin
          $display("[FAIL] t=%0t: WSTRB 0x%h (MMIO is word-only: must be 0xF)", $time, wstrb);
          wstrb_errors <= wstrb_errors + 1;
        end
      end
      if (awvalid && awready && awprot !== 3'b000) begin
        $display("[FAIL] t=%0t: AWPROT %0d (must be 0)", $time, awprot);
        wstrb_errors <= wstrb_errors + 1;
      end
      if (arvalid && arready && arprot !== 3'b000) begin
        $display("[FAIL] t=%0t: ARPROT %0d (must be 0)", $time, arprot);
        wstrb_errors <= wstrb_errors + 1;
      end
      if (arvalid && arready) begin
        ar_hs     <= ar_hs + 1;
        ar_addr_q <= araddr;
        r_wait    <= urange(0, max_lat);
      end

      // write response: once both halves are held and no B is pending
      if (aw_held && w_held && !bvalid && b_wait < 0) b_wait <= urange(0, max_lat);
      if (b_wait == 0) begin
        bvalid <= 1'b1;
        bresp  <= region_resp(aw_addr_q);
        if (region_resp(aw_addr_q) == OKAY && aw_addr_q[15:12] != 4'h3) mem[aw_addr_q] <= w_data_q;
        aw_held <= 1'b0;
        w_held  <= 1'b0;
        b_wait  <= -1;
      end else if (b_wait > 0) b_wait <= b_wait - 1;
      if (bvalid && bready) begin
        bvalid <= 1'b0;
        b_hs   <= b_hs + 1;
      end

      // read response
      if (r_wait == 0) begin
        rvalid <= 1'b1;
        rresp  <= region_resp(ar_addr_q);
        if (region_resp(ar_addr_q) != OKAY) rdata <= 32'hDEAD_BEEF;
        else if (ar_addr_q[15:12] == 4'h3) begin
          rdata       <= pop_counter;
          pop_counter <= pop_counter + 1;
        end else rdata <= mem.exists(ar_addr_q) ? mem[ar_addr_q] : hash_word(ar_addr_q);
        r_wait <= -1;
      end else if (r_wait > 0) r_wait <= r_wait - 1;
      if (rvalid && rready) begin
        rvalid <= 1'b0;
        r_hs   <= r_hs + 1;
      end

      // READY generation: random, with occasional long stalls; one request of
      // each kind is held at a time (AXI4-Lite with one outstanding)
      if (stall_left > 0) stall_left <= stall_left - 1;
      else if (int'($urandom % 1000) < p_long) stall_left <= urange(1, max_long);
      awready <= (stall_left == 0) && !(aw_held || (awvalid && awready)) && chance(p_ready);
      wready  <= (stall_left == 0) && !(w_held || (wvalid && wready)) && chance(p_ready);
      arready <= (stall_left == 0) && (r_wait < 0) && !rvalid && !(arvalid && arready) && chance(p_ready);
    end
  end

  // ---------------------------------------------------------- MEM-stage driver
  typedef struct {
    bit          we;
    logic [31:0] addr;
    logic [31:0] data;
    int          gap;   // idle cycles before this instruction (0: back-to-back)
  } instr_t;

  instr_t      prog[];
  int          idx;              // instruction being presented / next to present
  bit          active;
  int          gap_left;
  int          age;              // cycles the current instruction has been in MEM
  int unsigned aw_at, w_at, ar_at;  // handshake counts when it was presented
  int          lat_min, lat_max;
  longint      lat_sum;
  int          retired, errors, err_events, b2b, reads, writes;
  logic [31:0] model_mem[logic [31:0]];
  logic [31:0] model_pop;
  bit          done;

  function automatic logic [31:0] pick_addr();
    logic [31:0] a;
    int r = int'($urandom % 100);
    if (r < p_err) a = {16'h8000, (chance(50) ? 4'h1 : 4'h2), 6'h0, 4'($urandom), 2'b00};
    else if (r < p_err + p_pop) a = 32'h8000_3000;
    else a = {16'h8000, 4'h0, 6'h0, 4'($urandom), 2'b00};  // 16 words: plenty of reuse
    return a;
  endfunction

  task automatic fail(string msg);
    errors++;
    if (errors <= 20) $display("[FAIL] t=%0t instr %0d: %s", $time, idx, msg);
  endtask

  task automatic present(int i);
    mmio_req   <= 1'b1;
    mmio_wr_en <= prog[i].we;
    mmio_addr  <= prog[i].addr;
    mmio_wdata <= prog[i].data;
    active     <= 1'b1;
    age        <= 0;
    aw_at      <= aw_hs + ((awvalid && awready) ? 1 : 0);
    w_at       <= w_hs + ((wvalid && wready) ? 1 : 0);
    ar_at      <= ar_hs + ((arvalid && arready) ? 1 : 0);
  endtask

  task automatic retire(int i);
    logic [1:0]  resp;
    logic [31:0] exp_data;
    int unsigned aw_now, w_now, ar_now;
    // handshake counts as of this edge (the slave's counters update at it too)
    aw_now = aw_hs + ((awvalid && awready) ? 1 : 0);
    w_now  = w_hs + ((wvalid && wready) ? 1 : 0);
    ar_now = ar_hs + ((arvalid && arready) ? 1 : 0);
    resp   = region_resp(prog[i].addr);
    if (prog[i].we) begin
      writes++;
      if (aw_now - aw_at != 1 || w_now - w_at != 1 || ar_now != ar_at)
        fail($sformatf("store 0x%08h: %0d AW, %0d W, %0d AR handshakes (expected 1, 1, 0)",
                       prog[i].addr, aw_now - aw_at, w_now - w_at, ar_now - ar_at));
      if (resp == OKAY && prog[i].addr[15:12] != 4'h3) model_mem[prog[i].addr] = prog[i].data;
    end else begin
      reads++;
      if (ar_now - ar_at != 1 || aw_now != aw_at || w_now != w_at)
        fail($sformatf("load 0x%08h: %0d AR, %0d AW, %0d W handshakes (expected 1, 0, 0)",
                       prog[i].addr, ar_now - ar_at, aw_now - aw_at, w_now - w_at));
      if (resp != OKAY) exp_data = 32'h0;
      else if (prog[i].addr[15:12] == 4'h3) begin
        exp_data  = model_pop;
        model_pop = model_pop + 1;
      end else exp_data = model_mem.exists(prog[i].addr) ? model_mem[prog[i].addr] : hash_word(prog[i].addr);
      if (mmio_rdata !== exp_data)
        fail($sformatf("load 0x%08h: data 0x%08h, expected 0x%08h", prog[i].addr, mmio_rdata, exp_data));
    end
    if (err_valid !== (resp != OKAY))
      fail($sformatf("err_valid %0b for response %0d", err_valid, resp));
    if (err_valid) begin
      err_events++;
      if (err_addr !== prog[i].addr || err_resp !== resp || err_write !== prog[i].we)
        fail($sformatf("err event addr 0x%08h resp %0d write %0b, expected 0x%08h %0d %0b",
                       err_addr, err_resp, err_write, prog[i].addr, resp, prog[i].we));
    end
    lat_min = (age + 1 < lat_min) ? age + 1 : lat_min;
    lat_max = (age + 1 > lat_max) ? age + 1 : lat_max;
    lat_sum += age + 1;
    retired++;
  endtask

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      mmio_req   <= 1'b0;
      mmio_wr_en <= 1'b0;
      mmio_addr  <= '0;
      mmio_wdata <= '0;
      active     <= 1'b0;
      idx        <= 0;
      gap_left   <= 0;
    end else if (!done) begin
      if (err_valid && !(active && mmio_ready)) fail("err_valid outside an instruction's mmio_ready cycle");
      if (active) begin
        if (mmio_ready) begin
          retire(idx);
          if (idx + 1 == int'(n_instr)) begin
            mmio_req <= 1'b0;
            active   <= 1'b0;
            idx      <= idx + 1;
          end else if (prog[idx+1].gap == 0) begin
            b2b++;
            present(idx + 1);  // mmio_req stays high across the boundary
            idx <= idx + 1;
          end else begin
            mmio_req <= 1'b0;
            active   <= 1'b0;
            gap_left <= prog[idx+1].gap - 1;
            idx      <= idx + 1;
          end
        end else begin
          age <= age + 1;
          if (break_c1 && idx == 10 && age == 1) mmio_addr <= mmio_addr ^ 32'h4;  // C1 violation
          if (age > timeout_cycles) begin
            fail($sformatf("no mmio_ready after %0d cycles", age));
            $finish;
          end
        end
      end else begin
        if (mmio_ready) fail("mmio_ready while no instruction is in MEM");
        if (idx < int'(n_instr)) begin
          if (gap_left == 0) present(idx);
          else gap_left <= gap_left - 1;
        end
      end
    end
  end

  // ------------------------------------------------------------------ main
  initial begin
    if (!$value$plusargs("seed=%d", seed)) seed = 1;
    if (!$value$plusargs("n=%d", n_instr)) n_instr = 2000;
    if (!$value$plusargs("profile=%s", profile)) profile = "rand";
    break_c1 = $test$plusargs("break_c1");
    void'($urandom(seed));
    p_ready = 50; max_lat = 4; p_long = 0; max_long = 0; p_gap0 = 40; p_err = 10; p_pop = 10;
    case (profile)
      "rand":  ;
      "b2b":   begin p_gap0 = 100; p_ready = 70; end
      "stall": begin p_long = 20; max_long = 300; max_lat = 40; p_ready = 40; end
      "err":   begin p_err = 45; p_pop = 15; end
      "fast":  begin p_ready = 100; max_lat = 0; p_gap0 = 100; end
      default: begin $display("[FAIL] unknown profile %s", profile); $finish; end
    endcase
    timeout_cycles = 2000 + 2 * max_long;
    prog = new[n_instr];
    foreach (prog[i]) begin
      prog[i].we   = chance(50);
      prog[i].addr = pick_addr();
      prog[i].data = $urandom;
      prog[i].gap  = chance(p_gap0) ? 0 : urange(1, 4);
    end
    prog[0].gap = 1;
    model_pop = 32'h1000;
    lat_min = 1 << 30; lat_max = 0; lat_sum = 0;
    retired = 0; errors = 0; err_events = 0; b2b = 0; reads = 0; writes = 0; done = 0;

    repeat (8) @(posedge clk);
    rst_n <= 1'b1;
    wait (retired == int'(n_instr));
    done = 1;
    repeat (200) @(posedge clk);  // drain: a duplicate transaction would show up here
    if (aw_hs != writes || w_hs != writes || ar_hs != reads)
      fail($sformatf("totals: %0d AW, %0d W, %0d AR handshakes for %0d stores and %0d loads",
                     aw_hs, w_hs, ar_hs, writes, reads));
    if (awvalid || wvalid || arvalid || bvalid || rvalid) fail("bus not idle after the drain period");
    errors += wstrb_errors;
    $display("STATS instructions=%0d reads=%0d writes=%0d back_to_back=%0d error_responses=%0d aw=%0d w=%0d ar=%0d b=%0d r=%0d latency_min=%0d latency_max=%0d latency_avg_x100=%0d check_failures=%0d assert_failures=%0d cycles=%0d",
             retired, reads, writes, b2b, err_events, aw_hs, w_hs, ar_hs, b_hs, r_hs, lat_min, lat_max,
             int'(lat_sum * 100 / retired), errors, sva_pkg::fail_count, $time / 10);
    if (errors == 0 && sva_pkg::fail_count == 0) $display("RESULT: PASS");
    else $display("RESULT: FAIL (%0d check failures, %0d assertion failures)", errors, sva_pkg::fail_count);
    $finish;
  end
endmodule

`default_nettype wire
