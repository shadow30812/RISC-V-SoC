`timescale 1ns / 1ps

/*
 * RV32I Core: 5-stage pipeline, hazard unit, L1 I/D caches and main memory,
 * with the MEM-stage MMIO handshake brought out as ports. Every peripheral
 * lives outside: the legacy SPI system (system.v) and the SoC's MMIO-to-AXI4-Lite
 * bridge both attach here.
 *
 * Configuration (v2.0; the defaults are the v1.1 core, bit for bit):
 *   TRAP_MODE  "halt"     v1.1 execution environment: ECALL / EBREAK / illegal
 *                         instruction / misaligned jump target stop the hart
 *              "precise"  machine-mode traps: Zicsr, Zicntr, mhpmcounters,
 *                         MRET, WFI, three interrupt inputs, precise exceptions
 *                         (misaligned load / store and MMIO bus errors included);
 *                         docs/trap_design.md
 *   EN_M       1: M extension (MUL/MULH/MULHSU/MULHU timed like a load, an
 *                 iterative divider in EX)
 *   EN_C       1: C extension (16-bit instructions expanded in fetch)
 *   EN_PERF    1: hardware performance counters mhpmcounter3..11 (precise mode)
 *
 * v2.1 (rv_fft_soc Project 5; defaults leave the v2.0 core unchanged):
 *   EN_DMA_PORT    1: the data RAM's second BRAM port as an AXI4 slave
 *                  (axi4_ram_port.v, s_axi_* ports; with 0 they are ignored and
 *                  the slave answers nothing)
 *   DMA_COHERENCY  "snoop"    every DMA write invalidates the D-cache's copy of
 *                             that word in the same cycle (default)
 *                  "software" FENCE i,r invalidates the whole D-cache when it
 *                             reaches MEM; firmware runs it after a DMA write
 *                  "none"     neither: stale reads are possible (negative tests only)
 *
 * MMIO port contract (unchanged from v1.0; see memory.v):
 *   mmio_req    combinational level, high for every cycle a load/store with
 *               address bit 31 set sits in MEM (it stays high for the whole stall,
 *               and across back-to-back MMIO instructions)
 *   mmio_wr_en  store (1) or load (0); valid while mmio_req is high
 *   mmio_addr   byte address (ex_mem_alu_result)
 *   mmio_wdata  store data
 *   mmio_rdata  load data, muxed combinationally into the MEM/WB register: it must
 *               be valid in the cycle mmio_ready is high
 *   mmio_ready  completes the access; while it is low the pipeline stalls
 *   mmio_err    (v2.0) with mmio_ready: the access failed; in precise mode it
 *               raises a load / store access fault, otherwise it is ignored
 *
 * MMIO is word-only (no byte strobes): byte and halfword accesses to it are
 * reported by a simulation assertion in memory.v.
 *
 * Halt (halt mode only, see decode.v): ECALL, EBREAK, an illegal encoding or
 * a jump to a misaligned target stops the hart. `halted` rises once that
 * instruction reaches WB (every older instruction has completed) and stays
 * high until reset; halt_cause / halt_pc / halt_inst describe it. In precise
 * mode `halted` stays low: those events trap.
 */

// I-cache geometry defaults; tests/icache_study.py overrides them with -D
`ifndef RV32I_ICACHE_ADDR_BITS
`define RV32I_ICACHE_ADDR_BITS 6
`endif
`ifndef RV32I_ICACHE_LINE_WORDS
`define RV32I_ICACHE_LINE_WORDS 1
`endif

module rv32i_core #(
    parameter INIT_HEX       = "imem.hex",  // program image (relative to the run directory)
    parameter DINIT_HEX      = "none",      // data RAM image, or "none"
    parameter RAM_ADDR_WIDTH = 12,          // word address bits of each RAM (12 = 16 KB, 4 RAMB36)
    parameter TRAP_MODE      = "halt",      // "halt" (v1.1) or "precise"
    parameter EN_M           = 0,
    parameter EN_C           = 0,
    parameter EN_PERF        = 1,
    parameter BP_ADDR_WIDTH  = 8,           // branch predictor: 2^n BHT/BTB entries (8: 256; formal/wrapper.sv uses fewer)
    parameter ICACHE_ADDR_BITS  = `RV32I_ICACHE_ADDR_BITS,   // I-cache capacity 2^n words (default 6: 256 B)
    parameter ICACHE_LINE_WORDS = `RV32I_ICACHE_LINE_WORDS,  // I-cache words per line (default 1)
    parameter EN_DMA_PORT    = 0,           // v2.1: AXI4 slave on the data RAM's DMA port
    parameter DMA_COHERENCY  = "snoop"      // v2.1: "snoop", "software" or "none"
) (
    // Control Signals
    input wire clk,
    input wire rst_n,

    // MMIO Port (addresses >= 0x8000_0000)
    output wire        mmio_req,
    output wire        mmio_wr_en,
    output wire [31:0] mmio_addr,
    output wire [31:0] mmio_wdata,
    input  wire [31:0] mmio_rdata,
    input  wire        mmio_ready,
    input  wire        mmio_err,

    // Interrupts (level-sensitive) and the platform timer (precise mode)
    input  wire        irq_software,
    input  wire        irq_timer,
    input  wire        irq_external,
    input  wire [63:0] mtime,

    // Halt status
    output reg         halted,
    output wire [ 3:0] halt_cause,
    output wire [31:0] halt_pc,
    output wire [31:0] halt_inst,

    // v2.1 DMA port: AXI4 slave on the data RAM (EN_DMA_PORT), 32-bit, ID width 2
    input  wire [ 1:0] s_axi_awid,
    input  wire [31:0] s_axi_awaddr,
    input  wire [ 7:0] s_axi_awlen,
    input  wire [ 2:0] s_axi_awsize,
    input  wire [ 1:0] s_axi_awburst,
    input  wire        s_axi_awvalid,
    output wire        s_axi_awready,
    input  wire [31:0] s_axi_wdata,
    input  wire [ 3:0] s_axi_wstrb,
    input  wire        s_axi_wlast,
    input  wire        s_axi_wvalid,
    output wire        s_axi_wready,
    output wire [ 1:0] s_axi_bid,
    output wire [ 1:0] s_axi_bresp,
    output wire        s_axi_bvalid,
    input  wire        s_axi_bready,
    input  wire [ 1:0] s_axi_arid,
    input  wire [31:0] s_axi_araddr,
    input  wire [ 7:0] s_axi_arlen,
    input  wire [ 2:0] s_axi_arsize,
    input  wire [ 1:0] s_axi_arburst,
    input  wire        s_axi_arvalid,
    output wire        s_axi_arready,
    output wire [ 1:0] s_axi_rid,
    output wire [31:0] s_axi_rdata,
    output wire [ 1:0] s_axi_rresp,
    output wire        s_axi_rlast,
    output wire        s_axi_rvalid,
    input  wire        s_axi_rready
`ifdef RV32I_FORMAL_EXTMEM
    ,
    // Formal builds (formal/): the pipeline's own instruction and data ports,
    // without the caches and the RAM, driven by the proof harness
    output wire [31:0] ext_imem_addr,
    input  wire [31:0] ext_imem_data,
    input  wire        ext_imem_hit,
    output wire        ext_dmem_req,
    output wire        ext_dmem_wr_en,
    output wire [31:0] ext_dmem_addr,
    output wire [31:0] ext_dmem_wdata,
    output wire [ 3:0] ext_dmem_be,
    input  wire [31:0] ext_dmem_rdata,
    input  wire        ext_dmem_hit,
    // observed by the harness's assumptions (formal/wrapper.sv)
    output wire [ 2:0] ext_mem_funct3,   // access size of the instruction in MEM
    output wire        ext_wfi_stall     // WFI waiting in ID
