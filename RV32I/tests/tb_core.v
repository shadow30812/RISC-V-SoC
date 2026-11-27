`timescale 1ns / 1ps

// Core-level testbench: rv32i_core with an MMIO model behind its MMIO port.
//
// Core configuration (compile-time defines, set by run_tests.py --config):
//   (none)        v1.1: TRAP_MODE "halt", RV32I only
//   PRECISE       TRAP_MODE "precise": Zicsr, M-mode traps, interrupts, counters
//   EN_M          M extension
//   EN_C          C extension
//
//   +hex=<file>       instruction RAM image (required)
//   +dhex=<file>      data RAM image (optional)
//   +chk=<file>       checks, one "<kind> <index> <value>" line each, value in hex:
//                       0 <reg>   <value>   register
//                       1 <word>  <value>   data RAM word (byte address / 4)
//                       2 0       <count>   branch/JAL/JALR resolutions
//                       3 0       <cause>   halt cause (the run must end in a halt)
//                       4 0       <value>   last value written to TOHOST
//                       5 <word>  <value>   MMIO scratch word (offset / 4)
//                       6 0       <count>   traps taken (precise mode)
//                       7 0       <count>   interrupts taken (precise mode)
//                       8 0       0         none (the run must just end without a failure)
//   +mmio_wait=<n>    fixed MMIO wait states per access (default 0)
//   +mmio_rand=<n>    instead: random 0..n wait states per access (seeded by +seed)
//   +irq_rand=<n>     raise the external interrupt at random, on average every n
//                     cycles while it is low (software lowers it through EXT_IRQ)
//   +seed=<n>         random seed (default 1)
//   +max_cycles=<n>   timeout (default 200000)
//   +trace=<file>     commit trace for comparison with iss.py
//
// The run ends when the hart halts (halt mode: ECALL / EBREAK / illegal
// instruction / misaligned jump target) or when the halt loop "jal x0, <self>"
// (0x0000006F; c.j 0 expands to it) resolves; the pipeline then drains and
// the checks run. A halt loop fetched behind an instruction that then traps
// (or behind an MRET) is squashed by the redirect, and does not end the run.
//
// MMIO map (word accesses; the core's MMIO port is word-only):
//   0x8000_0000 .. 0x8000_00FC  64 scratch words, read/write
//   0x8000_1000                 TOHOST: write records the value (riscv-tests pass/fail)
//   0x8000_1004                 CONSOLE: write prints the low byte as a character
//   0x8000_1008                 CYCLE: read returns the cycle counter
//   0x8000_1010                 EXT_IRQ: bit 0 drives irq_external (read / write)
//   0x8000_1014                 MARK: a write prints "MARK <value> cycle=.. instret=.. c_icache=.. ..."
//                               (the cycle-cause counters below, for windowed CPI stacks)
//   0x8000_2000 .. 0x8000_2FFC  ERR: every access completes with mmio_err (bus error)
//   0x8001_0000                 CLINT msip (bit 0 -> irq_software)
//   0x8001_4000 / 0x8001_4004   CLINT mtimecmp low / high (reset: all ones)
//   0x8001_BFF8 / 0x8001_BFFC   CLINT mtime low / high (counts cycles after reset)
//   anything else               reads 0, writes are ignored and counted as stray
// irq_timer = (mtime >= mtimecmp).
//
// mmio_ready rises after the drawn number of wait cycles counted from the
// first cycle mmio_req is high for an access, and a new count starts for the
// next access even when mmio_req stays high across back-to-back MMIO
// instructions. Write side effects happen on the completing edge.

module tb_core;

  localparam HALT_INST = 32'h0000006F;
  localparam DRAIN_CYCLES = 20;
  localparam RAM_ADDR_WIDTH = `ifdef RAM_AW `RAM_AW `else 10 `endif;
`ifdef PRECISE
  localparam TRAP_MODE = "precise";
  localparam PRECISE = 1;
`else
  localparam TRAP_MODE = "halt";
  localparam PRECISE = 0;
`endif
`ifdef EN_M
  localparam EN_M = 1;
`else
  localparam EN_M = 0;
`endif
`ifdef EN_C
  localparam EN_C = 1;
`else
  localparam EN_C = 0;
`endif
`ifdef RV32I_DEBUG_TB
  localparam EN_DEBUG = 1;   // rv_debug Phase 4: the debug-mode lockstep driver below
`else
  localparam EN_DEBUG = 0;
`endif

  // v2.2 debug module port (driven only by the RV32I_DEBUG_TB driver; constant 0 otherwise)
  reg         dbg_halt_req = 1'b0, dbg_resume_req = 1'b0, dbg_reg_req = 1'b0, dbg_reg_we = 1'b0;
  reg  [15:0] dbg_reg_no = 16'h0;
  reg  [31:0] dbg_reg_wdata = 32'h0;
`ifdef RV32I_DEBUG_TB
  // declared here because the end-of-run checks use them (the driver is at the end of the file)
  integer dbg_fd, dbg_step_ic;
  integer dbg_collide = 0;
  reg dbg_step_wait = 1'b0;   // a single step was resumed and has not halted yet
