// tb_cpu_bus.sv -- Phase 4 system bench: rv32i_core + mmio2axil +
// axil_interconnect with the SoC decode table, axil_spi in slot 0, axil_timer
// in slot 4, and axil_mem_slave models standing in for the FFT control, TX and
// RX slots (1-3; offset 0x8 of each answers after LATE_CYCLES, beyond the
// watchdog). One clock domain (clk_cpu), reset through rst_sync.
//
// Program: +hex=<instruction image> [+dhex=<data image>] (sw/build_fw.py or
// RV32I asm.py output). The run ends on
//   * a TIMER.TEST signature: 0x600D_C0DE PASS, 0xFAcc_iiii FAIL (code, index),
//   * a halt of the hart (ECALL after the signature; anything else is a FAIL),
//   * the legacy halt loop "jal x0, ." (programs written for the RV32I legacy
//     top), after which +chk=<file> register checks ("0 <reg> <hex value>")
//     are applied,
//   * +max_cycles (default 2,000,000): FAIL.
// SPI MISO is looped back to MOSI. Checks during the run: axil_protocol_sva on
// the bridge port and every slave port, mmio2axil_sva (bound), the RV32I MMIO
// contract C2 against the real core (in the cycle after mmio_ready, a high
// mmio_req belongs to a different instruction), and at the end exactly one AR
// per retired MMIO load and one AW + W per retired MMIO store.