`endif
`ifdef RISCV_FORMAL
    ,
    // RISC-V Formal Interface (one retirement channel); see the RVFI block below
    output reg         rvfi_valid,
    output reg  [63:0] rvfi_order,
    output reg  [31:0] rvfi_insn,
    output reg         rvfi_trap,
    output wire        rvfi_halt,
    output reg         rvfi_intr,
    output wire [ 1:0] rvfi_mode,
    output wire [ 1:0] rvfi_ixl,
    output reg  [ 4:0] rvfi_rs1_addr,
    output reg  [ 4:0] rvfi_rs2_addr,
    output reg  [31:0] rvfi_rs1_rdata,
    output reg  [31:0] rvfi_rs2_rdata,
    output wire [ 4:0] rvfi_rd_addr,
    output wire [31:0] rvfi_rd_wdata,
    output reg  [31:0] rvfi_pc_rdata,
    output reg  [31:0] rvfi_pc_wdata,
    output reg  [31:0] rvfi_mem_addr,
    output reg  [ 3:0] rvfi_mem_rmask,
    output reg  [ 3:0] rvfi_mem_wmask,
    output reg  [31:0] rvfi_mem_rdata,
    output reg  [31:0] rvfi_mem_wdata
`endif
);
  localparam PRECISE = (TRAP_MODE == "precise") ? 1 : 0;

  // Main Memory and Cache Interconnect Wires
  wire [31:0] imem_addr, imem_data;
  wire icache_hit, stall_icache;
  wire icache_mem_req, icache_mem_ready;
  wire [RAM_ADDR_WIDTH-1:0] icache_mem_addr;
  wire [31:0] icache_mem_rdata;

  wire dcache_mem_req, dcache_mem_wr_en, dcache_mem_ready;
  wire [RAM_ADDR_WIDTH-1:0] dcache_mem_addr;
  wire [31:0] dcache_mem_wdata, dcache_mem_rdata;
  wire [3:0] dcache_mem_be;
  // v2.1 DMA port (RAM port C) and D-cache coherency
  wire dma_ram_en, dma_ram_we, dma_snoop_raw;
  wire [3:0] dma_ram_be;
  wire [RAM_ADDR_WIDTH-1:0] dma_ram_addr, dma_snoop_addr;
  wire [31:0] dma_ram_din, dma_ram_dout;
  /* verilator lint_off WIDTH */   // string parameters of different lengths
  localparam FENCE_FLUSH = ((EN_DMA_PORT != 0) && DMA_COHERENCY == "software") ? 1'b1 : 1'b0;
  localparam DMA_SNOOP   = ((EN_DMA_PORT != 0) && DMA_COHERENCY == "snoop") ? 1'b1 : 1'b0;
  /* verilator lint_on WIDTH */
  wire id_ex_fence_inv, ex_mem_fence_inv;

  // Pipeline Interconnect Wires
  // IF/ID Pipeline Wires (Fetch -> Decode)
  wire [31:0] if_id_pc, if_id_inst, if_id_pred_target;
  wire if_id_pred_taken, if_id_valid, if_id_len2;
  wire [15:0] if_id_cinst;
  wire [2:0] if_id_reason;

  // Halt: decode stops issuing; the flag travels ID/EX -> EX/MEM -> MEM/WB
  wire halt_req, id_ex_halt, ex_mem_halt, mem_wb_halt;

  // Branch Resolution (Decode -> Fetch)
  wire [31:0] actual_target, actual_pc;
  wire actual_branch_valid, actual_branch_taken, actual_mispredict, actual_len2;
  wire id_is_ctrl, id_hazard_stall, wfi_stall, irq_wait, id_issue, data_hazard;

  // Decode -> RegFile (Combinational)
  wire [31:0] rs1_data, rs2_data;
  wire [4:0] rs1_addr, rs2_addr;

  // ID/EX Pipeline Wires (Decode -> Execute)
  wire [31:0] id_ex_pc, id_ex_rs1_data, id_ex_rs2_data, id_ex_imm, id_ex_tval;
  wire [4:0] id_ex_rd_addr, id_ex_rs1_addr, id_ex_rs2_addr, id_ex_zimm;
  wire [3:0] id_alu_op, id_ex_cause;
  wire [1:0] id_wb_sel;
  wire [2:0] id_mem_funct3, id_ex_reason;
  wire [11:0] id_ex_csr_addr;
  wire id_alu_src, id_alu_pc, id_mem_read, id_mem_write, id_reg_write;
  wire id_ex_valid, id_ex_exc, id_ex_intr, id_ex_csr, id_ex_csr_imm, id_ex_csr_wr, id_ex_mret;
  wire id_ex_late, id_ex_mul, id_ex_div, id_ex_len2;

  // EX/MEM Pipeline Wires (Execute -> Memory)
  wire [31:0] ex_mem_pc, ex_mem_alu_result, ex_mem_rs2_data, ex_mem_tval;
  wire [4:0] ex_mem_rd_addr;
  wire [3:0] ex_mem_cause;
  wire [1:0] ex_wb_sel;
  wire [2:0] ex_mem_funct3, ex_mem_reason;
  wire [11:0] ex_mem_csr_addr;
  wire ex_mem_read, ex_mem_write, ex_reg_write;
  wire ex_mem_valid, ex_mem_exc, ex_mem_intr, ex_mem_csr, ex_mem_csr_wr, ex_mem_mret;
  wire ex_mem_mul, ex_mem_mul_hi;
  wire signed [33:0] ex_mem_pp_hh, ex_mem_pp_hl, ex_mem_pp_lh;
  wire [31:0] ex_mem_pp_ll;
  wire div_busy;

  // MEM/WB Pipeline Wires (Memory -> Writeback)
  wire [31:0] mem_wb_pc, mem_wb_alu_result, mem_wb_read_data;
  wire [ 4:0] mem_wb_rd_addr;
  wire [ 1:0] mem_wb_sel;
  wire        mem_reg_write;
  wire        mem_fault;

  // Writeback Wires (Writeback -> RegFile & Forwarding)
  wire [31:0] wb_fwd_data;
  wire [ 4:0] wb_rd_addr;
  wire        wb_reg_write;

  // Hazard Unit Controls & Forwarding Interconnects
  wire [31:0] rs1_data_fwd, rs2_data_fwd;
  wire [1:0] fwd_a, fwd_b;
  wire stall_if, stall_id, stall_ex, stall_mem, flush_ex;

  // Cache Interface
  wire [31:0] cache_addr, cache_wdata, cache_rdata;
  wire [3:0] cache_be;
  wire cache_req, cache_wr_en, cache_hit;

  // Commit point (csr.v)
  wire [31:0] csr_rdata, redirect_pc_w, mcycle_lo;
  wire retire, redirect_w, fault_pending_w, irq_pend_en_w, wfi_wake_w, trap_taken;
  wire [3:0] irq_cause_w;
`ifdef RISCV_FORMAL
  // RVFI side band carried ID/EX -> EX/MEM (decode.v, execute.v)
  wire [31:0] id_ex_rvfi_insn, id_ex_rvfi_npc;
  wire [31:0] ex_mem_rvfi_insn, ex_mem_rvfi_npc, ex_mem_rvfi_rs1_rdata, ex_mem_rvfi_rs2_rdata;
  wire [ 4:0] ex_mem_rvfi_rs1_addr, ex_mem_rvfi_rs2_addr;