`endif
  wire        dbg_halted, dbg_resume_ack, dbg_reg_ack, dbg_reg_err;
  wire [31:0] dbg_reg_rdata;

  reg clk;
  reg rst_n;

  wire        mmio_req, mmio_wr_en, mmio_ready;
  wire [31:0] mmio_addr, mmio_wdata;
  reg  [31:0] mmio_rdata;
  wire        mmio_err;
  wire        halted;
  wire [ 3:0] halt_cause;
  wire [31:0] halt_pc, halt_inst;
  reg         msip, ext_irq;
  reg  [63:0] mtime, mtimecmp;

  rv32i_core #(
      .INIT_HEX      ("none"),
      .DINIT_HEX     ("none"),
      .RAM_ADDR_WIDTH(RAM_ADDR_WIDTH),
      .TRAP_MODE     (TRAP_MODE),
      .EN_M          (EN_M),
      .EN_C          (EN_C),
      .EN_DEBUG      (EN_DEBUG)
  ) u_core (
      .clk         (clk),
      .rst_n       (rst_n),
      .mmio_req    (mmio_req),
      .mmio_wr_en  (mmio_wr_en),
      .mmio_addr   (mmio_addr),
      .mmio_wdata  (mmio_wdata),
      .mmio_rdata  (mmio_rdata),
      .mmio_ready  (mmio_ready),
      .mmio_err    (mmio_err),
      .irq_software(msip),
      .irq_timer   (mtime >= mtimecmp),
      .irq_external(ext_irq),
      .mtime       (mtime),
      .halted      (halted),
      .halt_cause  (halt_cause),
      .halt_pc     (halt_pc),
      .halt_inst   (halt_inst),
      // v2.1 DMA port: unused here (EN_DMA_PORT = 0)
      .s_axi_awid(2'b0), .s_axi_awaddr(32'b0), .s_axi_awlen(8'b0), .s_axi_awsize(3'b0), .s_axi_awburst(2'b0),
      .s_axi_awvalid(1'b0), .s_axi_awready(), .s_axi_wdata(32'b0), .s_axi_wstrb(4'b0), .s_axi_wlast(1'b0),
      .s_axi_wvalid(1'b0), .s_axi_wready(), .s_axi_bid(), .s_axi_bresp(), .s_axi_bvalid(), .s_axi_bready(1'b0),
      .s_axi_arid(2'b0), .s_axi_araddr(32'b0), .s_axi_arlen(8'b0), .s_axi_arsize(3'b0), .s_axi_arburst(2'b0),
      .s_axi_arvalid(1'b0), .s_axi_arready(), .s_axi_rid(), .s_axi_rdata(), .s_axi_rresp(), .s_axi_rlast(),
      .s_axi_rvalid(), .s_axi_rready(1'b0),
      // v2.2 debug module port (the instruction RAM debug port is not used here)
      .dbg_halt_req(dbg_halt_req), .dbg_resume_req(dbg_resume_req), .dbg_halted(dbg_halted),
      .dbg_resume_ack(dbg_resume_ack), .dbg_reg_req(dbg_reg_req), .dbg_reg_we(dbg_reg_we),
      .dbg_reg_no(dbg_reg_no), .dbg_reg_wdata(dbg_reg_wdata), .dbg_reg_ack(dbg_reg_ack),
      .dbg_reg_err(dbg_reg_err), .dbg_reg_rdata(dbg_reg_rdata), .dbg_imem_en(1'b0), .dbg_imem_we(1'b0),
      .dbg_imem_be(4'b0), .dbg_imem_addr({RAM_ADDR_WIDTH{1'b0}}), .dbg_imem_wdata(32'b0), .dbg_imem_rdata()
  );

  initial begin
    clk = 0;
    forever #5 clk = ~clk;
  end

  // ------------------------------------------------------------------ options
  reg [1023:0] hex_file, dhex_file, chk_file;
  integer mmio_wait, mmio_rand, irq_rand, seed, max_cycles;

  initial begin
    rst_n = 0;
    if (!$value$plusargs("hex=%s", hex_file) || !$value$plusargs("chk=%s", chk_file)) begin
      $display("[FAIL] usage: vvp <sim> +hex=<program.hex> +chk=<program.chk> [+dhex=<data.hex>]");
      $finish;
    end
    if (!$value$plusargs("mmio_wait=%d", mmio_wait)) mmio_wait = 0;
    if (!$value$plusargs("mmio_rand=%d", mmio_rand)) mmio_rand = -1;
    if (!$value$plusargs("irq_rand=%d", irq_rand)) irq_rand = 0;
    if (!$value$plusargs("seed=%d", seed)) seed = 1;
    if (!$value$plusargs("max_cycles=%d", max_cycles)) max_cycles = 200000;
    // ram.v's initial block has cleared both arrays at time 0
    #1 $readmemh(hex_file, u_core.u_ram.iram);
    if ($value$plusargs("dhex=%s", dhex_file)) $readmemh(dhex_file, u_core.u_ram.dram);
    #19 rst_n = 1;
  end

  // ------------------------------------------------------------- MMIO model
  localparam TOHOST = 32'h8000_1000;
  localparam CONSOLE = 32'h8000_1004;
  localparam CYCLE = 32'h8000_1008;
  localparam EXT_IRQ = 32'h8000_1010;
  localparam MARK = 32'h8000_1014;
  localparam MSIP = 32'h8001_0000;
  localparam MTIMECMP = 32'h8001_4000;
  localparam MTIME = 32'h8001_BFF8;

  reg [31:0] scratch[0:63];
  reg [31:0] tohost;
  reg        tohost_written;
  integer    wait_cnt, wait_target;
  integer    mmio_reads, mmio_writes, mmio_wait_cycles, mmio_stray, mmio_b2b, mmio_errors;
  integer    cycle_count, irq_raised;
  reg        prev_done;  // an MMIO access completed on the previous edge
  integer    k;
  reg [31:0] irq_draw;

  function integer draw_wait;
    input integer dummy;
    begin
      if (mmio_rand >= 0) draw_wait = $unsigned($random(seed)) % (mmio_rand + 1);
      else draw_wait = mmio_wait;
    end
  endfunction

  wire in_scratch = (mmio_addr[31:8] == 24'h800000);
  wire in_err = (mmio_addr[31:12] == 20'h80002);
  wire known = in_scratch || in_err || mmio_addr == TOHOST || mmio_addr == CONSOLE || mmio_addr == CYCLE ||
               mmio_addr == EXT_IRQ || mmio_addr == MARK || mmio_addr == MSIP || mmio_addr == MTIMECMP || mmio_addr == MTIMECMP + 4 ||
               mmio_addr == MTIME || mmio_addr == MTIME + 4;
  assign mmio_ready = mmio_req && (wait_cnt >= wait_target);
  assign mmio_err = in_err;

  always @(*) begin
    if (in_scratch) mmio_rdata = scratch[mmio_addr[7:2]];
    else if (mmio_addr == CYCLE) mmio_rdata = cycle_count;
    else if (mmio_addr == TOHOST) mmio_rdata = tohost;
    else if (mmio_addr == EXT_IRQ) mmio_rdata = {31'b0, ext_irq};
    else if (mmio_addr == MSIP) mmio_rdata = {31'b0, msip};
    else if (mmio_addr == MTIMECMP) mmio_rdata = mtimecmp[31:0];
    else if (mmio_addr == MTIMECMP + 4) mmio_rdata = mtimecmp[63:32];
    else if (mmio_addr == MTIME) mmio_rdata = mtime[31:0];
    else if (mmio_addr == MTIME + 4) mmio_rdata = mtime[63:32];
    else if (in_err) mmio_rdata = 32'hDEAD_BEEF;  // never written to rd (access fault)
    else mmio_rdata = 32'h0;
  end

  initial begin
    for (k = 0; k < 64; k = k + 1) scratch[k] = 32'h0;
    tohost = 0;
    tohost_written = 0;
    mmio_reads = 0;
    mmio_writes = 0;
    mmio_wait_cycles = 0;
    mmio_stray = 0;
    mmio_b2b = 0;
    mmio_errors = 0;
    irq_raised = 0;
    prev_done = 0;
    wait_cnt = 0;
    msip = 0;
    ext_irq = 0;
    mtime = 0;
    mtimecmp = 64'hFFFF_FFFF_FFFF_FFFF;
    #2 wait_target = draw_wait(0);
  end

  // State seen by the DUT (wait_cnt / wait_target -> mmio_ready, scratch /
  // tohost / CLINT -> mmio_rdata and the interrupt lines) is updated with
  // non-blocking assignments so the core samples this edge's values; the
  // statistics are testbench-only
  always @(posedge clk) begin
    if (rst_n) mtime <= mtime + 64'd1;
    // random external interrupt: raised while low with probability 1/irq_rand per cycle
    if (rst_n && irq_rand > 0 && !ext_irq) begin
      irq_draw = $unsigned($random(seed));
      if (irq_draw % irq_rand == 0) begin
        ext_irq <= 1'b1;
        irq_raised = irq_raised + 1;
      end
    end
    if (rst_n && mmio_req) begin
      // mmio_req still high right after a completion: a new, back-to-back access
      if (prev_done) mmio_b2b = mmio_b2b + 1;
      if (mmio_ready) begin
        if (in_err) mmio_errors = mmio_errors + 1;
        if (mmio_wr_en) begin
          mmio_writes = mmio_writes + 1;
          if (in_scratch) scratch[mmio_addr[7:2]] <= mmio_wdata;
          else if (mmio_addr == TOHOST) begin
            tohost <= mmio_wdata;
            tohost_written <= 1;
          end else if (mmio_addr == CONSOLE) $write("%c", mmio_wdata[7:0]);
          else if (mmio_addr == EXT_IRQ) ext_irq <= mmio_wdata[0];
          else if (mmio_addr == MARK) ;  // printed by the MARK block below the cycle counters
          else if (mmio_addr == MSIP) msip <= mmio_wdata[0];
          else if (mmio_addr == MTIMECMP) mtimecmp[31:0] <= mmio_wdata;
          else if (mmio_addr == MTIMECMP + 4) mtimecmp[63:32] <= mmio_wdata;
          else if (mmio_addr == MTIME) mtime[31:0] <= mmio_wdata;
          else if (mmio_addr == MTIME + 4) mtime[63:32] <= mmio_wdata;
          else if (!in_err) mmio_stray = mmio_stray + 1;
        end else begin
          mmio_reads = mmio_reads + 1;
          if (!known) mmio_stray = mmio_stray + 1;
        end
        wait_cnt <= 0;
        wait_target <= draw_wait(0);
        prev_done = 1;
      end else begin
        wait_cnt <= wait_cnt + 1;
        mmio_wait_cycles = mmio_wait_cycles + 1;
        prev_done = 0;
      end
    end else begin
      wait_cnt <= 0;
      prev_done = 0;
    end
  end

  // ------------------------------------------------- pipeline probes / counters
  wire        branch_resolved = u_core.u_decode.actual_branch_valid;
  wire        branch_mispredict = u_core.u_decode.actual_mispredict;
  wire        id_hazard_stall = u_core.u_hazard.id_hazard_stall;
  wire [31:0] id_inst = u_core.if_id_inst;
  wire        loop_halt = branch_resolved && (id_inst == HALT_INST);

  // The instruction at the commit point, read from instruction RAM (Harvard,
  // never modified at run time); the halt loop is not counted as retired
  wire [31:0] mem_pc = u_core.ex_mem_pc;
  wire [31:0] w0 = u_core.u_ram.iram[mem_pc[RAM_ADDR_WIDTH+1:2]];
  wire [31:0] w1 = u_core.u_ram.iram[mem_pc[RAM_ADDR_WIDTH+1:2] + 1'b1];
  wire [31:0] mem_inst = mem_pc[1] ? {w1[15:0], w0[31:16]} : w0;
  wire        mem_is_loop = (mem_inst == HALT_INST) || (EN_C && mem_inst[15:0] == 16'hA001);
  wire        retire = u_core.retire;
`ifdef PRECISE
  wire        t_intr = u_core.g_csr.u_csr.t_intr;
  wire [ 3:0] t_cause = u_core.g_csr.u_csr.t_cause;
  wire [31:0] t_pc = u_core.g_csr.u_csr.t_pc;
  wire [31:0] t_tval = u_core.g_csr.u_csr.t_tval;