`default_nettype none

module tb_cpu_bus #(
  parameter int PRECISE = 0,  // core configuration (scripts/soclib.py CORES)
  parameter int EN_M    = 0,
  parameter int EN_C    = 0
);
  localparam int N = 5;
  localparam int WDT = 4096;
  localparam int LATE = 6000;
  localparam logic [N-1:0][31:0] BASE = {32'h8004_0000, 32'h8003_0000, 32'h8002_0000, 32'h8001_0000, 32'h8000_0000};
  localparam logic [N-1:0][31:0] MASK = {32'hFFFF_FFC0, 32'hFFFF_FFF0, 32'hFFFF_FFF0, 32'hFFFF_FF00, 32'hFFFF_FFF0};

  logic clk = 1'b0;
  always #5 clk = ~clk;
  logic ext_rst_n = 1'b0;
  logic rst_n;

  rst_sync #(.STAGES(2)) u_rst (.clk(clk), .arst_n(ext_rst_n), .rst_n(rst_n));

  // ------------------------------------------------------------- the core
  logic        mmio_req, mmio_wr_en, mmio_ready, halted;
  logic [31:0] mmio_addr, mmio_wdata, mmio_rdata, halt_pc, halt_inst;
  logic [3:0]  halt_cause;
  logic        core_mmio_err;  // the bridge's err_valid (below): a bus error traps in precise mode

  rv32i_core #(.INIT_HEX("none"), .DINIT_HEX("none"), .RAM_ADDR_WIDTH(12),
               .TRAP_MODE(PRECISE != 0 ? "precise" : "halt"), .EN_M(EN_M), .EN_C(EN_C)) u_core (
      .clk(clk), .rst_n(rst_n),
      .mmio_req(mmio_req), .mmio_wr_en(mmio_wr_en), .mmio_addr(mmio_addr), .mmio_wdata(mmio_wdata),
      .mmio_rdata(mmio_rdata), .mmio_ready(mmio_ready), .mmio_err(core_mmio_err),
      .irq_software(1'b0), .irq_timer(1'b0), .irq_external(1'b0), .mtime(64'h0),  // no CLINT on this bench
      .halted(halted), .halt_cause(halt_cause), .halt_pc(halt_pc), .halt_inst(halt_inst),
      // v2.1 DMA port: unused here (EN_DMA_PORT = 0)
      .s_axi_awid(2'b0), .s_axi_awaddr(32'b0), .s_axi_awlen(8'b0), .s_axi_awsize(3'b0), .s_axi_awburst(2'b0),
      .s_axi_awvalid(1'b0), .s_axi_awready(), .s_axi_wdata(32'b0), .s_axi_wstrb(4'b0), .s_axi_wlast(1'b0),
      .s_axi_wvalid(1'b0), .s_axi_wready(), .s_axi_bid(), .s_axi_bresp(), .s_axi_bvalid(), .s_axi_bready(1'b0),
      .s_axi_arid(2'b0), .s_axi_araddr(32'b0), .s_axi_arlen(8'b0), .s_axi_arsize(3'b0), .s_axi_arburst(2'b0),
      .s_axi_arvalid(1'b0), .s_axi_arready(), .s_axi_rid(), .s_axi_rdata(), .s_axi_rresp(), .s_axi_rlast(),
      .s_axi_rvalid(), .s_axi_rready(1'b0),
      // v2.2 debug module port: unused here (EN_DEBUG = 0)
      .dbg_halt_req(1'b0), .dbg_resume_req(1'b0), .dbg_halted(), .dbg_resume_ack(), .dbg_reg_req(1'b0),
      .dbg_reg_we(1'b0), .dbg_reg_no(16'b0), .dbg_reg_wdata(32'b0), .dbg_reg_ack(), .dbg_reg_err(),
      .dbg_reg_rdata(), .dbg_imem_en(1'b0), .dbg_imem_we(1'b0), .dbg_imem_be(4'b0),
      .dbg_imem_addr(12'b0), .dbg_imem_wdata(32'b0), .dbg_imem_rdata());

  // ------------------------------------------------------------ the bridge
  logic [31:0] awaddr, wdata, araddr, rdata;
  logic [2:0]  awprot, arprot;
  logic [3:0]  wstrb;
  logic [1:0]  bresp, rresp;
  logic        awvalid, awready, wvalid, wready, bvalid, bready, arvalid, arready, rvalid, rready;
  logic        err_valid, err_write;
  logic [1:0]  err_resp;
  logic [31:0] err_addr;
  assign core_mmio_err = err_valid;

  mmio2axil u_bridge (
      .clk(clk), .rst_n(rst_n),
      .mmio_req(mmio_req), .mmio_wr_en(mmio_wr_en), .mmio_addr(mmio_addr), .mmio_wdata(mmio_wdata),
      .mmio_rdata(mmio_rdata), .mmio_ready(mmio_ready),
      .m_axil_awaddr(awaddr), .m_axil_awprot(awprot), .m_axil_awvalid(awvalid), .m_axil_awready(awready),
      .m_axil_wdata(wdata), .m_axil_wstrb(wstrb), .m_axil_wvalid(wvalid), .m_axil_wready(wready),
      .m_axil_bresp(bresp), .m_axil_bvalid(bvalid), .m_axil_bready(bready),
      .m_axil_araddr(araddr), .m_axil_arprot(arprot), .m_axil_arvalid(arvalid), .m_axil_arready(arready),
      .m_axil_rdata(rdata), .m_axil_rresp(rresp), .m_axil_rvalid(rvalid), .m_axil_rready(rready),
      .err_valid(err_valid), .err_resp(err_resp), .err_addr(err_addr), .err_write(err_write));

  axil_protocol_sva #(.ADDR_W(32), .MAX_OUTSTANDING(1), .NAME("bridge")) u_sva_br (
      .clk(clk), .rst_n(rst_n), .awaddr(awaddr), .awprot(awprot), .awvalid(awvalid), .awready(awready),
      .wdata(wdata), .wstrb(wstrb), .wvalid(wvalid), .wready(wready), .bresp(bresp), .bvalid(bvalid),
      .bready(bready), .araddr(araddr), .arprot(arprot), .arvalid(arvalid), .arready(arready),
      .rdata(rdata), .rresp(rresp), .rvalid(rvalid), .rready(rready));

  // ------------------------------------------------------- the interconnect
  logic [N-1:0][31:0] s_awaddr, s_wdata, s_araddr, s_rdata;
  logic [N-1:0][2:0]  s_awprot, s_arprot;
  logic [N-1:0][3:0]  s_wstrb;
  logic [N-1:0][1:0]  s_bresp, s_rresp;
  logic [N-1:0]       s_awvalid, s_awready, s_wvalid, s_wready, s_bvalid, s_bready;
  logic [N-1:0]       s_arvalid, s_arready, s_rvalid, s_rready;
  logic               wdt_event, orphan_event;
  logic [2:0]         evt_slave;

  axil_interconnect #(.N_SLAVES(N), .BASE(BASE), .MASK(MASK), .WDT_CYCLES(WDT)) u_icn (
      .clk(clk), .rst_n(rst_n),
      .s_axil_awaddr(awaddr), .s_axil_awprot(awprot), .s_axil_awvalid(awvalid), .s_axil_awready(awready),
      .s_axil_wdata(wdata), .s_axil_wstrb(wstrb), .s_axil_wvalid(wvalid), .s_axil_wready(wready),
      .s_axil_bresp(bresp), .s_axil_bvalid(bvalid), .s_axil_bready(bready),
      .s_axil_araddr(araddr), .s_axil_arprot(arprot), .s_axil_arvalid(arvalid), .s_axil_arready(arready),
      .s_axil_rdata(rdata), .s_axil_rresp(rresp), .s_axil_rvalid(rvalid), .s_axil_rready(rready),
      .m_axil_awaddr(s_awaddr), .m_axil_awprot(s_awprot), .m_axil_awvalid(s_awvalid), .m_axil_awready(s_awready),
      .m_axil_wdata(s_wdata), .m_axil_wstrb(s_wstrb), .m_axil_wvalid(s_wvalid), .m_axil_wready(s_wready),
      .m_axil_bresp(s_bresp), .m_axil_bvalid(s_bvalid), .m_axil_bready(s_bready),
      .m_axil_araddr(s_araddr), .m_axil_arprot(s_arprot), .m_axil_arvalid(s_arvalid), .m_axil_arready(s_arready),
      .m_axil_rdata(s_rdata), .m_axil_rresp(s_rresp), .m_axil_rvalid(s_rvalid), .m_axil_rready(s_rready),
      .wdt_event(wdt_event), .orphan_event(orphan_event), .evt_slave(evt_slave));

  // ---------------------------------------------------------------- slaves
  logic spi_miso, spi_mosi, spi_sclk, spi_cs_n;
  assign spi_miso = spi_mosi;  // loopback

  axil_spi u_spi (
      .clk(clk), .rst_n(rst_n),
      .s_axil_awaddr(s_awaddr[0][3:0]), .s_axil_awprot(s_awprot[0]), .s_axil_awvalid(s_awvalid[0]),
      .s_axil_awready(s_awready[0]), .s_axil_wdata(s_wdata[0]), .s_axil_wstrb(s_wstrb[0]),
      .s_axil_wvalid(s_wvalid[0]), .s_axil_wready(s_wready[0]), .s_axil_bresp(s_bresp[0]),
      .s_axil_bvalid(s_bvalid[0]), .s_axil_bready(s_bready[0]), .s_axil_araddr(s_araddr[0][3:0]),
      .s_axil_arprot(s_arprot[0]), .s_axil_arvalid(s_arvalid[0]), .s_axil_arready(s_arready[0]),
      .s_axil_rdata(s_rdata[0]), .s_axil_rresp(s_rresp[0]), .s_axil_rvalid(s_rvalid[0]),
      .s_axil_rready(s_rready[0]),
      .spi_miso(spi_miso), .spi_mosi(spi_mosi), .spi_sclk(spi_sclk), .spi_cs_n(spi_cs_n));

  int unsigned unused_hs[N][5];
  logic [N-1:0] unused_late_pending, unused_late_done;
  int           unused_late_left[N];
  for (genvar i = 1; i <= 3; i++) begin : g_mem
    axil_mem_slave #(.IDX(i), .LATE_CYCLES(LATE)) u_mem (
        .clk(clk), .rst_n(rst_n),
        .awaddr(s_awaddr[i]), .awprot(s_awprot[i]), .awvalid(s_awvalid[i]), .awready(s_awready[i]),
        .wdata(s_wdata[i]), .wstrb(s_wstrb[i]), .wvalid(s_wvalid[i]), .wready(s_wready[i]),
        .bresp(s_bresp[i]), .bvalid(s_bvalid[i]), .bready(s_bready[i]),
        .araddr(s_araddr[i]), .arprot(s_arprot[i]), .arvalid(s_arvalid[i]), .arready(s_arready[i]),
        .rdata(s_rdata[i]), .rresp(s_rresp[i]), .rvalid(s_rvalid[i]), .rready(s_rready[i]),
        .p_ready_i(60), .max_lat_i(3),
        .aw_hs(unused_hs[i][0]), .w_hs(unused_hs[i][1]), .ar_hs(unused_hs[i][2]), .b_hs(unused_hs[i][3]),
        .r_hs(unused_hs[i][4]), .late_pending(unused_late_pending[i]), .late_left(unused_late_left[i]),
        .late_done(unused_late_done[i]));
  end

  logic        test_we, console_we;
  logic [31:0] test_value;
  logic [7:0]  console_char;

  axil_timer #(.LEVEL_W(16), .WDT_LIMIT(32'(WDT))) u_timer (
      .clk(clk), .rst_n(rst_n),
      .s_axil_awaddr(s_awaddr[4][5:0]), .s_axil_awprot(s_awprot[4]), .s_axil_awvalid(s_awvalid[4]),
      .s_axil_awready(s_awready[4]), .s_axil_wdata(s_wdata[4]), .s_axil_wstrb(s_wstrb[4]),
      .s_axil_wvalid(s_wvalid[4]), .s_axil_wready(s_wready[4]), .s_axil_bresp(s_bresp[4]),
      .s_axil_bvalid(s_bvalid[4]), .s_axil_bready(s_bready[4]), .s_axil_araddr(s_araddr[4][5:0]),
      .s_axil_arprot(s_arprot[4]), .s_axil_arvalid(s_arvalid[4]), .s_axil_arready(s_arready[4]),
      .s_axil_rdata(s_rdata[4]), .s_axil_rresp(s_rresp[4]), .s_axil_rvalid(s_rvalid[4]),
      .s_axil_rready(s_rready[4]),
      .err_valid(err_valid), .err_resp(err_resp), .err_addr(err_addr), .err_write(err_write),
      .wdt_event(wdt_event), .orphan_event(orphan_event), .tx_level(16'h0), .rx_level(16'h0),
      .test_we(test_we), .test_value(test_value), .console_we(console_we), .console_char(console_char));

  for (genvar i = 0; i < N; i++) begin : g_sva
    axil_protocol_sva #(.ADDR_W(32), .MAX_OUTSTANDING(1), .NAME($sformatf("slave%0d", i))) u_sva_s (
        .clk(clk), .rst_n(rst_n), .awaddr(s_awaddr[i]), .awprot(s_awprot[i]), .awvalid(s_awvalid[i]),
        .awready(s_awready[i]), .wdata(s_wdata[i]), .wstrb(s_wstrb[i]), .wvalid(s_wvalid[i]),
        .wready(s_wready[i]), .bresp(s_bresp[i]), .bvalid(s_bvalid[i]), .bready(s_bready[i]),
        .araddr(s_araddr[i]), .arprot(s_arprot[i]), .arvalid(s_arvalid[i]), .arready(s_arready[i]),
        .rdata(s_rdata[i]), .rresp(s_rresp[i]), .rvalid(s_rvalid[i]), .rready(s_rready[i]));
  end

  // ------------------------------------------------------- run monitoring
  int          errors, cycles, max_cycles, mmio_loads, mmio_stores, ar_hs, aw_hs, w_hs, b2b, n_wdt, n_orphan;
  int          n_err_events;
  logic        prev_ready;
  logic [31:0] prev_mem_pc;
  string       console;

  task automatic fail(string msg);
    errors++;
    if (errors <= 20) $display("[FAIL] t=%0t: %s", $time, msg);
  endtask

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      cycles <= 0; mmio_loads <= 0; mmio_stores <= 0; ar_hs <= 0; aw_hs <= 0; w_hs <= 0; b2b <= 0;
      n_wdt <= 0; n_orphan <= 0; n_err_events <= 0; prev_ready <= 1'b0; prev_mem_pc <= '0;
    end else begin
      cycles <= cycles + 1;
      if (arvalid && arready) ar_hs <= ar_hs + 1;
      if (awvalid && awready) aw_hs <= aw_hs + 1;
      if (wvalid && wready) w_hs <= w_hs + 1;
      if (wdt_event) n_wdt <= n_wdt + 1;
      if (orphan_event) n_orphan <= n_orphan + 1;
      if (err_valid) n_err_events <= n_err_events + 1;
      if (mmio_req && mmio_ready) begin
        if (mmio_wr_en) mmio_stores <= mmio_stores + 1;
        else mmio_loads <= mmio_loads + 1;
      end
      // C2 against the real core: after mmio_ready the instruction has left MEM
      prev_ready  <= mmio_req && mmio_ready;
      prev_mem_pc <= u_core.ex_mem_pc;
      if (prev_ready && mmio_req) begin
        b2b <= b2b + 1;
        if (u_core.ex_mem_pc == prev_mem_pc)
          fail($sformatf("C2: MMIO instruction at PC 0x%08h still in MEM after mmio_ready", prev_mem_pc));
      end
      if (console_we) begin
        $write("%c", console_char);
        console = {console, string'(console_char)};
      end
    end
  end

  // ---------------------------------------------------------------- main
  string       hex_file, dhex_file, chk_file, end_reason;
  logic [31:0] signature;
  bit          have_sig;

  initial begin
    errors = 0;
    have_sig = 0;
    console = "";
    if (!$value$plusargs("hex=%s", hex_file)) begin
      $display("[FAIL] usage: +hex=<file> [+dhex=<file>] [+chk=<file>] [+max_cycles=<n>]");
      $finish;
    end
    if (!$value$plusargs("max_cycles=%d", max_cycles)) max_cycles = 2000000;
    #1 $readmemh(hex_file, u_core.u_ram.iram);
    if ($value$plusargs("dhex=%s", dhex_file)) $readmemh(dhex_file, u_core.u_ram.dram);
    repeat (5) @(posedge clk);
    ext_rst_n = 1'b1;

    end_reason = "timeout";
    while (cycles < max_cycles) begin
      @(posedge clk);
      if (test_we && (test_value == 32'h600D_C0DE || test_value[31:24] == 8'hFA)) begin
        signature = test_value;
        have_sig = 1;
        end_reason = "signature";
        break;
      end
      if (test_we) $display("[%0d] TEST progress 0x%08h", cycles, test_value);
      if (halted) begin
        end_reason = "halt";
        break;
      end
      if (u_core.u_decode.actual_branch_valid && u_core.if_id_inst == 32'h0000_006F) begin
        end_reason = "halt_loop";
        break;
      end
    end
    // let the pipeline drain (the ECALL after the signature, the halt loop)
    repeat (50) @(posedge clk);

    if (end_reason == "timeout") fail($sformatf("no end of program after %0d cycles (PC 0x%08h)", max_cycles,
                                                 u_core.ex_mem_pc));
    if (have_sig && signature != 32'h600D_C0DE)
      fail($sformatf("firmware reported FAIL: code %0d, index %0d (0x%08h)", signature[23:16], signature[15:0],
                     signature));
    if (halted && !(have_sig && halt_cause == 4'd11))
      fail($sformatf("hart halted with cause %0d at PC 0x%08h (inst 0x%08h)", halt_cause, halt_pc, halt_inst));
    if (end_reason == "halt_loop" && $value$plusargs("chk=%s", chk_file)) check_regs(chk_file);
    if (ar_hs != mmio_loads || aw_hs != mmio_stores || w_hs != mmio_stores)
      fail($sformatf("exactly-once: %0d AR / %0d AW / %0d W handshakes for %0d MMIO loads and %0d stores",
                     ar_hs, aw_hs, w_hs, mmio_loads, mmio_stores));
    $display("STATS cycles=%0d mmio_loads=%0d mmio_stores=%0d back_to_back=%0d error_responses=%0d watchdog=%0d orphan=%0d signature=0x%08h end=%s check_failures=%0d assert_failures=%0d",
             cycles, mmio_loads, mmio_stores, b2b, n_err_events, n_wdt, n_orphan, have_sig ? signature : 32'h0,
             end_reason, errors, sva_pkg::fail_count);
    if (errors == 0 && sva_pkg::fail_count == 0) $display("RESULT: PASS");
    else $display("RESULT: FAIL (%0d check failures, %0d assertion failures)", errors, sva_pkg::fail_count);
    $finish;
  end

  task automatic check_regs(string path);
    int fd, kind, idx, n;
    logic [31:0] val;
    fd = $fopen(path, "r");
    if (fd == 0) begin
      fail($sformatf("cannot open %s", path));
      return;
    end
    while (!$feof(fd)) begin
      n = $fscanf(fd, "%d %d %h\n", kind, idx, val);
      if (n != 3) continue;
      if (kind == 0 && u_core.u_regfile.registers[idx] !== val)
        fail($sformatf("x%0d = 0x%08h, expected 0x%08h", idx, u_core.u_regfile.registers[idx], val));
    end
    $fclose(fd);
  endtask
endmodule

`default_nettype wire