`endif
  wire [11:3] perf_cause;

  // Precise-mode only signals are constant 0 in halt mode
  wire redirect      = PRECISE ? redirect_w : 1'b0;
  wire [31:0] redirect_pc = redirect_pc_w;
  wire fault_pending = PRECISE ? fault_pending_w : 1'b0;
  wire irq_pend_en   = PRECISE ? irq_pend_en_w : 1'b0;
  wire wfi_wake      = PRECISE ? wfi_wake_w : 1'b0;

  // A CSR instruction or MRET in EX or MEM may still change mstatus.MIE / mie:
  // no instruction is tagged as interrupted behind it
  wire csr_in_flight = (id_ex_csr || id_ex_mret) || (ex_mem_valid && (ex_mem_csr || ex_mem_mret));
  wire irq_line = PRECISE && (irq_software || irq_timer || irq_external);

  // fetch stall: the I-cache misses on a word IF needs (with EN_C also the
  // fill cycle of a straddling instruction); with EN_C = 0 exactly !icache_hit
  wire if_ready;
  assign stall_icache = !if_ready;

  // Halted once the halting instruction reaches WB; sticky until reset
  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) halted <= 1'b0;
    else if (mem_wb_halt) halted <= 1'b1;
  end

`ifdef RV32I_FORMAL_EXTMEM
  // Formal builds: the harness is the memory (no caches, no RAM)
  assign ext_imem_addr  = imem_addr;
  assign imem_data      = ext_imem_data;
  assign icache_hit     = ext_imem_hit;
  assign ext_dmem_req   = cache_req;
  assign ext_dmem_wr_en = cache_wr_en;
  assign ext_dmem_addr  = cache_addr;
  assign ext_dmem_wdata = cache_wdata;
  assign ext_dmem_be    = cache_be;
  assign cache_rdata    = ext_dmem_rdata;
  assign cache_hit      = ext_dmem_hit;
  assign ext_mem_funct3 = ex_mem_funct3;
  assign ext_wfi_stall  = wfi_stall;
  // no RAM, so no DMA port
  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_axi = &{1'b0, s_axi_awid, s_axi_awaddr, s_axi_awlen, s_axi_awsize, s_axi_awburst,
                      s_axi_awvalid, s_axi_wdata, s_axi_wstrb, s_axi_wlast, s_axi_wvalid, s_axi_bready,
                      s_axi_arid, s_axi_araddr, s_axi_arlen, s_axi_arsize, s_axi_arburst, s_axi_arvalid,
                      s_axi_rready};
  /* verilator lint_on UNUSEDSIGNAL */
  assign s_axi_awready = 1'b0;
  assign s_axi_wready  = 1'b0;
  assign s_axi_bid     = 2'b0;
  assign s_axi_bresp   = 2'b0;
  assign s_axi_bvalid  = 1'b0;
  assign s_axi_arready = 1'b0;
  assign s_axi_rid     = 2'b0;
  assign s_axi_rdata   = 32'b0;
  assign s_axi_rresp   = 2'b0;
  assign s_axi_rlast   = 1'b0;
  assign s_axi_rvalid  = 1'b0;