`else
  wire        t_intr = 1'b0;
  wire [ 3:0] t_cause = 4'd0;
  wire [31:0] t_pc = 32'h0;
  wire [31:0] t_tval = 32'h0;
`endif

  integer branch_total, branch_mispredicts, target_mispredicts, stall_violations, instr_count;
  integer traps, interrupts, acct_errors, cause_cycles [3:11];
  reg     done;
  reg     loop_committed;  // the halt loop has reached the commit point
  integer c;
  reg [8:0] pc_vec;

  // Cycle accounting: retire or exactly one stall cause, every cycle
  always @(*) pc_vec = u_core.perf_cause;
  function integer popcount9;
    input [8:0] v;
    integer j;
    begin
      popcount9 = 0;
      for (j = 0; j < 9; j = j + 1) popcount9 = popcount9 + v[j];
    end
  endfunction

  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      cycle_count        <= 0;
      branch_total       <= 0;
      branch_mispredicts <= 0;
      target_mispredicts <= 0;
      stall_violations   <= 0;
      instr_count        <= 0;
      traps              <= 0;
      interrupts         <= 0;
      acct_errors        <= 0;
      done               <= 1'b0;
      loop_committed     <= 1'b0;
      for (c = 3; c <= 11; c = c + 1) cause_cycles[c] <= 0;
    end else begin
      cycle_count <= cycle_count + 1;

      if (branch_resolved && id_hazard_stall) begin
        if (stall_violations == 0)
          $display("[FAIL] t=%0t: branch at PC 0x%h resolved during an ID hazard stall", $time,
                   u_core.u_decode.actual_pc);
        stall_violations <= stall_violations + 1;
      end

      if (retire + popcount9(pc_vec) != 1) begin
        if (acct_errors == 0)
          $display("[FAIL] t=%0t: cycle accounting: retire %0d, causes %b", $time, retire, pc_vec);
        acct_errors <= acct_errors + 1;
      end
      for (c = 3; c <= 11; c = c + 1) if (pc_vec[c-3]) cause_cycles[c] <= cause_cycles[c] + 1;

      if (retire && !mem_is_loop) instr_count <= instr_count + 1;
      if (u_core.trap_taken) begin
        traps <= traps + 1;
        if (t_intr) interrupts <= interrupts + 1;
      end

      if (retire && mem_is_loop) loop_committed <= 1'b1;
      // A halt loop that resolves in ID may still be on a squashed path: an
      // older instruction can trap, or be an MRET, after it (redirect at the
      // commit point). Such a redirect before the loop commits cancels the end
      // of the run, and the run goes on to the real halt loop.
      if (u_core.redirect && !loop_committed && !halted) done <= 1'b0;
      else if (loop_halt || halted) done <= 1'b1;
      else if (!done) begin
        if (branch_resolved) branch_total <= branch_total + 1;
        if (branch_mispredict) branch_mispredicts <= branch_mispredicts + 1;
        // direction predicted right (taken) but the BTB target was wrong: JALR only
        if (branch_mispredict && u_core.if_id_pred_taken && u_core.actual_branch_taken)
          target_mispredicts <= target_mispredicts + 1;
      end
    end
  end

  // MARK write: snapshot of the counters at the completing edge (values before it)
  always @(posedge clk) begin
    if (rst_n && mmio_req && mmio_ready && mmio_wr_en && mmio_addr == MARK)
      $display("MARK %0d cycle=%0d instret=%0d c_icache=%0d c_dcache=%0d c_mmio=%0d c_hazard=%0d c_mispredict=%0d c_div=%0d c_trap=%0d c_wfi=%0d c_other=%0d",
               mmio_wdata, cycle_count, instr_count, cause_cycles[3], cause_cycles[4], cause_cycles[5],
               cause_cycles[6], cause_cycles[7], cause_cycles[8], cause_cycles[9], cause_cycles[10],
               cause_cycles[11]);
  end

  // ------------------------------------------------------------ commit trace
  // +trace=<file>: one line per architectural event, in program order per kind
  // (iss.py writes the same format):
  //   R <pc> <rd> <value>              register write, when it reaches WB
  //   S <pc> <addr> <data> <byte en>   store, when it completes in MEM
  //   X <pc> <mcause> <mtval> <instret> trap entry (precise mode); instret = instructions
  //                                    retired before it (the ISS takes an interrupt there)
  //   N <pc> <value>                   read of a CSR whose value the ISS cannot know
  //                                    (cycle, time, mhpmcounters, mip): the ISS uses it
  // Register writes are logged once per MEM/WB load (MEM/WB holds, and WB
  // repeats its write, while MEM stalls); x0 writes are not logged.
  reg [1023:0] trace_file;
  integer trace_fd;
  reg mem_wb_loaded;  // MEM/WB took a new instruction at the last edge
  wire [11:0] mem_csr_addr = u_core.ex_mem_csr_addr;
  // (minstret, 0xB02 / 0xB82 / 0xC02 / 0xC82, is deterministic)
  wire nondet_csr = ((mem_csr_addr[11:8] == 4'hB || mem_csr_addr[11:8] == 4'hC) && mem_csr_addr[4:0] != 5'd2) ||
                    (mem_csr_addr == 12'h344);
  wire nondet_mmio = u_core.mmio_req && mmio_ready && !mmio_wr_en &&
                     (mmio_addr == CYCLE || mmio_addr == EXT_IRQ || mmio_addr == MTIME || mmio_addr == MTIME + 4);
  wire csr_commit = u_core.ex_mem_valid && u_core.ex_mem_csr && !u_core.ex_mem_exc && !u_core.stall_mem &&
                    !u_core.fault_pending;

  initial begin
    trace_fd = 0;
    if ($value$plusargs("trace=%s", trace_file)) trace_fd = $fopen(trace_file, "w");
  end

  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) mem_wb_loaded <= 1'b0;
    else mem_wb_loaded <= !u_core.stall_mem;
  end

  always @(posedge clk) begin
    if (rst_n && trace_fd != 0) begin
      if (mem_wb_loaded && u_core.wb_reg_write && u_core.wb_rd_addr != 5'd0)
        $fdisplay(trace_fd, "R %h %0d %h", u_core.mem_wb_pc, u_core.wb_rd_addr, u_core.wb_fwd_data);
      if (u_core.ex_mem_write && !u_core.stall_mem && !u_core.fault_pending && !u_core.mem_fault) begin
        if (u_core.mmio_req)
          $fdisplay(trace_fd, "S %h %h %h f", u_core.ex_mem_pc, u_core.mmio_addr, u_core.mmio_wdata);
        else
          $fdisplay(trace_fd, "S %h %h %h %h", u_core.ex_mem_pc, u_core.cache_addr, u_core.cache_wdata,
                    u_core.cache_be);
      end
      if (u_core.trap_taken)
        $fdisplay(trace_fd, "X %h %h %h %0d", t_pc, {t_intr, 27'b0, t_cause}, t_tval,
                  instr_count + (retire && !mem_is_loop));
      if (csr_commit && nondet_csr)
        $fdisplay(trace_fd, "N %h %h", u_core.ex_mem_pc, u_core.csr_rdata);
      if (nondet_mmio)
        $fdisplay(trace_fd, "N %h %h", u_core.ex_mem_pc, mmio_rdata);
    end
  end

  // ------------------------------------------------------------- RVFI dump
  // Built with -DRISCV_FORMAL (tests/rvfi_check.py): +rvfi=<file> writes one
  // line per RVFI record:
  //   order pc_rdata pc_wdata insn trap intr rs1 rs1_rdata rs2 rs2_rdata rd rd_wdata
  //   mem_addr rmask wmask mem_rdata mem_wdata          (hex, except order)
`ifdef RISCV_FORMAL
  reg [1023:0] rvfi_file;
  integer rvfi_fd;
  initial begin
    rvfi_fd = 0;
    if ($value$plusargs("rvfi=%s", rvfi_file)) rvfi_fd = $fopen(rvfi_file, "w");
  end
  always @(posedge clk) begin
    if (rst_n && rvfi_fd != 0 && u_core.rvfi_valid)
      $fdisplay(rvfi_fd, "%0d %h %h %h %0d %0d %0d %h %0d %h %0d %h %h %h %h %h %h", u_core.rvfi_order,
                u_core.rvfi_pc_rdata, u_core.rvfi_pc_wdata, u_core.rvfi_insn, u_core.rvfi_trap,
                u_core.rvfi_intr, u_core.rvfi_rs1_addr, u_core.rvfi_rs1_rdata, u_core.rvfi_rs2_addr,
                u_core.rvfi_rs2_rdata, u_core.rvfi_rd_addr, u_core.rvfi_rd_wdata, u_core.rvfi_mem_addr,
                u_core.rvfi_mem_rmask, u_core.rvfi_mem_wmask, u_core.rvfi_mem_rdata, u_core.rvfi_mem_wdata);
  end
`endif

  // ---------------------------------------------------- interrupt latency log
  // +lat=<file> (precise mode; read by tests/irq_latency.py), one line per event,
  // <cycle> = cycles since reset:
  //   A <cycle> <lines>        an interrupt input rose (lines: 1 software, 2 timer, 4 external)
  //   P <cycle>                an enabled interrupt became takeable (mie bit and mstatus.MIE)
  //   T <cycle> <mcause> <pc> <target>   trap entry at the commit point
  //   F <cycle>                first cycle IF presents the handler's first instruction
  //   H <cycle>                the first instruction after the trap retires (commit point)
  //   M <cycle> <mepc>         MRET commits
  //   R <cycle>                the first instruction after the MRET retires
`ifdef PRECISE
  reg [1023:0] lat_file;
  integer lat_fd;
  reg [2:0] lat_lines_q;
  reg lat_pend_q, lat_want_f, lat_want_h, lat_want_r;
  reg [31:0] lat_target;
  wire [2:0] lat_lines = {ext_irq, mtime >= mtimecmp, msip};
  wire lat_pend = u_core.irq_pend_en_w;
  wire lat_mret = u_core.redirect && !u_core.trap_taken;

  initial begin
    lat_fd = 0;
    if ($value$plusargs("lat=%s", lat_file)) lat_fd = $fopen(lat_file, "w");
  end

  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      lat_lines_q <= 3'b0;
      lat_pend_q  <= 1'b0;
      lat_want_f  <= 1'b0;
      lat_want_h  <= 1'b0;
      lat_want_r  <= 1'b0;
      lat_target  <= 32'h0;
    end else if (lat_fd != 0) begin
      lat_lines_q <= lat_lines;
      lat_pend_q  <= lat_pend;
      if (lat_lines & ~lat_lines_q) $fdisplay(lat_fd, "A %0d %0d", cycle_count, lat_lines & ~lat_lines_q);
      if (lat_pend && !lat_pend_q) $fdisplay(lat_fd, "P %0d", cycle_count);
      if (lat_want_f && u_core.u_fetch.pc_reg == lat_target && u_core.u_fetch.if_ready) begin
        $fdisplay(lat_fd, "F %0d", cycle_count);
        lat_want_f <= 1'b0;
      end
      if (lat_want_h && retire) begin
        $fdisplay(lat_fd, "H %0d", cycle_count);
        lat_want_h <= 1'b0;
      end
      if (lat_want_r && retire) begin
        $fdisplay(lat_fd, "R %0d", cycle_count);
        lat_want_r <= 1'b0;
      end
      if (u_core.trap_taken) begin
        $fdisplay(lat_fd, "T %0d %h %h %h", cycle_count, {t_intr, 27'b0, t_cause}, t_pc, u_core.redirect_pc);
        lat_target <= u_core.redirect_pc;
        lat_want_f <= 1'b1;
        lat_want_h <= 1'b1;
        lat_want_r <= 1'b0;
      end else if (lat_mret) begin
        $fdisplay(lat_fd, "M %0d %h", cycle_count, u_core.redirect_pc);
        lat_want_r <= 1'b1;
      end
    end
  end
`endif

  // ------------------------------------------------------------------ checks
  integer errors, checks, fd, n, kind, idx;
  reg [31:0] value, actual;
  reg halt_checked;

  initial begin
    errors = 0;
    checks = 0;
    halt_checked = 0;
    @(posedge rst_n);

    // the run ends DRAIN_CYCLES + 1 edges after `done` rises, if it stays set
    // (it falls again when the halt loop turns out to be on a squashed path)
    n = 0;
    while (n <= DRAIN_CYCLES && cycle_count < max_cycles) begin
      @(posedge clk);
      n = done ? n + 1 : 0;
    end
    if (!done) begin
      $display("[FAIL] timeout: no halt after %0d cycles (PC 0x%h)", max_cycles, u_core.imem_addr);
      errors = errors + 1;
      repeat (DRAIN_CYCLES) @(posedge clk);
    end

    fd = $fopen(chk_file, "r");
    if (fd == 0) begin
      $display("[FAIL] cannot open %0s", chk_file);
      $finish;
    end
    n = $fscanf(fd, "%d %d %h\n", kind, idx, value);
    while (n == 3) begin
      checks = checks + 1;
      case (kind)
        0: begin
          actual = (idx == 0) ? 32'h0 : u_core.u_regfile.registers[idx];
          if (actual !== value) begin
            $display("[FAIL] x%0d: expected 0x%h, got 0x%h", idx, value, actual);
            errors = errors + 1;
          end
        end
        1: begin
          actual = u_core.u_ram.dram[idx];
          if (actual !== value) begin
            $display("[FAIL] RAM[0x%h]: expected 0x%h, got 0x%h", idx * 4, value, actual);
            errors = errors + 1;
          end
        end
        2: begin
          if (branch_total != value) begin
            $display("[FAIL] branch resolutions: expected %0d, got %0d", value, branch_total);
            errors = errors + 1;
          end
        end
        3: begin
          halt_checked = 1;
          if (!halted || halt_cause != value[3:0]) begin
            $display("[FAIL] halt: expected cause %0d, got %s cause %0d (PC 0x%h, inst 0x%h)", value,
                     halted ? "halted" : "not halted", halt_cause, halt_pc, halt_inst);
            errors = errors + 1;
          end
        end
        4: begin
          if (!tohost_written || tohost !== value) begin
            // (two displays: a string ternary would pad "" to the longer width)
            if (tohost_written)
              $display("[FAIL] TOHOST: expected 0x%h, got 0x%h", value, tohost);
            else
              $display("[FAIL] TOHOST: expected 0x%h, nothing written", value);
            errors = errors + 1;
          end
        end
        5: begin
          actual = scratch[idx];
          if (actual !== value) begin
            $display("[FAIL] MMIO[0x%h]: expected 0x%h, got 0x%h", idx * 4, value, actual);
            errors = errors + 1;
          end
        end
        6: begin
          if (traps != value) begin
            $display("[FAIL] traps: expected %0d, got %0d", value, traps);
            errors = errors + 1;
          end
        end
        7: begin
          if (interrupts != value) begin
            $display("[FAIL] interrupts: expected %0d, got %0d", value, interrupts);
            errors = errors + 1;
          end
        end
        8: ;  // the run itself (no state check: lockstep compares the trace)
        default: begin
          $display("[FAIL] bad check kind %0d in %0s", kind, chk_file);
          errors = errors + 1;
        end
      endcase
      n = $fscanf(fd, "%d %d %h\n", kind, idx, value);
    end
    $fclose(fd);
    if (trace_fd != 0) $fclose(trace_fd);

    if (checks == 0) begin
      $display("[FAIL] no checks read from %0s", chk_file);
      errors = errors + 1;
    end
    if (stall_violations != 0) errors = errors + 1;
    if (acct_errors != 0) errors = errors + 1;
    if (halted && !halt_checked) begin
      $display("[FAIL] unexpected halt: cause %0d at PC 0x%h (inst 0x%h)", halt_cause, halt_pc, halt_inst);
      errors = errors + 1;
    end
    if (mmio_stray != 0) begin
      $display("[FAIL] %0d MMIO accesses outside the map", mmio_stray);
      errors = errors + 1;
    end
`ifdef RV32I_DEBUG_TB
    // a single step retires at most one instruction; if the run ended while a step was still waiting
    // for its halt and more than one instruction retired since, the step did not stop
    if (dbg_step_wait && instr_count - dbg_step_ic > 1) begin
      $display("[FAIL] debug: single step did not halt (%0d instructions retired since the step)",
               instr_count - dbg_step_ic);
      errors = errors + 1;
    end
    if (dbg_fd != 0) begin $fwrite(dbg_fd, "C %0d\n", dbg_collide); $fflush(dbg_fd); end
`endif

    // Machine-readable summary (parsed by run_tests.py)
    $display("STATS cycles=%0d instret=%0d branches=%0d mispredicts=%0d target_mispredicts=%0d halted=%0d cause=%0d halt_pc=0x%h tohost=0x%h mmio_reads=%0d mmio_writes=%0d mmio_wait_cycles=%0d mmio_b2b=%0d checks=%0d traps=%0d interrupts=%0d irq_raised=%0d mmio_errors=%0d c_icache=%0d c_dcache=%0d c_mmio=%0d c_hazard=%0d c_mispredict=%0d c_div=%0d c_trap=%0d c_wfi=%0d c_other=%0d",
             cycle_count, instr_count, branch_total, branch_mispredicts, target_mispredicts, halted, halt_cause, halt_pc,
             tohost, mmio_reads, mmio_writes, mmio_wait_cycles, mmio_b2b, checks, traps, interrupts, irq_raised,
             mmio_errors, cause_cycles[3], cause_cycles[4], cause_cycles[5], cause_cycles[6], cause_cycles[7],
             cause_cycles[8], cause_cycles[9], cause_cycles[10], cause_cycles[11]);
    if (errors == 0) $display("RESULT: PASS");
    else $display("RESULT: FAIL (%0d errors)", errors);
    $finish;
  end


`ifdef RV32I_DEBUG_TB
  // ------------------------------------------------------------------ debug-mode lockstep driver
  // (rv_debug Phase 4, tests in rv_debug/tests/debug_lockstep.py). At random cycles: haltreq, wait for
  // the hart to halt, read dpc, dcsr and x1..x31 through the debug register port and log them with the
  // number of retired instructions; then 0..3 single steps (each logged the same way); then resume.
  //   +dbg_log=<file>  +dbg_gap=<mean cycles between halts, default 300>  +dbg_seed=<n>
  //   D <instret> <dpc> <cause> <x1> ... <x31>   one line per halt or step
  integer dbg_gap, dbg_seed, dbg_k, dbg_n, dbg_i, dbg_t, dbg_halts, dbg_steps, dbg_irqsync;
  // cycles in which a halt / step tag and an enabled interrupt compete for the same instruction in ID
  always @(posedge clk)
    if (u_core.u_decode.d_req && u_core.u_decode.irq_pend_en && !u_core.u_decode.csr_in_flight)
      dbg_collide = dbg_collide + 1;
  reg [31:0] dbg_v, dbg_dpc, dbg_dcsr;
  reg [1023:0] dbg_file;
  reg dbg_e;

  task dbg_access(input we, input [15:0] no, input [31:0] wv, output [31:0] v, output e);
    begin
      @(negedge clk);
      dbg_reg_req = 1'b1; dbg_reg_we = we; dbg_reg_no = no; dbg_reg_wdata = wv;
      @(negedge clk);
      dbg_reg_req = 1'b0;
      while (!dbg_reg_ack) @(negedge clk);
      v = dbg_reg_rdata; e = dbg_reg_err;
      if (e) begin
        $display("[FAIL] debug: register 0x%h access error", no);
        errors = errors + 1;
      end
    end
  endtask

  task dbg_wait_halt;
    begin
      dbg_t = 0;
      while (!dbg_halted && dbg_t < 100000) begin @(negedge clk); dbg_t = dbg_t + 1; end
      if (!dbg_halted) begin
        $display("[FAIL] debug: the hart did not halt within 100000 cycles (PC 0x%h)", u_core.imem_addr);
        errors = errors + 1;
      end
    end
  endtask

  reg [31:0] dbg_mc0, dbg_mc1;
  task dbg_dump;
    begin
      dbg_access(1'b0, 16'h0B00, 32'h0, dbg_mc0, dbg_e);                 // mcycle (dcsr.stopcount = 1)
      dbg_access(1'b0, 16'h07B1, 32'h0, dbg_dpc, dbg_e);
      dbg_access(1'b0, 16'h07B0, 32'h0, dbg_dcsr, dbg_e);
      $fwrite(dbg_fd, "D %0d %h %0d", instr_count, dbg_dpc, dbg_dcsr[8:6]);
      for (dbg_i = 1; dbg_i < 32; dbg_i = dbg_i + 1) begin
        dbg_access(1'b0, 16'h1000 + dbg_i[15:0], 32'h0, dbg_v, dbg_e);
        $fwrite(dbg_fd, " %h", dbg_v);
      end
      $fwrite(dbg_fd, "\n");
      dbg_access(1'b0, 16'h0B00, 32'h0, dbg_mc1, dbg_e);
      if (dbg_mc1 != dbg_mc0) begin
        $display("[FAIL] debug: mcycle counted in debug mode (0x%h -> 0x%h)", dbg_mc0, dbg_mc1);
        errors = errors + 1;
      end
    end
  endtask

  task dbg_resume;
    begin
      @(negedge clk); dbg_resume_req = 1'b1;
      @(negedge clk); dbg_resume_req = 1'b0;
    end
  endtask

  initial begin
    dbg_halts = 0; dbg_steps = 0;
    if (!$value$plusargs("dbg_gap=%d", dbg_gap)) dbg_gap = 300;
    if (!$value$plusargs("dbg_seed=%d", dbg_seed)) dbg_seed = 1;
    // +dbg_irqsync=1: half of the halt requests are raised in the cycle an enabled interrupt becomes
    // pending, so the halt tag and the interrupt tag compete for the same instruction (debug must win)
    if (!$value$plusargs("dbg_irqsync=%d", dbg_irqsync)) dbg_irqsync = 0;
    dbg_fd = 0;
    if ($value$plusargs("dbg_log=%s", dbg_file)) dbg_fd = $fopen(dbg_file, "w");
    @(posedge rst_n);
    if (dbg_fd != 0) forever begin
      dbg_n = 1 + ({$random(dbg_seed)} % (2 * dbg_gap));
      repeat (dbg_n) @(negedge clk);
      if (dbg_irqsync != 0 && ({$random(dbg_seed)} % 2) == 0) begin
        dbg_t = 0;   // wait (bounded) for a rising edge of the enabled-pending interrupt
        while (u_core.irq_pend_en_w && dbg_t < 20000) begin @(negedge clk); dbg_t = dbg_t + 1; end
        while (!u_core.irq_pend_en_w && dbg_t < 20000) begin @(negedge clk); dbg_t = dbg_t + 1; end
      end
      dbg_halt_req = 1'b1;
      dbg_wait_halt;
      dbg_halt_req = 1'b0;
      dbg_halts = dbg_halts + 1;
      dbg_dump;
      dbg_k = {$random(dbg_seed)} % 4;
      repeat (dbg_k) begin
        dbg_access(1'b1, 16'h07B0, 32'h0000_0004, dbg_v, dbg_e);     // dcsr.step = 1
        dbg_step_ic = instr_count; dbg_step_wait = 1'b1;
        dbg_resume;
        dbg_wait_halt;
        dbg_step_wait = 1'b0;
        dbg_steps = dbg_steps + 1;
        dbg_dump;
      end
      dbg_access(1'b1, 16'h07B0, 32'h0000_0000, dbg_v, dbg_e);       // dcsr.step = 0
      dbg_resume;
      while (dbg_halted) @(negedge clk);
    end
  end
`endif

endmodule
