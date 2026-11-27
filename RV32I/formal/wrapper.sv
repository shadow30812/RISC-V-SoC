// riscv-formal harness for the RV32I v2.0 core (formal/run_formal.py).
//
// The core is built with RISCV_FORMAL (RVFI port) and RV32I_FORMAL_EXTMEM
// (no caches, no RAM: the pipeline's instruction and data ports come out of
// rv32i_core). Every input the core receives from the outside world is a
// free variable chosen by the solver in every cycle: instruction words and
// I-port hits, data words and D-port hits, MMIO data and ready, the three
// interrupt lines and mtime. The checks therefore cover every instruction
// stream, every memory timing and every interrupt pattern up to the proof
// depth.
//
// Abstraction: the branch predictor has 2^RV32I_FORMAL_BP_BITS entries
// (run_formal.py --bp-bits, default 2: 4 entries) instead of 256. The
// predictor only affects which path is fetched, never what retires: decode
// checks every prediction, and the BTB-tag invariant (index + tag = every PC
// bit above the alignment, docs/v2_findings.md F5) holds for any index width,
// since the tag widens as the index narrows. A small table makes aliasing
// between branches far more likely, which is the case worth checking; 256
// entries of 32-bit targets and tags made the branch checks time out (> 1 h
// each at depth 20).
//
// Assumptions (the environment the core is specified for):
//   * no MMIO bus errors (mmio_err = 0): the bus-error path reports a trap
//     that riscv-formal's checks only accept with RISCV_FORMAL_MEM_FAULT,
//     which needs extra RVFI fields; it is covered by simulation
//     (tests/programs/v2_bus_error.s and tests/rvfi_check.py);
//   * MMIO stores are word stores: the MMIO port has no byte strobes (a
//     documented v1.0 restriction, reported by a simulation assertion);
//   * with RV32I_FAIRNESS (liveness only), the intent: no port waits more than
//     3 cycles and no WFI waits more than 3 cycles (an interrupt arrives).
//     As encoded by default (published): no wait at all after the first
//     cycles, which is stronger. With RV32I_FAIRNESS_RUNS (run_formal.py
//     --fair-runs): no run of more than 3 cycles in which any wait holds
//     (rv_debug/docs/findings.md D14).
//
// v2.2, RV32I_FORMAL_DEBUG (run_formal.py --debug): the core is built with EN_DEBUG = 1 and the debug
// module's side of the hart interface is free too. In every cycle the solver may request a halt; while the
// hart is halted it may write dcsr (step, ebreakm), tselect, tdata1 and tdata2 (so single steps, EBREAK
// into debug mode and execute / load / store triggers with either action all happen), read any register,
// and resume. Excluded, because the debugger changes architectural state there and riscv-formal would
// rightly report it: writes to GPRs, dpc and the machine CSRs. Assumptions on the debug side: a register
// request only while halted and none outstanding; a resume only while halted with no request outstanding;
// with RV32I_FAIRNESS also no halt lasting more than 3 cycles (the debugger resumes; encoded as above, D14).
module rvfi_wrapper (
    input clock,
    input reset,
    `RVFI_OUTPUTS
);
  // Instruction memory: arbitrary but fixed. The solver chooses all of its
  // 2^IMEM_BITS words once (anyconst); a fetch reads the word at address
  // bits [IMEM_BITS+1:2], so PCs further apart alias onto the same words
  // (jumps anywhere are allowed). The core relies on a fixed instruction
  // memory: in this system the instruction RAM is loaded at reset and never
  // written (no Zifencei, and the DMA of Project 5 writes only data RAM), and
  // the branch predictor's correctness argument needs it (an entry that hits
  // belongs to the instruction that trained it, docs/v2_findings.md F5 / F6).
  // With an unconstrained instruction port the solver could change the word at
  // an address between two fetches, which no real program can do.
  localparam IMEM_BITS = `RV32I_FORMAL_IMEM_BITS;
  (* anyconst *) reg [32*(1<<IMEM_BITS)-1:0] imem_rom;
  (* keep *) wire [IMEM_BITS-1:0] imem_index;
  (* keep *) wire [31:0] imem_data = imem_rom[imem_index*32 +: 32];
  (* keep *) `rvformal_rand_reg        imem_hit;
  (* keep *) `rvformal_rand_reg [31:0] dmem_rdata;
  (* keep *) `rvformal_rand_reg        dmem_hit;
  (* keep *) `rvformal_rand_reg [31:0] mmio_rdata;
  (* keep *) `rvformal_rand_reg        mmio_ready;
  (* keep *) `rvformal_rand_reg        irq_software;
  (* keep *) `rvformal_rand_reg        irq_timer;
  (* keep *) `rvformal_rand_reg        irq_external;
  (* keep *) `rvformal_rand_reg [63:0] mtime;

  (* keep *) wire [31:0] imem_addr, dmem_addr, dmem_wdata, mmio_addr, mmio_wdata, halt_pc, halt_inst;
  assign imem_index = imem_addr[IMEM_BITS+1:2];
  (* keep *) wire [ 3:0] dmem_be, halt_cause;
  (* keep *) wire [ 2:0] mem_funct3;
  (* keep *) wire        dmem_req, dmem_wr_en, mmio_req, mmio_wr_en, halted, wfi_stall;

`ifdef RV32I_FORMAL_DEBUG
  localparam EN_DEBUG = 1;
  (* keep *) `rvformal_rand_reg        dbg_halt_req;
  (* keep *) `rvformal_rand_reg        dbg_resume_req;
  (* keep *) `rvformal_rand_reg        dbg_reg_req;
  (* keep *) `rvformal_rand_reg        dbg_reg_we;
  (* keep *) `rvformal_rand_reg [15:0] dbg_reg_no;
  (* keep *) `rvformal_rand_reg [31:0] dbg_reg_wdata;
`else
  localparam EN_DEBUG = 0;
  wire        dbg_halt_req = 1'b0, dbg_resume_req = 1'b0, dbg_reg_req = 1'b0, dbg_reg_we = 1'b0;
  wire [15:0] dbg_reg_no = 16'h0;
  wire [31:0] dbg_reg_wdata = 32'h0;
`endif
  (* keep *) wire        dbg_halted, dbg_resume_ack, dbg_reg_ack, dbg_reg_err;
  (* keep *) wire [31:0] dbg_reg_rdata;

  rv32i_core #(
      .INIT_HEX      ("none"),
      .DINIT_HEX     ("none"),
      .TRAP_MODE     ("precise"),
      .EN_M          (`RV32I_EN_M),
      .EN_C          (`RV32I_EN_C),
      .EN_PERF       (0),
      .BP_ADDR_WIDTH (`RV32I_FORMAL_BP_BITS),
      .EN_DEBUG      (EN_DEBUG)
  ) uut (
      .clk           (clock),
      .rst_n         (!reset),
      .mmio_req      (mmio_req),
      .mmio_wr_en    (mmio_wr_en),
      .mmio_addr     (mmio_addr),
      .mmio_wdata    (mmio_wdata),
      .mmio_rdata    (mmio_rdata),
      .mmio_ready    (mmio_ready),
      .mmio_err      (1'b0),
      .irq_software  (irq_software),
      .irq_timer     (irq_timer),
      .irq_external  (irq_external),
      .mtime         (mtime),
      .halted        (halted),
      .halt_cause    (halt_cause),
      .halt_pc       (halt_pc),
      .halt_inst     (halt_inst),
      // v2.1 DMA port: unused here (EN_DMA_PORT = 0)
      .s_axi_awid(2'b0), .s_axi_awaddr(32'b0), .s_axi_awlen(8'b0), .s_axi_awsize(3'b0), .s_axi_awburst(2'b0),
      .s_axi_awvalid(1'b0), .s_axi_awready(), .s_axi_wdata(32'b0), .s_axi_wstrb(4'b0), .s_axi_wlast(1'b0),
      .s_axi_wvalid(1'b0), .s_axi_wready(), .s_axi_bid(), .s_axi_bresp(), .s_axi_bvalid(), .s_axi_bready(1'b0),
      .s_axi_arid(2'b0), .s_axi_araddr(32'b0), .s_axi_arlen(8'b0), .s_axi_arsize(3'b0), .s_axi_arburst(2'b0),
      .s_axi_arvalid(1'b0), .s_axi_arready(), .s_axi_rid(), .s_axi_rdata(), .s_axi_rresp(), .s_axi_rlast(),
      .s_axi_rvalid(), .s_axi_rready(1'b0),
      // v2.2 debug module port (free with RV32I_FORMAL_DEBUG, constant 0 otherwise); no RAM here, so no
      // instruction RAM debug port
      .dbg_halt_req(dbg_halt_req), .dbg_resume_req(dbg_resume_req), .dbg_halted(dbg_halted),
      .dbg_resume_ack(dbg_resume_ack), .dbg_reg_req(dbg_reg_req), .dbg_reg_we(dbg_reg_we),
      .dbg_reg_no(dbg_reg_no), .dbg_reg_wdata(dbg_reg_wdata), .dbg_reg_ack(dbg_reg_ack),
      .dbg_reg_err(dbg_reg_err), .dbg_reg_rdata(dbg_reg_rdata), .dbg_imem_en(1'b0), .dbg_imem_we(1'b0),
      .dbg_imem_be(4'b0), .dbg_imem_addr('0), .dbg_imem_wdata(32'b0), .dbg_imem_rdata(),
      .ext_imem_addr (imem_addr),
      .ext_imem_data (imem_data),
      .ext_imem_hit  (imem_hit),
      .ext_dmem_req  (dmem_req),
      .ext_dmem_wr_en(dmem_wr_en),
      .ext_dmem_addr (dmem_addr),
      .ext_dmem_wdata(dmem_wdata),
      .ext_dmem_be   (dmem_be),
      .ext_dmem_rdata(dmem_rdata),
      .ext_dmem_hit  (dmem_hit),
      .ext_mem_funct3(mem_funct3),
      .ext_wfi_stall (wfi_stall),
      `RVFI_CONN
  );

  always @* begin
    if (!reset && mmio_req && mmio_wr_en) assume (mem_funct3[1:0] == 2'b10);
  end

`ifdef RV32I_FORMAL_DEBUG
  // the debug module's protocol (rv_debug/docs/spec.md 9.2)
  reg dbg_pend = 0;
  always @(posedge clock) begin
    if (reset) dbg_pend <= 1'b0;
    else if (dbg_reg_req) dbg_pend <= 1'b1;
    else if (dbg_reg_ack) dbg_pend <= 1'b0;
  end
  wire dbg_wr_ok = dbg_reg_no == 16'h07B0 || dbg_reg_no == 16'h07A0 || dbg_reg_no == 16'h07A1 ||
                   dbg_reg_no == 16'h07A2;
  always @* begin
    if (reset || !dbg_halted || dbg_pend) assume (!dbg_reg_req);
    if (dbg_reg_we) assume (dbg_wr_ok);
    if (reset || !dbg_halted || dbg_pend || dbg_reg_req) assume (!dbg_resume_req);
  end
  // not vacuous: the cover check must reach a halt, a register read while halted, and a resume
  always @* if (!reset) begin
    cover (dbg_halted);
    cover (dbg_reg_ack);
    cover (dbg_resume_ack);
  end
`ifdef RV32I_FAIRNESS
`ifndef RV32I_FAIRNESS_RUNS   // (with RV32I_FAIRNESS_RUNS a halt counts as a stall in the counter below)
  // (as published: h_wait[2] is dbg_halted three cycles ago, so this forbids any halt after the first cycles,
  // not only long ones; rv_debug/docs/findings.md D14)
  reg [2:0] h_wait = 0;
  always @(posedge clock) begin
    h_wait <= {h_wait[1:0], dbg_halted};
    assume (!h_wait[2]);
  end
`endif
`endif
`endif

`ifdef RV32I_FAIRNESS
  reg [2:0] i_wait = 0, d_wait = 0, m_wait = 0, w_wait = 0;
`ifdef RV32I_FAIRNESS_RUNS
  // one run of stalled cycles, reset by a cycle in which nothing waits: the core is never stalled by its
  // environment (a port, WFI, or a debug halt) for more than 3 cycles in a row. One counter for all of them,
  // because separate counters per kind can be defeated: the solver alternates 2-cycle fetch misses with 2-cycle
  // WFI stalls and times each interrupt pulse into a fetch miss, so no counter reaches 3 and WFI never wakes
  // (rv_debug/docs/findings.md D14)
  reg [2:0] s_wait = 0;
  wire env_stall = !imem_hit || (dmem_req && !dmem_hit) || (mmio_req && !mmio_ready) || wfi_stall || dbg_halted;
  always @(posedge clock) begin
    s_wait <= env_stall ? {s_wait[1:0], 1'b1} : 3'b000;
    assume (!s_wait[2]);
  end
`ifdef RV32I_FAIRNESS_IRQ_HOLD
  // an interrupt line, once raised, stays raised for at least 4 cycles (in the SoC the sources are levels held
  // until software clears them). Without it the solver raises each interrupt for exactly the one cycle in which
  // the WFI cannot leave ID (a fetch miss, or the second half of a fetch across a word boundary), so the wake
  // is never seen (rv_debug/docs/findings.md D14, RV32I docs/v2_findings.md F10)
  reg [2:0] irq_prev = 0;
  reg [1:0] h_sw = 0, h_ti = 0, h_ex = 0;
  always @(posedge clock) begin
    irq_prev <= {irq_software, irq_timer, irq_external};
    h_sw <= (irq_software && !irq_prev[2]) ? 2'd3 : (h_sw != 0 ? h_sw - 2'd1 : 2'd0);
    h_ti <= (irq_timer    && !irq_prev[1]) ? 2'd3 : (h_ti != 0 ? h_ti - 2'd1 : 2'd0);
    h_ex <= (irq_external && !irq_prev[0]) ? 2'd3 : (h_ex != 0 ? h_ex - 2'd1 : 2'd0);
    if (h_sw != 0) assume (irq_software);
    if (h_ti != 0) assume (irq_timer);
    if (h_ex != 0) assume (irq_external);
  end
`endif
`else
  // (as published in v2.1: x_wait[2] is the condition three cycles ago, so this forbids every wait after the
  // first cycles rather than waits longer than 3 cycles; rv_debug/docs/findings.md D14)
  always @(posedge clock) begin
    i_wait <= {i_wait[1:0], !imem_hit};
    d_wait <= {d_wait[1:0], dmem_req && !dmem_hit};
    m_wait <= {m_wait[1:0], mmio_req && !mmio_ready};
    w_wait <= {w_wait[1:0], wfi_stall};
    assume (!i_wait[2] && !d_wait[2] && !m_wait[2] && !w_wait[2]);
  end
`endif
`endif
endmodule