`else
  (* DONT_TOUCH = "yes" *)
  // Physical Main Memory (Dual-Port BRAM)
  ram #(
      .ADDR_WIDTH (RAM_ADDR_WIDTH),
      .DATA_WIDTH (32),
      .INIT_HEX   (INIT_HEX),
      .DINIT_HEX  (DINIT_HEX),
      .EN_DMA_PORT(EN_DMA_PORT)
  ) u_ram (
      .clk   (clk),
      .ena   (icache_mem_req),
      .addra (icache_mem_addr),
      .douta (icache_mem_rdata),
      .readya(icache_mem_ready),
      .enb   (dcache_mem_req),
      .web   (dcache_mem_wr_en),
      .beb   (dcache_mem_be),
      .addrb (dcache_mem_addr),
      .dinb  (dcache_mem_wdata),
      .doutb (dcache_mem_rdata),
      .readyb(dcache_mem_ready),
      .enc   (dma_ram_en),
      .wec   (dma_ram_we),
      .bec   (dma_ram_be),
      .addrc (dma_ram_addr),
      .dinc  (dma_ram_din),
      .doutc (dma_ram_dout)
  );

  // v2.1 DMA port: AXI4 slave on RAM port C, and the D-cache coherency inputs
  generate
    if (EN_DMA_PORT != 0) begin : g_dma
      axi4_ram_port #(
          .ADDR_WIDTH(RAM_ADDR_WIDTH),
          .BASE_ADDR (32'h0001_0000),
          .ID_WIDTH  (2)
      ) u_axi4_ram_port (
          .clk(clk), .rst_n(rst_n),
          .s_axi_awid(s_axi_awid), .s_axi_awaddr(s_axi_awaddr), .s_axi_awlen(s_axi_awlen),
          .s_axi_awsize(s_axi_awsize), .s_axi_awburst(s_axi_awburst), .s_axi_awvalid(s_axi_awvalid),
          .s_axi_awready(s_axi_awready),
          .s_axi_wdata(s_axi_wdata), .s_axi_wstrb(s_axi_wstrb), .s_axi_wlast(s_axi_wlast),
          .s_axi_wvalid(s_axi_wvalid), .s_axi_wready(s_axi_wready),
          .s_axi_bid(s_axi_bid), .s_axi_bresp(s_axi_bresp), .s_axi_bvalid(s_axi_bvalid),
          .s_axi_bready(s_axi_bready),
          .s_axi_arid(s_axi_arid), .s_axi_araddr(s_axi_araddr), .s_axi_arlen(s_axi_arlen),
          .s_axi_arsize(s_axi_arsize), .s_axi_arburst(s_axi_arburst), .s_axi_arvalid(s_axi_arvalid),
          .s_axi_arready(s_axi_arready),
          .s_axi_rid(s_axi_rid), .s_axi_rdata(s_axi_rdata), .s_axi_rresp(s_axi_rresp),
          .s_axi_rlast(s_axi_rlast), .s_axi_rvalid(s_axi_rvalid), .s_axi_rready(s_axi_rready),
          .ram_en(dma_ram_en), .ram_we(dma_ram_we), .ram_be(dma_ram_be), .ram_addr(dma_ram_addr),
          .ram_din(dma_ram_din), .ram_dout(dma_ram_dout),
          .snoop_valid(dma_snoop_raw), .snoop_addr(dma_snoop_addr)
      );
    end else begin : g_no_dma
      assign s_axi_awready = 1'b0;
      assign s_axi_wready  = 1'b0;
      assign s_axi_bid     = 2'b0;
      assign s_axi_bresp   = 2'b0;
      assign s_axi_bvalid  = 1'b0;
      assign s_axi_arready = 1'b0;
      assign s_axi_rid     = 2'b0;
      assign s_axi_rdata   = 32'b0;
      assign s_axi_rresp   = 2'b0;
      assign s_axi_rlast   = 1'b0;
      assign s_axi_rvalid  = 1'b0;
      assign dma_ram_en    = 1'b0;
      assign dma_ram_we    = 1'b0;
      assign dma_ram_be    = 4'b0;
      assign dma_ram_addr  = {RAM_ADDR_WIDTH{1'b0}};
      assign dma_ram_din   = 32'b0;
      assign dma_snoop_raw  = 1'b0;
      assign dma_snoop_addr = {RAM_ADDR_WIDTH{1'b0}};
      /* verilator lint_off UNUSEDSIGNAL */
      wire unused_axi = &{1'b0, s_axi_awid, s_axi_awaddr, s_axi_awlen, s_axi_awsize, s_axi_awburst,
                          s_axi_awvalid, s_axi_wdata, s_axi_wstrb, s_axi_wlast, s_axi_wvalid, s_axi_bready,
                          s_axi_arid, s_axi_araddr, s_axi_arlen, s_axi_arsize, s_axi_arburst, s_axi_arvalid,
                          s_axi_rready, dma_ram_dout};
      /* verilator lint_on UNUSEDSIGNAL */
    end
  endgenerate
`endif

  // Pipeline Stage Instantiations
  (* DONT_TOUCH = "yes" *)
  // 1. Fetch Stage
  fetch #(
      .BT_ADDR_WIDTH(BP_ADDR_WIDTH),
      .EN_C         (EN_C)
  ) u_fetch (
      .clk                (clk),
      .rst_n              (rst_n),
      .stall              (stall_if || halt_req),  // frozen once the hart halts
      .flush              (actual_mispredict),
      .redirect           (redirect),
      .redirect_pc        (redirect_pc),
      .actual_branch_valid(actual_branch_valid),
      .actual_branch_taken(actual_branch_taken),
      .actual_target      (actual_target),
      .actual_pc          (actual_pc),
      .actual_mispredict  (actual_mispredict),
      .actual_len2        (actual_len2),
      .imem_addr          (imem_addr),
      .imem_data          (imem_data),
      .imem_hit           (icache_hit),
      .if_id_pc           (if_id_pc),
      .if_id_inst         (if_id_inst),
      .if_id_pred_taken   (if_id_pred_taken),
      .if_id_pred_target  (if_id_pred_target),
      .if_id_valid        (if_id_valid),
      .if_id_reason       (if_id_reason),
      .if_id_len2         (if_id_len2),
      .if_id_cinst        (if_id_cinst),
      .if_ready           (if_ready)
  );

  // 2. Decode Stage
  decode #(
      .PRECISE    (PRECISE),
      .EN_M       (EN_M),
      .EN_C       (EN_C),
      .FENCE_FLUSH(FENCE_FLUSH)
  ) u_decode (
      .clk                (clk),
      .rst_n              (rst_n),
      .stall              (stall_id),
      .flush              (flush_ex),
      .hold               (id_hazard_stall),
      .redirect           (redirect),
      .stall_icache       (stall_icache),
      .if_id_pc           (if_id_pc),
      .if_id_inst         (if_id_inst),
      .if_id_pred_taken   (if_id_pred_taken),
      .if_id_pred_target  (if_id_pred_target),
      .if_id_valid        (if_id_valid),
      .if_id_reason       (if_id_reason),
      .if_id_len2         (if_id_len2),
      .if_id_cinst        (if_id_cinst),
      .irq_pend_en        (irq_pend_en),
      .irq_cause          (irq_cause_w),
      .wfi_wake           (wfi_wake),
      .csr_in_flight      (csr_in_flight),
      .irq_line           (irq_line),
      .rs1_data_fwd       (rs1_data_fwd),
      .rs2_data_fwd       (rs2_data_fwd),
      .rs1_addr           (rs1_addr),
      .rs2_addr           (rs2_addr),
      .id_is_ctrl         (id_is_ctrl),
      .actual_branch_valid(actual_branch_valid),
      .actual_branch_taken(actual_branch_taken),
      .actual_target      (actual_target),
      .actual_pc          (actual_pc),
      .actual_mispredict  (actual_mispredict),
      .actual_len2        (actual_len2),
      .wfi_stall          (wfi_stall),
      .irq_wait           (irq_wait),
      .id_issue           (id_issue),
      .halt_req           (halt_req),
      .halt_cause         (halt_cause),
      .halt_pc            (halt_pc),
      .halt_inst          (halt_inst),
      .id_ex_pc           (id_ex_pc),
      .id_ex_rs1_data     (id_ex_rs1_data),
      .id_ex_rs2_data     (id_ex_rs2_data),
      .id_ex_imm          (id_ex_imm),
      .id_ex_rd_addr      (id_ex_rd_addr),
      .id_ex_rs1_addr     (id_ex_rs1_addr),
      .id_ex_rs2_addr     (id_ex_rs2_addr),
      .id_alu_op          (id_alu_op),
      .id_alu_src         (id_alu_src),
      .id_alu_pc          (id_alu_pc),
      .id_mem_read        (id_mem_read),
      .id_mem_write       (id_mem_write),
      .id_mem_funct3      (id_mem_funct3),
      .id_reg_write       (id_reg_write),
      .id_wb_sel          (id_wb_sel),
      .id_ex_halt         (id_ex_halt),
      .id_ex_valid        (id_ex_valid),
      .id_ex_exc          (id_ex_exc),
      .id_ex_intr         (id_ex_intr),
      .id_ex_cause        (id_ex_cause),
      .id_ex_tval         (id_ex_tval),
      .id_ex_csr          (id_ex_csr),
      .id_ex_csr_imm      (id_ex_csr_imm),
      .id_ex_zimm         (id_ex_zimm),
      .id_ex_csr_addr     (id_ex_csr_addr),
      .id_ex_csr_wr       (id_ex_csr_wr),
      .id_ex_mret         (id_ex_mret),
      .id_ex_fence_inv    (id_ex_fence_inv),
      .id_ex_late         (id_ex_late),
      .id_ex_mul          (id_ex_mul),
      .id_ex_div          (id_ex_div),
      .id_ex_reason       (id_ex_reason),
      .id_ex_len2         (id_ex_len2)
`ifdef RISCV_FORMAL
      ,
      .id_ex_rvfi_insn    (id_ex_rvfi_insn),
      .id_ex_rvfi_npc     (id_ex_rvfi_npc)
`endif
  );

  // 3. Register File
  regfile u_regfile (
      .clk      (clk),
      .rst_n    (rst_n),
      .rs1_addr (rs1_addr),
      .rs1_data (rs1_data),
      .rs2_addr (rs2_addr),
      .rs2_data (rs2_data),
      .reg_write(wb_reg_write),
      .rd_addr  (wb_rd_addr),
      .rd_data  (wb_fwd_data)
  );

  // 4. Execute Stage
  execute #(
      .EN_M   (EN_M),
      .PRECISE(PRECISE)
  ) u_execute (
      .clk              (clk),
      .rst_n            (rst_n),
      .stall            (stall_ex),
      .flush            (redirect),
      .bubble           (div_busy),
      .id_ex_pc         (id_ex_pc),
      .id_ex_rs1_data   (id_ex_rs1_data),
      .id_ex_rs2_data   (id_ex_rs2_data),
      .id_ex_imm        (id_ex_imm),
      .id_ex_rd_addr    (id_ex_rd_addr),
      .id_alu_op        (id_alu_op),
      .id_alu_src       (id_alu_src),
      .id_alu_pc        (id_alu_pc),
      .id_mem_read      (id_mem_read),
      .id_mem_write     (id_mem_write),
      .id_mem_funct3    (id_mem_funct3),
      .id_reg_write     (id_reg_write),
      .id_wb_sel        (id_wb_sel),
      .id_ex_halt       (id_ex_halt),
      .id_ex_valid      (id_ex_valid),
      .id_ex_exc        (id_ex_exc),
      .id_ex_intr       (id_ex_intr),
      .id_ex_cause      (id_ex_cause),
      .id_ex_tval       (id_ex_tval),
      .id_ex_csr        (id_ex_csr),
      .id_ex_csr_imm    (id_ex_csr_imm),
      .id_ex_zimm       (id_ex_zimm),
      .id_ex_mret       (id_ex_mret),
      .id_ex_fence_inv  (id_ex_fence_inv),
      .id_ex_mul        (id_ex_mul),
      .id_ex_div        (id_ex_div),
      .id_ex_reason     (id_ex_reason),
      .id_ex_len2       (id_ex_len2),
      .id_ex_csr_addr   (id_ex_csr_addr),
      .id_ex_csr_wr     (id_ex_csr_wr),
      .mem_fwd_data     (ex_mem_alu_result),  // Forwarded from EX/MEM boundary
      .wb_fwd_data      (wb_fwd_data),        // Forwarded from Writeback
      .fwd_a            (fwd_a),
      .fwd_b            (fwd_b),
      .div_busy         (div_busy),
      .ex_mem_pc        (ex_mem_pc),
      .ex_mem_alu_result(ex_mem_alu_result),
      .ex_mem_rs2_data  (ex_mem_rs2_data),
      .ex_mem_rd_addr   (ex_mem_rd_addr),
      .ex_mem_read      (ex_mem_read),
      .ex_mem_write     (ex_mem_write),
      .ex_mem_funct3    (ex_mem_funct3),
      .ex_reg_write     (ex_reg_write),
      .ex_wb_sel        (ex_wb_sel),
      .ex_mem_halt      (ex_mem_halt),
      .ex_mem_valid     (ex_mem_valid),
      .ex_mem_exc       (ex_mem_exc),
      .ex_mem_intr      (ex_mem_intr),
      .ex_mem_cause     (ex_mem_cause),
      .ex_mem_tval      (ex_mem_tval),
      .ex_mem_csr       (ex_mem_csr),
      .ex_mem_csr_addr  (ex_mem_csr_addr),
      .ex_mem_csr_wr    (ex_mem_csr_wr),
      .ex_mem_mret      (ex_mem_mret),
      .ex_mem_fence_inv (ex_mem_fence_inv),
      .ex_mem_mul       (ex_mem_mul),
      .ex_mem_mul_hi    (ex_mem_mul_hi),
      .ex_mem_pp_hh     (ex_mem_pp_hh),
      .ex_mem_pp_hl     (ex_mem_pp_hl),
      .ex_mem_pp_lh     (ex_mem_pp_lh),
      .ex_mem_pp_ll     (ex_mem_pp_ll),
      .ex_mem_reason    (ex_mem_reason)
`ifdef RISCV_FORMAL
      ,
      .id_ex_rvfi_insn      (id_ex_rvfi_insn),
      .id_ex_rvfi_npc       (id_ex_rvfi_npc),
      .id_ex_rs1_addr       (id_ex_rs1_addr),
      .id_ex_rs2_addr       (id_ex_rs2_addr),
      .ex_mem_rvfi_insn     (ex_mem_rvfi_insn),
      .ex_mem_rvfi_npc      (ex_mem_rvfi_npc),
      .ex_mem_rvfi_rs1_addr (ex_mem_rvfi_rs1_addr),
      .ex_mem_rvfi_rs2_addr (ex_mem_rvfi_rs2_addr),
      .ex_mem_rvfi_rs1_rdata(ex_mem_rvfi_rs1_rdata),
      .ex_mem_rvfi_rs2_rdata(ex_mem_rvfi_rs2_rdata)
`endif
  );

  // 5. Memory Stage
  memory #(
      .PRECISE(PRECISE)
  ) u_memory (
      .clk              (clk),
      .rst_n            (rst_n),
      .ex_mem_pc        (ex_mem_pc),
      .ex_mem_alu_result(ex_mem_alu_result),
      .ex_mem_rs2_data  (ex_mem_rs2_data),
      .ex_mem_rd_addr   (ex_mem_rd_addr),
      .ex_mem_read      (ex_mem_read),
      .ex_mem_write     (ex_mem_write),
      .ex_mem_funct3    (ex_mem_funct3),
      .ex_reg_write     (ex_reg_write),
      .ex_wb_sel        (ex_wb_sel),
      .ex_mem_halt      (ex_mem_halt),
      .squash           (fault_pending),
      .ex_mem_csr       (ex_mem_csr),
      .csr_rdata        (csr_rdata),
      .ex_mem_mul       (ex_mem_mul),
      .ex_mem_mul_hi    (ex_mem_mul_hi),
      .ex_mem_pp_hh     (ex_mem_pp_hh),
      .ex_mem_pp_hl     (ex_mem_pp_hl),
      .ex_mem_pp_lh     (ex_mem_pp_lh),
      .ex_mem_pp_ll     (ex_mem_pp_ll),
      .cache_req        (cache_req),
      .cache_wr_en      (cache_wr_en),
      .cache_addr       (cache_addr),
      .cache_wdata      (cache_wdata),
      .cache_be         (cache_be),
      .cache_rdata      (cache_rdata),
      .cache_hit        (cache_hit),
      .mmio_req         (mmio_req),
      .mmio_wr_en       (mmio_wr_en),
      .mmio_addr        (mmio_addr),
      .mmio_wdata       (mmio_wdata),
      .mmio_rdata       (mmio_rdata),
      .mmio_ready       (mmio_ready),
      .mmio_err         (mmio_err),
      .mem_fault        (mem_fault),
      .stall_mem        (stall_mem),
      .mem_wb_pc        (mem_wb_pc),
      .mem_wb_alu_result(mem_wb_alu_result),
      .mem_wb_read_data (mem_wb_read_data),
      .mem_wb_rd_addr   (mem_wb_rd_addr),
      .mem_reg_write    (mem_reg_write),
      .mem_wb_sel       (mem_wb_sel),
      .mem_wb_halt      (mem_wb_halt)
  );

  // 6. Writeback Stage
  writeback u_writeback (
      .mem_wb_pc        (mem_wb_pc),
      .mem_wb_alu_result(mem_wb_alu_result),
      .mem_wb_read_data (mem_wb_read_data),
      .mem_wb_rd_addr   (mem_wb_rd_addr),
      .mem_reg_write    (mem_reg_write),
      .mem_wb_sel       (mem_wb_sel),
      .wb_fwd_data      (wb_fwd_data),
      .wb_rd_addr       (wb_rd_addr),
      .wb_reg_write     (wb_reg_write)
  );

  // 7. Hazard Unit
  hazard u_hazard (
      // Hazard itself
      .stall_mem(stall_mem),
      .stall_icache(stall_icache),
      .div_busy(div_busy),
      .wfi_stall(wfi_stall || irq_wait),

      // ID Stage Inputs
      .id_ex_rs1_addr (rs1_addr),
      .id_ex_rs2_addr (rs2_addr),
      .id_is_branch   (id_is_ctrl),
      .id_rs1_data_reg(rs1_data),
      .id_rs2_data_reg(rs2_data),

      // EX Stage Inputs
      .ex_mem_rs1_addr(id_ex_rs1_addr),
      .ex_mem_rs2_addr(id_ex_rs2_addr),
      .ex_mem_rd_addr (id_ex_rd_addr),
      .ex_mem_read    (id_ex_late),
      .ex_reg_write   (id_reg_write),
      .ex_alu_result  (ex_mem_alu_result),

      // MEM Stage Inputs
      .mem_wb_rd_addr(ex_mem_rd_addr),
      .mem_reg_write (ex_reg_write),
      .mem_mem_read  (ex_mem_read || ex_mem_csr || ex_mem_mul),
      .mem_fwd_data  (ex_mem_alu_result),

      // WB Stage Inputs
      .wb_rd_addr  (mem_wb_rd_addr),
      .wb_reg_write(mem_reg_write),
      .wb_fwd_data (wb_fwd_data),

      // Outputs
      .fwd_a       (fwd_a),
      .fwd_b       (fwd_b),
      .rs1_data_fwd(rs1_data_fwd),
      .rs2_data_fwd(rs2_data_fwd),
      .stall_if    (stall_if),
      .stall_id    (stall_id),
      .stall_ex    (stall_ex),
      .flush_ex    (flush_ex),
      .id_hazard_stall(id_hazard_stall),
      .data_hazard (data_hazard)
  );

