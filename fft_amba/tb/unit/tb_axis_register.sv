// tb_axis_register.sv -- unit test of the skid buffer and the small FIFO.
//
// axis_register: sequence-numbered beats with random TVALID/TREADY; checks
// order, no loss, no duplication, AXI4-Stream rules on both sides (bound
// checker) and one beat per cycle when both sides are always ready.
// Also: clr keeps a presented beat (KEEP_PRESENTED=1).
// sync_fifo: random push/pop against a queue model, full/empty/count.

module tb_axis_register;
  logic clk = 0;
  always #5 clk = ~clk;
  logic rst_n = 0, clr = 0;

  // ---------------- axis_register ----------------
  logic        s_valid = 0, s_ready, m_valid, m_ready = 0;
  logic [15:0] s_data = 0, m_data;
  axis_register #(.W(16)) dut (.clk(clk), .rst_n(rst_n), .clr(clr), .s_valid(s_valid),
    .s_ready(s_ready), .s_data(s_data), .m_valid(m_valid), .m_ready(m_ready), .m_data(m_data));
  axis_protocol_sva #(.W(16), .NAME("skid_s")) u_sva_s (.clk(clk), .rst_n(rst_n), .tvalid(s_valid),
    .tready(s_ready), .tdata(s_data), .tlast(1'b0));
  axis_protocol_sva #(.W(16), .NAME("skid_m")) u_sva_m (.clk(clk), .rst_n(rst_n), .tvalid(m_valid),
    .tready(m_ready), .tdata(m_data), .tlast(1'b0));

  // ---------------- sync_fifo ----------------
  logic       push = 0, pop = 0, full, empty;
  logic [7:0] wr_data = 0, rd_data;
  logic [3:0] count;
  sync_fifo #(.DEPTH(8), .W(8)) u_fifo (.clk(clk), .rst_n(rst_n), .clr(1'b0), .push(push),
    .wr_data(wr_data), .pop(pop), .rd_data(rd_data), .full(full), .empty(empty), .count(count));

  int errors = 0, checks = 0;
  longint unsigned rs;
  int next_out = 0, sent = 0, p_v = 50, p_r = 50, full_cycles = 0;
  bit s_ready_q = 1'b1;

  task automatic chk(bit ok, string msg);
    checks++;
    if (!ok) begin errors++; if (errors <= 10) $display("FAIL: %s", msg); end
  endtask

  initial begin
    byte q[$];
    rs = tb_pkg::rng_seed(31, 0);
    repeat (3) @(negedge clk);
    rst_n = 1;
    // skid buffer: 6 phases of different valid/ready densities (last: 100/100)
    for (int ph = 0; ph < 6; ph++) begin
      int start_out, start_cyc;
      p_v = (ph == 5) ? 100 : 20 + 15 * ph;
      p_r = (ph == 5) ? 100 : 90 - 15 * ph;
      start_out = next_out; start_cyc = 0;
      for (int c = 0; c < 3000; c++) begin
        @(negedge clk);
        if (!s_valid || s_ready_q) begin
          s_valid = tb_pkg::rng_chance(rs, p_v);
          if (s_valid) s_data = 16'(sent);
        end
        m_ready = tb_pkg::rng_chance(rs, p_r);
        #1;
        s_ready_q = s_valid && s_ready;
        if (s_ready_q) sent++;
        if (m_valid && m_ready) begin
          chk(int'(m_data) == (next_out & 16'hFFFF), $sformatf("skid order: got %0d exp %0d", m_data, next_out));
          next_out++;
        end
      end
      if (ph == 5) chk(next_out - start_out >= 2990, $sformatf("skid throughput %0d/3000", next_out - start_out));
    end
    // drain
    @(negedge clk); s_valid = 0; m_ready = 1;
    #1;
    repeat (6) begin
      if (m_valid && m_ready) begin
        chk(int'(m_data) == (next_out & 16'hFFFF), "skid drain order");
        next_out++;
      end
      @(negedge clk); #1;
    end
    chk(next_out == sent, $sformatf("skid lost/duplicated: sent %0d received %0d", sent, next_out));
    // clr while a beat is presented and stalled: it must survive
    @(negedge clk); m_ready = 0; s_valid = 1; s_data = 16'hBEEF;
    @(negedge clk); s_valid = 1; s_data = 16'hCAFE;      // second beat goes to the skid entry
    @(negedge clk); s_valid = 0; clr = 1;
    @(negedge clk); clr = 0;
    #1; chk(m_valid && m_data == 16'hBEEF, "clr dropped the presented beat");
    m_ready = 1;
    @(negedge clk); #1; chk(!m_valid, "skid entry not dropped by clr");
    // sync_fifo
    for (int c = 0; c < 20000; c++) begin
      @(negedge clk);
      push = tb_pkg::rng_chance(rs, (c / 2000) % 2 ? 70 : 30);
      pop  = tb_pkg::rng_chance(rs, (c / 2000) % 2 ? 30 : 70);
      wr_data = 8'(tb_pkg::rng_next(rs));
      #1;
      chk(int'(count) == q.size() && full == (q.size() == 8) && empty == (q.size() == 0),
          $sformatf("fifo flags count=%0d model=%0d", count, q.size()));
      if (!empty) chk(rd_data == q[0], "fifo head data");
      if (full) full_cycles++;
      if (pop && !empty) void'(q.pop_front());
      if (push && !full) q.push_back(wr_data);
    end
    chk(full_cycles > 0, "fifo never reached full");
    $display("tb_axis_register %s: checks=%0d errors=%0d beats=%0d", (errors == 0 && sva_pkg::fail_count == 0) ? "PASS" : "FAIL",
             checks, errors, sent);
    tb_unit_pkg::write_json("tb_axis_register", checks, errors);
    $finish;
  end
endmodule : tb_axis_register
