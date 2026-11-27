// tb_kf_top.sv -- kf_accel Phase 5: kf_top through AXI4-Lite and AXI4-Stream, against python/kf_fixed.py.
//
// Replays the same command files as tb_kf_core (python/gen_core_vectors.py, gen_core_directed.py), but
// every host access is an AXI4-Lite transaction with random VALID / READY delays, a step is started by
// writing CONTROL.STEP and ends on the interrupt, and the counters and flags are read through the
// registers. Project 2's protocol checkers watch the AXI4-Lite port and both streams. Extra commands:
//   A <n>     set CONTROL.BATCH, wait until n more steps have run, clear BATCH (gen_core_vectors --batch)
//   T         register-map checks: CONFIG, VERSION, SLVERR on read-only and unknown offsets
`default_nettype none

module tb_kf_top #(parameter int W = 18, parameter int LANES = 4, parameter int DEPTH = 256);
  logic clk = 1'b0;
  always #5 clk = ~clk;
  logic rst_n = 1'b0;

  logic [13:0] awaddr, araddr;
  logic [2:0]  awprot = '0, arprot = '0;
  logic        awvalid, awready, wvalid, wready, bvalid, bready, arvalid, arready, rvalid, rready;
  logic [31:0] wdata, rdata;
  logic [3:0]  wstrb = 4'hF;
  logic [1:0]  bresp, rresp;
  logic [31:0] s_tdata, m_tdata;
  logic        s_tvalid, s_tlast, s_tready, m_tvalid, m_tlast, m_tready, irq;

  kf_top #(.W(W), .LANES(LANES), .DEPTH(DEPTH)) dut (
    .clk, .rst_n,
    .s_axil_awaddr(awaddr), .s_axil_awprot(awprot), .s_axil_awvalid(awvalid), .s_axil_awready(awready),
    .s_axil_wdata(wdata), .s_axil_wstrb(wstrb), .s_axil_wvalid(wvalid), .s_axil_wready(wready),
    .s_axil_bresp(bresp), .s_axil_bvalid(bvalid), .s_axil_bready(bready),
    .s_axil_araddr(araddr), .s_axil_arprot(arprot), .s_axil_arvalid(arvalid), .s_axil_arready(arready),
    .s_axil_rdata(rdata), .s_axil_rresp(rresp), .s_axil_rvalid(rvalid), .s_axil_rready(rready),
    .s_axis_tdata(s_tdata), .s_axis_tvalid(s_tvalid), .s_axis_tlast(s_tlast), .s_axis_tready(s_tready),
    .m_axis_tdata(m_tdata), .m_axis_tvalid(m_tvalid), .m_axis_tlast(m_tlast), .m_axis_tready(m_tready),
    .irq);

  axil_protocol_sva #(.ADDR_W(14), .DATA_W(32), .NAME("s_axil")) u_axil_chk (
    .clk, .rst_n, .awaddr, .awprot, .awvalid, .awready, .wdata, .wstrb, .wvalid, .wready, .bresp, .bvalid,
    .bready, .araddr, .arprot, .arvalid, .arready, .rdata, .rresp, .rvalid, .rready);
  axis_protocol_sva #(.W(32), .NAME("s_axis")) u_sin_chk (.clk, .rst_n, .tvalid(s_tvalid), .tready(s_tready),
                                                          .tdata(s_tdata), .tlast(s_tlast));
  axis_protocol_sva #(.W(32), .NAME("m_axis")) u_mout_chk (.clk, .rst_n, .tvalid(m_tvalid), .tready(m_tready),
                                                           .tdata(m_tdata), .tlast(m_tlast));

  int errors, n_reads, n_out, n_steps, n_cyc, n_dir, stall, n_axil;
  logic [32:0] inq [$];
  logic [32:0] outq [$];
  int unsigned rng = 32'h9E37_79B9;
  function automatic int unsigned rnd();
    rng = rng * 1103515245 + 12345;
    return rng >> 8;
  endfunction

  // ---------------------------------------------------------------- streams (as in tb_kf_core)
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      s_tvalid <= 1'b0; s_tlast <= 1'b0;
    end else if (!s_tvalid || s_tready) begin
      if (inq.size() > 0 && (rnd() % 100 >= stall)) begin
        logic [32:0] wv;
        wv = inq.pop_front();
        s_tdata <= wv[31:0]; s_tlast <= wv[32]; s_tvalid <= 1'b1;
      end else begin s_tvalid <= 1'b0; s_tlast <= 1'b0; end
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) m_tready <= 1'b0;
    else m_tready <= (rnd() % 100 >= stall);
    if (rst_n && m_tvalid && m_tready) begin
      logic [32:0] e;
      n_out++;
      if (outq.size() == 0) begin
        errors++;
        if (errors <= 20) $display("[FAIL] unexpected output word %h", m_tdata);
      end else begin
        e = outq.pop_front();
        if (m_tdata !== e[31:0] || m_tlast !== e[32]) begin
          errors++;
          if (errors <= 20) $display("[FAIL] step %0d output %h last %0d, model %h last %0d", n_steps, m_tdata, m_tlast,
                                     e[31:0], e[32]);
        end
      end
    end
  end

  // ---------------------------------------------------------------- AXI4-Lite master
  task automatic axi_write(input logic [13:0] a, input logic [31:0] d, output logic [1:0] resp);
    // AW and W each start after their own random delay (either may come first) and are held until their
    // handshake, which is sampled every cycle
    int daw, dw;
    bit aw_done, w_done;
    daw = (stall == 0) ? 0 : int'(rnd() % 3);
    dw  = (stall == 0) ? 0 : int'(rnd() % 3);
    aw_done = 0; w_done = 0;
    awaddr = a; wdata = d;
    while (!(aw_done && w_done)) begin
      @(negedge clk);
      awvalid = !aw_done && daw == 0;
      wvalid  = !w_done && dw == 0;
      if (daw > 0) daw--;
      if (dw > 0) dw--;
      @(posedge clk);
      if (awvalid && awready) aw_done = 1;
      if (wvalid && wready) w_done = 1;
    end
    @(negedge clk);
    awvalid = 0; wvalid = 0;
    bready = (stall == 0) || (rnd() % 2 == 0);
    while (!(bvalid && bready)) begin
      @(negedge clk);
      bready = (stall == 0) || (rnd() % 3 != 0);
    end
    resp = bresp;
    @(negedge clk);
    bready = 0;
    n_axil++;
  endtask

  task automatic axi_read(input logic [13:0] a, output logic [31:0] d, output logic [1:0] resp);
    @(negedge clk);
    araddr = a; arvalid = 1;
    do @(posedge clk); while (!arready);
    @(negedge clk);
    arvalid = 0;
    rready = (stall == 0) || (rnd() % 2 == 0);
    while (!(rvalid && rready)) begin
      @(negedge clk);
      rready = (stall == 0) || (rnd() % 3 != 0);
    end
    d = rdata; resp = rresp;
    @(negedge clk);
    rready = 0;
    n_axil++;
  endtask

  task automatic wr(input logic [13:0] a, input logic [31:0] d);
    logic [1:0] r;
    axi_write(a, d, r);
    if (r != 2'b00) begin errors++; if (errors <= 20) $display("[FAIL] write %h: SLVERR", a); end
  endtask
  task automatic rd(input logic [13:0] a, output logic [31:0] d);
    logic [1:0] r;
    axi_read(a, d, r);
    if (r != 2'b00) begin errors++; if (errors <= 20) $display("[FAIL] read %h: SLVERR", a); end
  endtask

  task automatic check(input string what, input logic [31:0] got, input logic [31:0] exp);
    n_dir++;
    if (got !== exp) begin
      errors++;
      if (errors <= 20) $display("[FAIL] step %0d: %s = %h, expected %h", n_steps, what, got, exp);
    end
  endtask

  localparam logic [13:0] CONTROL = 14'h000, STATUS = 14'h004, CONFIG = 14'h008, VERSION = 14'h00C,
                          STEP_COUNT = 14'h010, SAT_COUNT = 14'h014, CYCLES = 14'h018, OUT_EXP = 14'h01C,
                          DIV_CAUSE = 14'h020;

  task automatic wait_irq();
    int t;
    t = 0;
    while (!irq) begin @(negedge clk); t++; if (t > 200000) begin $display("[FAIL] step timeout"); $finish; end end
  endtask

  task automatic wait_outputs();
    int t;
    t = 0;
    while (outq.size() != 0 && t < 1000) begin @(negedge clk); t++; end
    if (outq.size() != 0) begin errors++; $display("[FAIL] step %0d: %0d output words missing", n_steps, outq.size()); outq.delete(); end
  endtask

  string fvec, line, cmd;
  initial begin
    int fd, r, i1;
    logic [31:0] a, d, q, s0;
    logic [1:0] resp;
    if (!$value$plusargs("vec=%s", fvec)) fvec = "build/vectors/core_cartpole_l4.txt";
    if (!$value$plusargs("stall=%d", stall)) stall = 30;
    awvalid = 0; wvalid = 0; bready = 0; arvalid = 0; rready = 0; awaddr = '0; araddr = '0; wdata = '0;
    repeat (3) @(negedge clk);
    rst_n = 1'b1;
    fd = $fopen(fvec, "r");
    if (fd == 0) begin $display("[FAIL] cannot open %s", fvec); errors++; end
    while (fd != 0 && $fgets(line, fd) != 0) begin
      if (line.len() < 1 || line[0] == "#") continue;
      cmd = line.substr(0, 0);
      case (cmd)
        "K": begin
          // one W1C bit at a time, each checked: DONE, SAT (clears SAT_COUNT), DIVERGED, BAD_PROGRAM, BAD_INPUT
          for (int bit_i = 1; bit_i <= 5; bit_i++) begin
            wr(STATUS, 32'(1) << bit_i);
            rd(STATUS, q);
            check($sformatf("STATUS bit %0d after its W1C", bit_i), 32'(q[bit_i]), 32'h0);
          end
          rd(SAT_COUNT, q); check("SAT_COUNT after STATUS.SAT W1C", q, 32'h0);
          rd(DIV_CAUSE, q); check("DIV_CAUSE after STATUS.DIVERGED W1C", q, 32'h0);
        end
        "X": begin r = $sscanf(line, "X %d", i1); wr(OUT_EXP, 32'(i1)); end
        "W": begin r = $sscanf(line, "W %h %h", a, d); wr({a[11:0], 2'b00}, d); end
        "R": begin
          r = $sscanf(line, "R %h %h", a, d);
          rd({a[11:0], 2'b00}, q);
          n_reads++;
          if (q !== d) begin
            errors++;
            if (errors <= 20) $display("[FAIL] step %0d read %h: %h, model %h", n_steps, a, q, d);
          end
        end
        "U": begin r = $sscanf(line, "U %h %d", d, i1); inq.push_back({i1[0], d}); end
        "O": begin r = $sscanf(line, "O %h %d", d, i1); outq.push_back({i1[0], d}); end
        "S", "G": begin
          wr(CONTROL, 32'h5);                          // STEP, IRQ_EN
          wait_irq();
          n_steps++;
          wait_outputs();
          rd(STATUS, q);
          check("STATUS.DONE with the interrupt", 32'(q[1]), 32'h1);
          if (cmd == "S" && q[5:4] != 2'b00) begin
            errors++;
            if (errors <= 20) $display("[FAIL] step %0d: STATUS %h (bad program / bad input)", n_steps, q);
          end
          wr(STATUS, 32'h2);                           // clear DONE: irq drops
          @(negedge clk);
          if (irq) begin errors++; $display("[FAIL] irq still high after clearing DONE"); end
        end
        "Y": begin
          r = $sscanf(line, "Y %d", i1);
          if (stall == 0) begin rd(CYCLES, q); n_cyc++; check("CYCLES_LAST_STEP", q, 32'(i1)); end
        end
        "C": begin
          r = $sscanf(line, "C %h %d", d, i1);
          rd(SAT_COUNT, q); check("SAT_COUNT", q, d);
          rd(STATUS, q); check("STATUS.DIVERGED", 32'(q[3]), 32'(i1)); check("STATUS.SAT", 32'(q[2]), 32'(d != 0));
        end
        "N": begin r = $sscanf(line, "N %d", i1); rd(STEP_COUNT, q); check("STEP_COUNT", q, 32'(i1)); end
        "P": begin r = $sscanf(line, "P %d", i1); rd(STATUS, q); check("STATUS.BAD_PROGRAM", 32'(q[4]), 32'(i1)); end
        "B": begin r = $sscanf(line, "B %d", i1); rd(STATUS, q); check("STATUS.BAD_INPUT", 32'(q[5]), 32'(i1)); end
        "D": begin r = $sscanf(line, "D %h", d); rd(DIV_CAUSE, q); check("DIV_CAUSE", q, d); end
        "E": begin
          r = $sscanf(line, "E %h %d", a, i1);
          axi_read({a[11:0], 2'b00}, q, resp);
          check($sformatf("SLVERR at %h", {a[11:0], 2'b00}), 32'(resp == 2'b10), 32'(i1));
        end
        "Z": begin
          r = $sscanf(line, "Z %h", a);
          wr(CONTROL, 32'h5);
          wr(14'h200, 32'hFFFF_FFFF);                  // UCODE[0], ignored while busy
          wr(14'h100, 32'h0);                          // DESC[0], ignored
          rd({a[11:0], 2'b00}, q);
          check("matrix read while busy", q, 32'h0);
          rd(STATUS, q);
          check("STATUS.BUSY during the step", 32'(q[0]), 32'h1);
          wait_irq();
          n_steps++;
          wait_outputs();
          wr(STATUS, 32'h2);
        end
        "A": begin
          r = $sscanf(line, "A %d", i1);
          rd(STEP_COUNT, s0);
          wr(CONTROL, 32'h8);                          // BATCH, no interrupt
          q = s0;
          while (q < s0 + 32'(i1)) rd(STEP_COUNT, q);
          check("irq low in BATCH without IRQ_EN", 32'(irq), 32'h0);
          wr(CONTROL, 32'h0);
          n_steps += i1;
          wait_outputs();
          check("steps run in BATCH", q - s0, 32'(i1));
          rd(STATUS, q); check("STATUS.DONE after BATCH steps", 32'(q[1]), 32'h1);
          wr(CONTROL, 32'h4); @(negedge clk);          // IRQ_EN with DONE set: the level appears
          check("irq follows IRQ_EN", 32'(irq), 32'h1);
          wr(STATUS, 32'h2); wr(CONTROL, 32'h0);
        end
        "T": begin
          rd(CONFIG, q);  check("CONFIG", q, {8'($clog2(DEPTH)), 7'd8, 1'b1, 8'(LANES), 8'(W)});
          rd(VERSION, q); check("VERSION", q, 32'h0001_0000);
          axi_write(VERSION, 32'h1234, resp);    check("SLVERR on a write to VERSION", 32'(resp), 32'h2);
          rd(VERSION, q); check("VERSION unchanged", q, 32'h0001_0000);
          axi_write(STEP_COUNT, 32'h7, resp);    check("SLVERR on a write to STEP_COUNT", 32'(resp), 32'h2);
          axi_read(14'h024, q, resp);            check("SLVERR on a read of 0x024", 32'(resp), 32'h2);
          axi_read(14'h0FC, q, resp);            check("SLVERR on a read of 0x0FC", 32'(resp), 32'h2);
          axi_write(14'h300, 32'h0, resp);       check("SLVERR on a write past UCODE", 32'(resp), 32'h2);
          wr(OUT_EXP, 32'hFFFF_FFF0); rd(OUT_EXP, q); check("OUT_EXP sign-extends", q, 32'hFFFF_FFF0);
          wr(CONTROL, 32'hC); rd(CONTROL, q); check("CONTROL reads IRQ_EN and BATCH, STEP reads 0", q, 32'hC);
          wr(CONTROL, 32'h0);
        end
        default: begin $display("[FAIL] bad command: %s", line); errors++; end
      endcase
    end
    if (fd != 0) $fclose(fd);
    repeat (5) @(negedge clk);
    $display("STATS steps=%0d reads=%0d outputs=%0d cycle_checks=%0d directed=%0d axil=%0d sva_failures=%0d check_failures=%0d",
             n_steps, n_reads, n_out, n_cyc, n_dir, n_axil, sva_pkg::fail_count, errors + sva_pkg::fail_count);
    $display("RESULT: %s", (errors == 0 && sva_pkg::fail_count == 0) ? "PASS" : "FAIL");
    $finish;
  end
endmodule

`default_nettype wire