`ifndef RV32I_FORMAL_EXTMEM
  // 8a. L1 I-Cache
  icache #(
      .CACHE_ADDR_BITS(ICACHE_ADDR_BITS),
      .LINE_WORDS     (ICACHE_LINE_WORDS),
      .MEM_ADDR_WIDTH (RAM_ADDR_WIDTH)
  ) u_icache (
      .clk      (clk),
      .rst_n    (rst_n),
      .req      (1'b1),
      .addr     (imem_addr),
      .rdata    (imem_data),
      .hit      (icache_hit),
      .mem_req  (icache_mem_req),
      .mem_addr (icache_mem_addr),
      .mem_rdata(icache_mem_rdata),
      .mem_ready(icache_mem_ready)
  );

  // 8b. L1 Data Cache
  dcache #(
      .MEM_ADDR_WIDTH(RAM_ADDR_WIDTH)
  ) u_dcache (
      .clk      (clk),
      .rst_n    (rst_n),
      .req      (cache_req),
      .wr_en    (cache_wr_en),
      .addr     (cache_addr),
      .wdata    (cache_wdata),
      .be       (cache_be),
      .rdata    (cache_rdata),
      .hit      (cache_hit),
      .mem_req  (dcache_mem_req),
      .mem_wr_en(dcache_mem_wr_en),
      .mem_addr (dcache_mem_addr),
      .mem_wdata(dcache_mem_wdata),
      .mem_be   (dcache_mem_be),
      .mem_rdata(dcache_mem_rdata),
      .mem_ready(dcache_mem_ready),
      .snoop_valid(DMA_SNOOP && dma_snoop_raw),
      .snoop_addr (dma_snoop_addr),
      .flush_all  (FENCE_FLUSH && ex_mem_valid && ex_mem_fence_inv)
  );
`endif

  // 9. Commit point: CSR file, traps, counters (precise mode)
  // Each cycle in which nothing retires is charged to exactly one cause
  wire [2:0] r = ex_mem_reason;
  wire mem_is_mmio = ex_mem_alu_result[31];
  wire nr = !stall_mem && !retire;                                 // no retirement, MEM not stalled
  wire nr_trap = nr && (fault_pending || mem_fault || (ex_mem_valid && ex_mem_exc));
  wire nr_bub  = nr && !nr_trap && !ex_mem_valid;
  assign perf_cause[3]  = nr_bub && r == 3'd1;                       // I-cache miss
  assign perf_cause[4]  = stall_mem && !mem_is_mmio;                 // D-cache miss
  assign perf_cause[5]  = stall_mem && mem_is_mmio;                  // MMIO wait
  assign perf_cause[6]  = nr_bub && r == 3'd2;                       // late-use / branch-operand interlock
  assign perf_cause[7]  = nr_bub && r == 3'd3;                       // mispredict
  assign perf_cause[8]  = nr_bub && r == 3'd4;                       // divider busy
  assign perf_cause[9]  = nr_trap || (nr_bub && r == 3'd5);          // trap, MRET, squash
  assign perf_cause[10] = nr_bub && r == 3'd6;                       // WFI sleep
  assign perf_cause[11] = nr_bub && (r == 3'd7 || r == 3'd0);        // reset fill, halt drain

  generate
    if (PRECISE) begin : g_csr
      csr #(
          .EN_M   (EN_M),
          .EN_C   (EN_C),
          .EN_PERF(EN_PERF)
      ) u_csr (
          .clk            (clk),
          .rst_n          (rst_n),
          .mem_valid      (ex_mem_valid),
          .mem_exc        (ex_mem_exc),
          .mem_intr       (ex_mem_intr),
          .mem_cause      (ex_mem_cause),
          .mem_tval       (ex_mem_tval),
          .mem_pc         (ex_mem_pc),
          .mem_csr        (ex_mem_csr),
          .mem_csr_op     (ex_mem_funct3[1:0]),
          .mem_csr_wr     (ex_mem_csr_wr),
          .mem_csr_addr   (ex_mem_csr_addr),
          .mem_csr_src    (ex_mem_rs2_data),
          .mem_mret       (ex_mem_mret),
          .stall_mem      (stall_mem),
          .mem_fault      (mem_fault),
          .mem_fault_store(ex_mem_write),
          .mem_fault_addr (ex_mem_alu_result),
          .irq_software   (irq_software),
          .irq_timer      (irq_timer),
          .irq_external   (irq_external),
          .mtime          (mtime),
          .perf_cause     (perf_cause),
          .csr_rdata      (csr_rdata),
          .retire         (retire),
          .redirect       (redirect_w),
          .redirect_pc    (redirect_pc_w),
          .fault_pending  (fault_pending_w),
          .irq_pend_en    (irq_pend_en_w),
          .irq_cause      (irq_cause_w),
          .wfi_wake       (wfi_wake_w),
          .trap_taken     (trap_taken),
          .mcycle_lo      (mcycle_lo)
      );
    end else begin : g_no_csr
      // halt mode: an instruction retires when it leaves MEM (nothing traps)
      assign retire          = ex_mem_valid && !stall_mem;
      assign csr_rdata       = 32'h0;
      assign redirect_w      = 1'b0;
      assign redirect_pc_w   = 32'h0;
      assign fault_pending_w = 1'b0;
      assign irq_pend_en_w   = 1'b0;
      assign irq_cause_w     = 4'd0;
      assign wfi_wake_w      = 1'b0;
      assign trap_taken      = 1'b0;
      assign mcycle_lo       = 32'h0;
    end
  endgenerate

