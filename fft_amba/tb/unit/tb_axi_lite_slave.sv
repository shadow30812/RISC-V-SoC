// tb_axi_lite_slave.sv -- unit test of the generic AXI4-Lite slave.
//
// The slave fronts a behavioural register bank with random wait states
// (0..3 cycles before ack), SLVERR for offsets >= 0x40, byte strobes, and a
// read side effect (reads of 0x3C increment a pop counter).  A random mix of
// writes and reads is issued with random AW/W order and channel gaps;
// a phase runs a write and a read concurrently.  Checks: read data and
// responses against a register model, exactly one bank request/ack per
// transaction (side-effect count = reads issued), and the bound AXI4-Lite
// protocol checker.

module tb_axi_lite_slave;
  localparam int AW = 8;
  logic clk = 0;
  always #5 clk = ~clk;
  logic rst_n = 0;

  logic [AW-1:0] awaddr, araddr, wr_addr, rd_addr;
  logic [2:0]    awprot, arprot;
  logic          awvalid, awready, wvalid, wready, bvalid, bready, arvalid, arready, rvalid, rready;
  logic [31:0]   wdata, rdata, wr_data, rd_data;
  logic [3:0]    wstrb, wr_strb;
  logic [1:0]    bresp, rresp;
  logic          wr_req, wr_ack, wr_err, rd_req, rd_ack, rd_err;

  axi_lite_slave #(.ADDR_W(AW)) dut (
    .clk(clk), .rst_n(rst_n),
    .s_axil_awaddr(awaddr), .s_axil_awprot(awprot), .s_axil_awvalid(awvalid), .s_axil_awready(awready),
    .s_axil_wdata(wdata), .s_axil_wstrb(wstrb), .s_axil_wvalid(wvalid), .s_axil_wready(wready),
    .s_axil_bresp(bresp), .s_axil_bvalid(bvalid), .s_axil_bready(bready),
    .s_axil_araddr(araddr), .s_axil_arprot(arprot), .s_axil_arvalid(arvalid), .s_axil_arready(arready),
    .s_axil_rdata(rdata), .s_axil_rresp(rresp), .s_axil_rvalid(rvalid), .s_axil_rready(rready),
    .wr_req(wr_req), .wr_addr(wr_addr), .wr_data(wr_data), .wr_strb(wr_strb), .wr_ack(wr_ack), .wr_err(wr_err),
    .rd_req(rd_req), .rd_addr(rd_addr), .rd_ack(rd_ack), .rd_data(rd_data), .rd_err(rd_err));

  axi_lite_driver #(.ADDR_W(AW)) bfm (
    .clk(clk), .awaddr(awaddr), .awprot(awprot), .awvalid(awvalid), .awready(awready),
    .wdata(wdata), .wstrb(wstrb), .wvalid(wvalid), .wready(wready), .bresp(bresp),
    .bvalid(bvalid), .bready(bready), .araddr(araddr), .arprot(arprot), .arvalid(arvalid),
    .arready(arready), .rdata(rdata), .rresp(rresp), .rvalid(rvalid), .rready(rready));

  axil_protocol_sva #(.ADDR_W(AW), .DATA_W(32), .MAX_OUTSTANDING(1), .NAME("slave")) u_sva (
    .clk(clk), .rst_n(rst_n), .awaddr(awaddr), .awprot(awprot), .awvalid(awvalid), .awready(awready),
    .wdata(wdata), .wstrb(wstrb), .wvalid(wvalid), .wready(wready), .bresp(bresp), .bvalid(bvalid),
    .bready(bready), .araddr(araddr), .arprot(arprot), .arvalid(arvalid), .arready(arready),
    .rdata(rdata), .rresp(rresp), .rvalid(rvalid), .rready(rready));

  // ---------------- behavioural register bank ----------------
  logic [31:0] regs [16];
  int          pops = 0, wr_acks = 0, rd_acks = 0;
  int          wr_wait = 0, rd_wait = 0;
  longint unsigned brs;
  bit          wr_ack_d = 0, rd_ack_d = 0;

  assign wr_ack  = wr_req && (wr_wait == 0);
  assign rd_ack  = rd_req && (rd_wait == 0);
  assign wr_err  = wr_addr >= 8'h40;
  assign rd_err  = rd_addr >= 8'h40;
  assign rd_data = (rd_addr < 8'h40) ? regs[rd_addr[5:2]] : 32'hDEAD_BEEF;

  always @(posedge clk) begin
    if (!rst_n) begin
      wr_wait <= 0; rd_wait <= 0;
      for (int i = 0; i < 16; i++) regs[i] <= 32'(i) * 32'h0101_0101;
    end else begin
      if (wr_req && !wr_ack) wr_wait <= wr_wait - 1;
      else if (!wr_req)      wr_wait <= int'(tb_pkg::rng_range(brs, 0, 3));
      if (rd_req && !rd_ack) rd_wait <= rd_wait - 1;
      else if (!rd_req)      rd_wait <= int'(tb_pkg::rng_range(brs, 0, 3));
      if (wr_ack) begin
        wr_acks++;
        if (!wr_err)
          for (int b = 0; b < 4; b++) if (wr_strb[b]) regs[wr_addr[5:2]][8*b +: 8] <= wr_data[8*b +: 8];
      end
      if (rd_ack) begin
        rd_acks++;
        if (rd_addr == 8'h3C) pops++;
      end
      wr_ack_d <= wr_ack;
      rd_ack_d <= rd_ack;
    end
  end

  int errors = 0, checks = 0, reads_3c = 0, n_wr = 0, n_rd = 0;
  logic [31:0] model [16];

  task automatic chk(bit ok, string msg);
    checks++;
    if (!ok) begin errors++; if (errors <= 10) $display("FAIL: %s", msg); end
  endtask

  // a request must drop in the cycle after its ack (exactly-once)
  always @(negedge clk) if (rst_n) begin
    if (wr_ack_d) chk(!wr_req, "wr_req re-asserted right after ack");
    if (rd_ack_d) chk(!rd_req, "rd_req re-asserted right after ack");
  end

  task automatic do_write(logic [7:0] a, logic [31:0] d, logic [3:0] s);
    logic [1:0] r;
    bfm.write(a, d, s, r);
    n_wr++;
    chk(r == ((a >= 8'h40) ? 2'b10 : 2'b00), $sformatf("write %h resp %0d", a, r));
    if (a < 8'h40) for (int b = 0; b < 4; b++) if (s[b]) model[a[5:2]][8*b +: 8] = d[8*b +: 8];
  endtask

  task automatic do_read(logic [7:0] a);
    logic [31:0] d;
    logic [1:0] r;
    bfm.read(a, d, r);
    n_rd++;
    if (a == 8'h3C) reads_3c++;
    chk(r == ((a >= 8'h40) ? 2'b10 : 2'b00), $sformatf("read %h resp %0d", a, r));
    if (a < 8'h40) chk(d == model[a[5:2]], $sformatf("read %h data %h exp %h", a, d, model[a[5:2]]));
    else           chk(d == 32'h0, "error read data not zero");
  endtask

  initial begin
    longint unsigned rs;
    rs = tb_pkg::rng_seed(37, 0);
    brs = tb_pkg::rng_seed(37, 1);
    bfm.configure(37, 4);
    for (int i = 0; i < 16; i++) model[i] = 32'(i) * 32'h0101_0101;
    repeat (3) @(negedge clk);
    rst_n = 1;
    repeat (2) @(negedge clk);
    for (int it = 0; it < 3000; it++) begin
      logic [7:0] a;
      a = (tb_pkg::rng_chance(rs, 10)) ? 8'(tb_pkg::rng_range(rs, 16, 63)) << 2
                                        : 8'(tb_pkg::rng_range(rs, 0, 15)) << 2;
      if (tb_pkg::rng_chance(rs, 50))
        do_write(a, 32'(tb_pkg::rng_next(rs)), 4'(tb_pkg::rng_range(rs, 0, 15)));
      else
        do_read(a);
    end
    // concurrent write + read on independent channels (different registers)
    bfm.no_lock = 1'b1;
    for (int it = 0; it < 500; it++) begin
      logic [7:0] aw, ar;
      aw = 8'(tb_pkg::rng_range(rs, 0, 7)) << 2;
      ar = 8'(tb_pkg::rng_range(rs, 8, 15)) << 2;
      fork
        do_write(aw, 32'(tb_pkg::rng_next(rs)), 4'hF);
        do_read(ar);
      join
    end
    bfm.no_lock = 1'b0;
    repeat (10) @(negedge clk);
    chk(pops == reads_3c, $sformatf("read side effects %0d != reads %0d", pops, reads_3c));
    chk(wr_acks == n_wr && rd_acks == n_rd, $sformatf("acks %0d/%0d vs transactions %0d/%0d", wr_acks, rd_acks, n_wr, n_rd));
    $display("tb_axi_lite_slave %s: checks=%0d errors=%0d writes=%0d reads=%0d", (errors == 0 && sva_pkg::fail_count == 0) ? "PASS" : "FAIL",
             checks, errors, n_wr, n_rd);
    tb_unit_pkg::write_json("tb_axi_lite_slave", checks, errors);
    $finish;
  end
endmodule : tb_axi_lite_slave