`ifdef RISCV_FORMAL
  // ------------------------------------------------------------ RVFI
  // One record per instruction that completes at the commit point (MEM) or
  // traps there, registered at that edge: the record is valid in the next
  // cycle, when the instruction is in WB, where its rd value is (wb_fwd_data).
  // An interrupted instruction did not execute and is not reported; the
  // first instruction after any trap carries rvfi_intr. A bus error is
  // reported in the fault_pending cycle, from a copy taken when the faulting
  // access completed. Memory: word address, the whole word as read (rmask
  // 1111), the store's byte enables (MMIO: word-only, 1111).
  wire rvfi_exc_now = trap_taken && !fault_pending && !ex_mem_intr;  // synchronous exception in MEM
  wire rvfi_commit  = retire || rvfi_exc_now || fault_pending;
  wire rvfi_load    = ex_mem_read && !fault_pending;
  wire rvfi_store   = ex_mem_write && !fault_pending;
  reg  [63:0] rvfi_count;
  reg         rvfi_intr_next, rvfi_rd_ok;
  reg  [31:0] f_insn, f_pc, f_rs1_rdata, f_rs2_rdata, f_addr;  // bus-error copy
  reg  [ 4:0] f_rs1_addr, f_rs2_addr;

  assign rvfi_halt = 1'b0;
  assign rvfi_mode = 2'b11;  // M-mode only
  assign rvfi_ixl  = 2'b01;  // XLEN 32
  wire   rvfi_rd_we    = rvfi_rd_ok && wb_reg_write && (wb_rd_addr != 5'd0);
  assign rvfi_rd_addr  = rvfi_rd_we ? wb_rd_addr : 5'd0;
  assign rvfi_rd_wdata = rvfi_rd_we ? wb_fwd_data : 32'h0;

  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      rvfi_valid     <= 1'b0;
      rvfi_order     <= 64'd0;
      rvfi_insn      <= 32'h0;
      rvfi_trap      <= 1'b0;
      rvfi_intr      <= 1'b0;
      rvfi_rs1_addr  <= 5'd0;
      rvfi_rs2_addr  <= 5'd0;
      rvfi_rs1_rdata <= 32'h0;
      rvfi_rs2_rdata <= 32'h0;
      rvfi_pc_rdata  <= 32'h0;
      rvfi_pc_wdata  <= 32'h0;
      rvfi_mem_addr  <= 32'h0;
      rvfi_mem_rmask <= 4'h0;
      rvfi_mem_wmask <= 4'h0;
      rvfi_mem_rdata <= 32'h0;
      rvfi_mem_wdata <= 32'h0;
      rvfi_count     <= 64'd0;
      rvfi_intr_next <= 1'b0;
      rvfi_rd_ok     <= 1'b0;
      f_insn         <= 32'h0;
      f_pc           <= 32'h0;
      f_rs1_addr     <= 5'd0;
      f_rs2_addr     <= 5'd0;
      f_rs1_rdata    <= 32'h0;
      f_rs2_rdata    <= 32'h0;
      f_addr         <= 32'h0;
    end else begin
      rvfi_valid <= rvfi_commit;
      if (mem_fault && !stall_mem) begin
        f_insn      <= ex_mem_rvfi_insn;
        f_pc        <= ex_mem_pc;
        f_rs1_addr  <= ex_mem_rvfi_rs1_addr;
        f_rs2_addr  <= ex_mem_rvfi_rs2_addr;
        f_rs1_rdata <= ex_mem_rvfi_rs1_rdata;
        f_rs2_rdata <= ex_mem_rvfi_rs2_rdata;
        f_addr      <= ex_mem_alu_result;
      end
      if (rvfi_commit) begin
        rvfi_order     <= rvfi_count;
        rvfi_count     <= rvfi_count + 64'd1;
        rvfi_intr      <= rvfi_intr_next;
        rvfi_trap      <= rvfi_exc_now || fault_pending;
        rvfi_rd_ok     <= retire;
        rvfi_insn      <= fault_pending ? f_insn : ex_mem_rvfi_insn;
        rvfi_pc_rdata  <= fault_pending ? f_pc : ex_mem_pc;
        rvfi_pc_wdata  <= redirect ? redirect_pc : ex_mem_rvfi_npc;  // trap handler, or mepc for MRET
        rvfi_rs1_addr  <= fault_pending ? f_rs1_addr : ex_mem_rvfi_rs1_addr;
        rvfi_rs2_addr  <= fault_pending ? f_rs2_addr : ex_mem_rvfi_rs2_addr;
        rvfi_rs1_rdata <= fault_pending ? f_rs1_rdata : ex_mem_rvfi_rs1_rdata;
        rvfi_rs2_rdata <= fault_pending ? f_rs2_rdata : ex_mem_rvfi_rs2_rdata;
        rvfi_mem_addr  <= fault_pending ? {f_addr[31:2], 2'b00} : {ex_mem_alu_result[31:2], 2'b00};
        rvfi_mem_rmask <= (retire && rvfi_load) ? 4'hF : 4'h0;
        rvfi_mem_wmask <= (retire && rvfi_store) ? (mmio_req ? 4'hF : cache_be) : 4'h0;
        rvfi_mem_rdata <= !(retire && rvfi_load) ? 32'h0 : mmio_req ? mmio_rdata : cache_rdata;
        rvfi_mem_wdata <= !(retire && rvfi_store) ? 32'h0 : mmio_req ? mmio_wdata : cache_wdata;
      end
      if (trap_taken) rvfi_intr_next <= 1'b1;
      else if (rvfi_commit) rvfi_intr_next <= 1'b0;
    end
  end
`endif

endmodule
