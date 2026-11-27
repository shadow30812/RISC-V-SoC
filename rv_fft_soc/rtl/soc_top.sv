// soc_top.sv -- two-clock RV32I + FFT SoC (docs/architecture.md).
//
//   clk_cpu: rv32i_core -> mmio2axil -> axil_interconnect
//              [0] axil_spi      [2] axil2axis_tx -> TX axis_async_fifo ==> fft_top.s_axis
//              [4] axil_timer    [3] axis2axil_rx <- RX axis_async_fifo <== fft_top.m_axis
//              [1] axil_cdc ==> fft_top.s_axil
//              [5] axil_clint (PRECISE = 1 only) -> irq_software, irq_timer, mtime
//
// v2.0 (Project 5, EN_DMA = 1, needs PRECISE = 1; docs/dma_design.md):
//              [5] axil_intc  0x8005_0000 -> irq_external (sources: MM2S done,
//                                            S2MM done, DMA error)
//              [6] axil_clint 0x8006_0000 (moved from [5])
//              [7] axi4_dma   0x8007_0000; its AXI4 master is point-to-point to
//                  the core's data-RAM port (RV32I v2.1 EN_DMA_PORT, coherency
//                  DMA_COHERENCY); axis_route_tx / axis_route_rx put the PIO
//                  ports or the DMA on the FFT's streams (MODE, PIO at reset).
//              No new clock crossing: everything new is in clk_cpu.
// EN_DMA = 0 builds exactly the v1.0 / Phase G SoC.
//
// v2.1 (Project 6, EN_KF = 1, needs EN_DMA = 1; docs/kf_integration.md):
//              [8]  kf_subsys: kf_top     0x8008_0000 (16 KB) -> axil_intc source 4
//              [9]             TX port    0x8008_4000 -> 16-word FIFO -> kf_top.s_axis
//              [10]            RX port    0x8008_4010 <- 16-word FIFO <- kf_top.m_axis
//              [11] plant_io   0x8009_0000, simulation only: present only when the
//                   testbench defines SOC_PLANT_IO (tb/plant_io.sv), never in synthesis
//              Everything new is in clk_cpu.
//
// v2.2 (Project 7, EN_SDRAM = 1, needs EN_DMA = 1; docs/sdram_integration.md):
//              the DMA's AXI4 master and axil2axi4 (the CPU's window) share
//              axi4_xbar (2 x 2): S0 = the core's data-RAM port, S1 = sdram_ctrl_top
//              (one MT48LC16M16A2, SDRAM_DQ = 16, or two, 32). Two interconnect
//              slaves follow the v2.1 ones: [C] the controller's registers at
//              0x800A_0000 and [W] the SDRAM window at 0x9000_0000 (256 MB decoded).
//              Everything new is in clk_cpu; with EN_SDRAM = 0 the SDRAM pins are
//              driven inactive and the DMA is wired to the core as in v2.1.
//
// Core configuration (Project 4, Phase G): PRECISE = 0, EN_M = 0, EN_C = 0 is
// the v1.0 SoC exactly (RV32I v1.1 behaviour, five slaves). PRECISE = 1 runs
// the v2.0 core in TRAP_MODE "precise" (machine-mode traps and interrupts),
// adds the CLINT, and wires the bridge's error response to the core's
// mmio_err, so an SLVERR / DECERR becomes a load / store access-fault trap.
// EN_M / EN_C add the M and C extensions.
//   clk_dsp: fft_top
//   resets:  ext_rst_n -> rst_sync(clk_cpu) / rst_sync(clk_dsp)
//
// v2.3 (EN_DEBUG, Project 8, rv_debug/docs/spec.md 11): RISC-V external debug. rv_debug_top (JTAG TAP + DTM
// in the tck domain, the Project 1 async FIFO crossing, the debug module and its system bus router) drives
// the core's debug port; its bus master reaches instruction RAM (the core's dbg_imem port), data RAM (the
// core's AXI4 port, shared with the DMA / crossbar through axi4_arb2) and MMIO (axil_arb2 in front of
// axil_interconnect, M0 = the CPU's bridge). ndmreset holds every reset except the debug block's. Needs
// PRECISE = 1. With EN_DEBUG = 0 all of it is absent and the v2.2 SoC is built unchanged; tdo is 0.
//
// Structural only: every behaviour is in the instantiated blocks. Clock
// generation (MMCM) belongs to the FPGA wrapper. The debug outputs (halt
// status, timer TEST / CONSOLE) are for the testbench; on FPGA they are left
// unconnected and optimised away.

`default_nettype none

module soc_top #(
  parameter int    LOG2_N         = 8,
  parameter int    RX_ADDR_W      = LOG2_N,  // RX FIFO depth 2^RX_ADDR_W (>= N, the deadlock rule)
  parameter int    TX_ADDR_W      = 4,
  parameter int    CDC_ADDR_W     = 1,
  parameter int    SYNC_STAGES    = 2,
  parameter int    WDT_CYCLES     = 64 << LOG2_N,  // architecture.md 8: >= 4x the longest measured legitimate stall
  parameter int    RAM_ADDR_WIDTH = 12,
  parameter        INIT_HEX       = "none",
  parameter        DINIT_HEX      = "none",
  parameter int    ALLOW_SMALL_RX = 0,        // 1 only for the deadlock negative test
  parameter int    PRECISE        = 0,        // 1: v2.0 core in precise mode, with the CLINT
  parameter int    EN_M           = 0,
  parameter int    EN_C           = 0,
  parameter int    EN_DMA         = 0,        // v2.0: DMA, interrupt controller, stream routers
  parameter int    EN_KF          = 0,        // v2.1: kf_accel and its stream ports (needs EN_DMA)
  parameter        DMA_COHERENCY  = "snoop",  // core's D-cache coherency with the DMA: snoop / software / none
  parameter int    EN_SDRAM       = 0,        // v2.2: crossbar, CPU window bridge, SDRAM controller (needs EN_DMA)
  parameter int    SDRAM_DQ       = 16,       // 16: one MT48LC16M16A2, 32: two
  parameter        SDRAM_GRADE    = "6A",     // the fitted part, for the controller's reset timing: "6A" / "7E"
  parameter int    EN_DEBUG       = 0,        // v2.3: JTAG debug (rv_debug), needs PRECISE
  parameter logic [31:0] JTAG_IDCODE = 32'h1000_8001,   // rv_debug spec 4.5: no JEP106 manufacturer
  parameter int    DTM_IDLE       = 2         // dtmcs.idle hint (rv_debug spec 5.3)
) (
  input  wire logic        clk_cpu,
  input  wire logic        clk_dsp,
  input  wire logic        ext_rst_n,
  // SPI
  input  wire logic        spi_miso,
  output logic             spi_mosi,
  output logic             spi_sclk,
  output logic             spi_cs_n,
  // debug (testbench)
  output logic             halted,
  output logic      [ 3:0] halt_cause,
  output logic      [31:0] halt_pc,
  output logic             test_we,
  output logic      [31:0] test_value,
  output logic             console_we,
  output logic      [ 7:0] console_char,
  // JTAG (v2.3, EN_DEBUG); tdo is 0 and the inputs are unused when EN_DEBUG = 0
  input  wire logic        tck,
  input  wire logic        tms,
  input  wire logic        tdi,
  input  wire logic        trst_n,
  output logic             tdo,
  // SDRAM (v2.2); inactive (CKE low, CS# high, DQ released) when EN_SDRAM = 0
  output logic                    sdram_clk,
  output logic                    sdram_cke,
  output logic                    sdram_cs_n,
  output logic                    sdram_ras_n,
  output logic                    sdram_cas_n,
  output logic                    sdram_we_n,
  output logic [1:0]              sdram_ba,
  output logic [12:0]             sdram_a,
  output logic [SDRAM_DQ/8-1:0]   sdram_dqm,
  inout  wire  [SDRAM_DQ-1:0]     sdram_dq
);
`ifdef SOC_PLANT_IO
  localparam int N_KF = 4;                    // kf_top, TX port, RX port, plant_io
`else
  localparam int N_KF = 3;
`endif
  localparam int N_V21 = (EN_KF != 0) ? 8 + N_KF : ((EN_DMA != 0) ? 8 : ((PRECISE != 0) ? 6 : 5));
  // v2.2: the SDRAM controller's registers [C] and window [W] follow the v2.1 slaves (indexes computed:
  // plant_io exists only in simulation)
  localparam int SD_C_IX = N_V21;
  localparam int SD_W_IX = N_V21 + 1;
  localparam int N = N_V21 + ((EN_SDRAM != 0) ? 2 : 0);
  localparam logic [5:0][31:0] BASE6 = {32'h8006_0000, 32'h8004_0000, 32'h8003_0000, 32'h8002_0000, 32'h8001_0000,
                                        32'h8000_0000};
  localparam logic [5:0][31:0] MASK6 = {32'hFFFF_0000, 32'hFFFF_FFC0, 32'hFFFF_FFF0, 32'hFFFF_FFF0, 32'hFFFF_FF00,
                                        32'hFFFF_FFF0};
  localparam logic [7:0][31:0] BASE8 = {32'h8007_0000, 32'h8006_0000, 32'h8005_0000, BASE6[4:0]};
  localparam logic [7:0][31:0] MASK8 = {32'hFFFF_FF00, 32'hFFFF_0000, 32'hFFFF_FFF0, MASK6[4:0]};
  // v2.1: [8] kf_top (16 KB), [9] / [10] its TX / RX ports (16 B each), [11] plant_io (64 KB, simulation only)
  localparam logic [11:0][31:0] BASE12 = {32'h8009_0000, 32'h8008_4010, 32'h8008_4000, 32'h8008_0000, BASE8};
  localparam logic [11:0][31:0] MASK12 = {32'hFFFF_0000, 32'hFFFF_FFF0, 32'hFFFF_FFF0, 32'hFFFF_C000, MASK8};
  function automatic logic [N-1:0][31:0] pick(logic [11:0][31:0] t12, logic [5:0][31:0] t6, logic [31:0] sd_c,
                                               logic [31:0] sd_w);
    for (int i = 0; i < N; i++)
      pick[i] = (i == SD_C_IX) ? sd_c : (i == SD_W_IX) ? sd_w :
                (EN_DMA != 0) ? t12[(i < 12) ? i : 0] : t6[(i < 6) ? i : 0];
  endfunction
  localparam logic [N-1:0][31:0] BASE = pick(BASE12, BASE6, 32'h800A_0000, 32'h9000_0000);
  localparam logic [N-1:0][31:0] MASK = pick(MASK12, MASK6, 32'hFFFF_FF00, 32'hF000_0000);
  localparam int CLINT_IX = (EN_DMA != 0) ? 6 : 5;

  generate
    if (EN_KF != 0 && EN_DMA == 0) begin : g_kf_rule
      $fatal(1, "soc_top: EN_KF needs EN_DMA = 1 (kf_accel's interrupt is axil_intc source 4)");
    end
    if (EN_DMA != 0 && PRECISE == 0) begin : g_dma_rule
      $fatal(1, "soc_top: EN_DMA needs PRECISE = 1 (the DMA's interrupts go to irq_external)");
    end
    if (EN_SDRAM != 0 && EN_DMA == 0) begin : g_sdram_rule
      $fatal(1, "soc_top: EN_SDRAM needs EN_DMA = 1 (the DMA is the crossbar's master 0)");
    end
    if (EN_DEBUG != 0 && PRECISE == 0) begin : g_debug_rule
      $fatal(1, "soc_top: EN_DEBUG needs PRECISE = 1 (debug mode uses the precise commit point)");
    end
    if (SDRAM_DQ != 16 && SDRAM_DQ != 32) begin : g_sdram_dq_rule
      $fatal(1, "soc_top: SDRAM_DQ must be 16 or 32");
    end
    if (RX_ADDR_W < LOG2_N && ALLOW_SMALL_RX == 0) begin : g_rx_rule
      $fatal(1, "soc_top: RX FIFO depth 2^%0d < N = 2^%0d breaks the deadlock rule (architecture.md 6)",
             RX_ADDR_W, LOG2_N);
    end
  endgenerate

  // ---------------------------------------------------------------- resets
  logic cpu_rst_n, dsp_rst_n;
  // v2.3: the debug module's ndmreset (a clk_cpu flop, 0 without EN_DEBUG) holds both domains in reset;
  // the debug block itself is reset by ext_rst_n only (dbg_rst_n)
  logic ndmreset;
  wire logic sys_arst_n = ext_rst_n & !ndmreset;
  rst_sync #(.STAGES(SYNC_STAGES)) u_rst_cpu (.clk(clk_cpu), .arst_n(sys_arst_n), .rst_n(cpu_rst_n));
  rst_sync #(.STAGES(SYNC_STAGES)) u_rst_dsp (.clk(clk_dsp), .arst_n(sys_arst_n), .rst_n(dsp_rst_n));

  // ------------------------------------------------------------- the core
  logic        mmio_req, mmio_wr_en, mmio_ready;
  logic [31:0] mmio_addr, mmio_wdata, mmio_rdata, halt_inst;
  logic        irq_software, irq_timer, err_valid;
  logic [63:0] mtime;

  // DMA link: d_* is the axi4_dma master (tied off when EN_DMA = 0), c_* the core's data-RAM port. Without
  // EN_SDRAM they are the same wires (v2.1); with it, both meet at the crossbar (master 0 / slave 0).
  logic [1:0]  d_awid, d_bid, d_arid, d_rid, d_awburst, d_arburst, d_bresp, d_rresp;
  logic [31:0] d_awaddr, d_wdata, d_araddr, d_rdata;
  logic [7:0]  d_awlen, d_arlen;
  logic [2:0]  d_awsize, d_arsize;
  logic [3:0]  d_wstrb;
  logic        d_awvalid, d_awready, d_wvalid, d_wready, d_wlast, d_bvalid, d_bready;
  logic        d_arvalid, d_arready, d_rvalid, d_rready, d_rlast;
  logic [1:0]  c_awid, c_bid, c_arid, c_rid, c_awburst, c_arburst, c_bresp, c_rresp;
  logic [31:0] c_awaddr, c_wdata, c_araddr, c_rdata;
  logic [7:0]  c_awlen, c_arlen;
  logic [2:0]  c_awsize, c_arsize;
  logic [3:0]  c_wstrb;
  logic        c_awvalid, c_awready, c_wvalid, c_wready, c_wlast, c_bvalid, c_bready;
  logic        c_arvalid, c_arready, c_rvalid, c_rready, c_rlast;
  // v2.3: k_* is the core's data-RAM port itself; c_* is its v2.2 master side (DMA / crossbar). Without
  // EN_DEBUG they are the same wires; with it they meet in axi4_arb2 with the debugger's bus master
  logic [1:0]  k_awid, k_bid, k_arid, k_rid, k_awburst, k_arburst, k_bresp, k_rresp;
  logic [31:0] k_awaddr, k_wdata, k_araddr, k_rdata;
  logic [7:0]  k_awlen, k_arlen;
  logic [2:0]  k_awsize, k_arsize;
  logic [3:0]  k_wstrb;
  logic        k_awvalid, k_awready, k_wvalid, k_wready, k_wlast, k_bvalid, k_bready;
  logic        k_arvalid, k_arready, k_rvalid, k_rready, k_rlast;
  // v2.3 core debug port
  logic        dbg_halt_req, dbg_resume_req, dbg_halted, dbg_resume_ack, dbg_reg_req, dbg_reg_we, dbg_reg_ack;
  logic        dbg_reg_err, dbg_imem_en, dbg_imem_we;
  logic [15:0] dbg_reg_no;
  logic [31:0] dbg_reg_wdata, dbg_reg_rdata, dbg_imem_wdata, dbg_imem_rdata;
  logic [3:0]  dbg_imem_be;
  logic [RAM_ADDR_WIDTH-1:0] dbg_imem_addr;
  logic        irq_external;
  logic        irq_kf;            // v2.1: kf_accel step done (axil_intc source 4)
  // v2.1: the DMA's streams to / from kf_accel (DMA MODE = DMA, TARGET = 1); tied off without EN_KF
  logic [31:0] kmm_tdata, ksm_tdata;
  logic        kmm_tlast, kmm_tvalid, kmm_tready, ksm_tlast, ksm_tvalid, ksm_tready;
  logic        kf_dma_sel, kf_dma_idle;

  rv32i_core #(.INIT_HEX(INIT_HEX), .DINIT_HEX(DINIT_HEX), .RAM_ADDR_WIDTH(RAM_ADDR_WIDTH),
               .TRAP_MODE(PRECISE != 0 ? "precise" : "halt"), .EN_M(EN_M), .EN_C(EN_C),
               .EN_DMA_PORT((EN_DMA != 0 || EN_DEBUG != 0) ? 1 : 0), .DMA_COHERENCY(DMA_COHERENCY), .EN_DEBUG(EN_DEBUG)) u_core (
      .clk(clk_cpu), .rst_n(cpu_rst_n),
      .mmio_req(mmio_req), .mmio_wr_en(mmio_wr_en), .mmio_addr(mmio_addr), .mmio_wdata(mmio_wdata),
      .mmio_rdata(mmio_rdata), .mmio_ready(mmio_ready),
      // bus error: err_valid is registered in the bridge's DONE cycle, the same cycle as mmio_ready
      // (the core's contract); in halt mode the core ignores it, as it ignores the interrupt inputs
      .mmio_err(err_valid),
      .irq_software(irq_software), .irq_timer(irq_timer), .irq_external(irq_external), .mtime(mtime),
      .halted(halted), .halt_cause(halt_cause), .halt_pc(halt_pc), .halt_inst(halt_inst),
      .s_axi_awid(k_awid), .s_axi_awaddr(k_awaddr), .s_axi_awlen(k_awlen), .s_axi_awsize(k_awsize),
      .s_axi_awburst(k_awburst), .s_axi_awvalid(k_awvalid), .s_axi_awready(k_awready),
      .s_axi_wdata(k_wdata), .s_axi_wstrb(k_wstrb), .s_axi_wlast(k_wlast), .s_axi_wvalid(k_wvalid),
      .s_axi_wready(k_wready), .s_axi_bid(k_bid), .s_axi_bresp(k_bresp), .s_axi_bvalid(k_bvalid),
      .s_axi_bready(k_bready), .s_axi_arid(k_arid), .s_axi_araddr(k_araddr), .s_axi_arlen(k_arlen),
      .s_axi_arsize(k_arsize), .s_axi_arburst(k_arburst), .s_axi_arvalid(k_arvalid), .s_axi_arready(k_arready),
      .s_axi_rid(k_rid), .s_axi_rdata(k_rdata), .s_axi_rresp(k_rresp), .s_axi_rlast(k_rlast),
      .s_axi_rvalid(k_rvalid), .s_axi_rready(k_rready),
      // v2.3 debug port (rv_debug spec 9.1): driven by rv_debug_top, or constant 0 without EN_DEBUG
      .dbg_halt_req(dbg_halt_req), .dbg_resume_req(dbg_resume_req), .dbg_halted(dbg_halted),
      .dbg_resume_ack(dbg_resume_ack), .dbg_reg_req(dbg_reg_req), .dbg_reg_we(dbg_reg_we), .dbg_reg_no(dbg_reg_no),
      .dbg_reg_wdata(dbg_reg_wdata), .dbg_reg_ack(dbg_reg_ack), .dbg_reg_err(dbg_reg_err),
      .dbg_reg_rdata(dbg_reg_rdata), .dbg_imem_en(dbg_imem_en), .dbg_imem_we(dbg_imem_we),
      .dbg_imem_be(dbg_imem_be), .dbg_imem_addr(dbg_imem_addr), .dbg_imem_wdata(dbg_imem_wdata),
      .dbg_imem_rdata(dbg_imem_rdata));

  // ------------------------------------------------------------ the bridge
  logic [31:0] br_awaddr, br_wdata, br_araddr, br_rdata;
  logic [2:0]  br_awprot, br_arprot;
  logic [3:0]  br_wstrb;
  logic [1:0]  br_bresp, br_rresp;
  logic        br_awvalid, br_awready, br_wvalid, br_wready, br_bvalid, br_bready;
  logic        br_arvalid, br_arready, br_rvalid, br_rready;
  logic        err_write;
  logic [1:0]  err_resp;
  logic [31:0] err_addr;

  mmio2axil u_bridge (
      .clk(clk_cpu), .rst_n(cpu_rst_n),
      .mmio_req(mmio_req), .mmio_wr_en(mmio_wr_en), .mmio_addr(mmio_addr), .mmio_wdata(mmio_wdata),
      .mmio_rdata(mmio_rdata), .mmio_ready(mmio_ready),
      .m_axil_awaddr(br_awaddr), .m_axil_awprot(br_awprot), .m_axil_awvalid(br_awvalid), .m_axil_awready(br_awready),
      .m_axil_wdata(br_wdata), .m_axil_wstrb(br_wstrb), .m_axil_wvalid(br_wvalid), .m_axil_wready(br_wready),
      .m_axil_bresp(br_bresp), .m_axil_bvalid(br_bvalid), .m_axil_bready(br_bready),
      .m_axil_araddr(br_araddr), .m_axil_arprot(br_arprot), .m_axil_arvalid(br_arvalid), .m_axil_arready(br_arready),
      .m_axil_rdata(br_rdata), .m_axil_rresp(br_rresp), .m_axil_rvalid(br_rvalid), .m_axil_rready(br_rready),
      .err_valid(err_valid), .err_resp(err_resp), .err_addr(err_addr), .err_write(err_write));


  // ------------------------------------------------------------ v2.3 debug (rv_debug)
  // a_* is the interconnect's master side: the CPU bridge alone (EN_DEBUG = 0) or axil_arb2's output
  logic [31:0] a_awaddr;
  logic [2:0] a_awprot;
  logic a_awvalid;
  logic a_awready;
  logic [31:0] a_wdata;
  logic [3:0] a_wstrb;
  logic a_wvalid;
  logic a_wready;
  logic [1:0] a_bresp;
  logic a_bvalid;
  logic a_bready;
  logic [31:0] a_araddr;
  logic [2:0] a_arprot;
  logic a_arvalid;
  logic a_arready;
  logic [31:0] a_rdata;
  logic [1:0] a_rresp;
  logic a_rvalid;
  logic a_rready;
  generate
    if (EN_DEBUG != 0) begin : g_debug
      logic dbg_rst_n;
      rst_sync #(.STAGES(SYNC_STAGES)) u_rst_dbg (.clk(clk_cpu), .arst_n(ext_rst_n), .rst_n(dbg_rst_n));
      // the debugger's two bus masters (rv_debug sba_router)
      logic [31:0] q_awaddr, q_wdata, q_araddr, q_rdata, l_awaddr, l_wdata, l_araddr, l_rdata;
      logic [3:0]  q_wstrb, l_wstrb;
      logic [1:0]  q_bresp, q_rresp, l_bresp, l_rresp;
      logic        q_awvalid, q_awready, q_wvalid, q_wready, q_bvalid, q_bready, q_arvalid, q_arready, q_rvalid, q_rready;
      logic        l_awvalid, l_awready, l_wvalid, l_wready, l_bvalid, l_bready, l_arvalid, l_arready, l_rvalid, l_rready;

      rv_debug_top #(.IDCODE(JTAG_IDCODE), .DTM_IDLE(DTM_IDLE), .RAM_ADDR_WIDTH(RAM_ADDR_WIDTH),
                     .SYNC_STAGES(SYNC_STAGES)) u_debug (
          .tck(tck), .tms(tms), .tdi(tdi), .trst_n(trst_n), .tdo(tdo),
          .ext_rst_n(ext_rst_n), .clk(clk_cpu), .rst_n(dbg_rst_n),
          .halt_req(dbg_halt_req), .resume_req(dbg_resume_req), .hart_halted(dbg_halted),
          .hart_resume_ack(dbg_resume_ack), .hart_unavail(!cpu_rst_n),
          .reg_req(dbg_reg_req), .reg_we(dbg_reg_we), .reg_no(dbg_reg_no), .reg_wdata(dbg_reg_wdata),
          .reg_ack(dbg_reg_ack), .reg_err(dbg_reg_err), .reg_rdata(dbg_reg_rdata), .ndmreset(ndmreset),
          .imem_en(dbg_imem_en), .imem_we(dbg_imem_we), .imem_be(dbg_imem_be), .imem_addr(dbg_imem_addr),
          .imem_wdata(dbg_imem_wdata), .imem_rdata(dbg_imem_rdata),
          .m_axi_awaddr(q_awaddr), .m_axi_awvalid(q_awvalid), .m_axi_awready(q_awready), .m_axi_wdata(q_wdata),
          .m_axi_wstrb(q_wstrb), .m_axi_wvalid(q_wvalid), .m_axi_wready(q_wready), .m_axi_bresp(q_bresp),
          .m_axi_bvalid(q_bvalid), .m_axi_bready(q_bready), .m_axi_araddr(q_araddr), .m_axi_arvalid(q_arvalid),
          .m_axi_arready(q_arready), .m_axi_rdata(q_rdata), .m_axi_rresp(q_rresp), .m_axi_rvalid(q_rvalid),
          .m_axi_rready(q_rready),
          .m_axil_awaddr(l_awaddr), .m_axil_awvalid(l_awvalid), .m_axil_awready(l_awready), .m_axil_wdata(l_wdata),
          .m_axil_wstrb(l_wstrb), .m_axil_wvalid(l_wvalid), .m_axil_wready(l_wready), .m_axil_bresp(l_bresp),
          .m_axil_bvalid(l_bvalid), .m_axil_bready(l_bready), .m_axil_araddr(l_araddr), .m_axil_arvalid(l_arvalid),
          .m_axil_arready(l_arready), .m_axil_rdata(l_rdata), .m_axil_rresp(l_rresp), .m_axil_rvalid(l_rvalid),
          .m_axil_rready(l_rready));

      // MMIO: M0 = the CPU bridge, M1 = the debugger
      logic [31:0] x_awaddr [2];
      logic [2:0] x_awprot [2];
      logic x_awvalid [2];
      logic x_awready [2];
      logic [31:0] x_wdata [2];
      logic [3:0] x_wstrb [2];
      logic x_wvalid [2];
      logic x_wready [2];
      logic [1:0] x_bresp [2];
      logic x_bvalid [2];
      logic x_bready [2];
      logic [31:0] x_araddr [2];
      logic [2:0] x_arprot [2];
      logic x_arvalid [2];
      logic x_arready [2];
      logic [31:0] x_rdata [2];
      logic [1:0] x_rresp [2];
      logic x_rvalid [2];
      logic x_rready [2];
      assign x_awaddr[0] = br_awaddr; assign x_awaddr[1] = l_awaddr;
      assign x_awprot[0] = br_awprot; assign x_awprot[1] = 3'b000;
      assign x_awvalid[0] = br_awvalid; assign x_awvalid[1] = l_awvalid;
      assign br_awready = x_awready[0]; assign l_awready = x_awready[1];
      assign x_wdata[0] = br_wdata; assign x_wdata[1] = l_wdata;
      assign x_wstrb[0] = br_wstrb; assign x_wstrb[1] = l_wstrb;
      assign x_wvalid[0] = br_wvalid; assign x_wvalid[1] = l_wvalid;
      assign br_wready = x_wready[0]; assign l_wready = x_wready[1];
      assign br_bresp = x_bresp[0]; assign l_bresp = x_bresp[1];
      assign br_bvalid = x_bvalid[0]; assign l_bvalid = x_bvalid[1];
      assign x_bready[0] = br_bready; assign x_bready[1] = l_bready;
      assign x_araddr[0] = br_araddr; assign x_araddr[1] = l_araddr;
      assign x_arprot[0] = br_arprot; assign x_arprot[1] = 3'b000;
      assign x_arvalid[0] = br_arvalid; assign x_arvalid[1] = l_arvalid;
      assign br_arready = x_arready[0]; assign l_arready = x_arready[1];
      assign br_rdata = x_rdata[0]; assign l_rdata = x_rdata[1];
      assign br_rresp = x_rresp[0]; assign l_rresp = x_rresp[1];
      assign br_rvalid = x_rvalid[0]; assign l_rvalid = x_rvalid[1];
      assign x_rready[0] = br_rready; assign x_rready[1] = l_rready;
      axil_arb2 u_mmio_arb (
          .clk(clk_cpu), .rst_n(dbg_rst_n),
          .s_awaddr(x_awaddr), .s_awprot(x_awprot), .s_awvalid(x_awvalid), .s_awready(x_awready), .s_wdata(x_wdata), .s_wstrb(x_wstrb), .s_wvalid(x_wvalid), .s_wready(x_wready), .s_bresp(x_bresp), .s_bvalid(x_bvalid), .s_bready(x_bready), .s_araddr(x_araddr), .s_arprot(x_arprot), .s_arvalid(x_arvalid), .s_arready(x_arready), .s_rdata(x_rdata), .s_rresp(x_rresp), .s_rvalid(x_rvalid), .s_rready(x_rready),
          .m_awaddr(a_awaddr), .m_awprot(a_awprot), .m_awvalid(a_awvalid), .m_awready(a_awready), .m_wdata(a_wdata), .m_wstrb(a_wstrb), .m_wvalid(a_wvalid), .m_wready(a_wready), .m_bresp(a_bresp), .m_bvalid(a_bvalid), .m_bready(a_bready), .m_araddr(a_araddr), .m_arprot(a_arprot), .m_arvalid(a_arvalid), .m_arready(a_arready), .m_rdata(a_rdata), .m_rresp(a_rresp), .m_rvalid(a_rvalid), .m_rready(a_rready));

      // data RAM: M0 = the DMA / crossbar side (c_*), M1 = the debugger (single beats, ID 0)
      if (EN_DMA != 0) begin : g_ram_arb
        logic [1:0] y_awid [2];
        logic [31:0] y_awaddr [2];
        logic [7:0] y_awlen [2];
        logic [2:0] y_awsize [2];
        logic [1:0] y_awburst [2];
        logic y_awvalid [2];
        logic y_awready [2];
        logic [31:0] y_wdata [2];
        logic [3:0] y_wstrb [2];
        logic y_wlast [2];
        logic y_wvalid [2];
        logic y_wready [2];
        logic [1:0] y_bid [2];
        logic [1:0] y_bresp [2];
        logic y_bvalid [2];
        logic y_bready [2];
        logic [1:0] y_arid [2];
        logic [31:0] y_araddr [2];
        logic [7:0] y_arlen [2];
        logic [2:0] y_arsize [2];
        logic [1:0] y_arburst [2];
        logic y_arvalid [2];
        logic y_arready [2];
        logic [1:0] y_rid [2];
        logic [31:0] y_rdata [2];
        logic [1:0] y_rresp [2];
        logic y_rlast [2];
        logic y_rvalid [2];
        logic y_rready [2];
        assign y_awid[0] = c_awid; assign y_awid[1] = 2'b00;
        assign y_awaddr[0] = c_awaddr; assign y_awaddr[1] = q_awaddr;
        assign y_awlen[0] = c_awlen; assign y_awlen[1] = 8'd0;
        assign y_awsize[0] = c_awsize; assign y_awsize[1] = 3'd2;
        assign y_awburst[0] = c_awburst; assign y_awburst[1] = 2'b01;
        assign y_awvalid[0] = c_awvalid; assign y_awvalid[1] = q_awvalid;
        assign c_awready = y_awready[0]; assign q_awready = y_awready[1];
        assign y_wdata[0] = c_wdata; assign y_wdata[1] = q_wdata;
        assign y_wstrb[0] = c_wstrb; assign y_wstrb[1] = q_wstrb;
        assign y_wlast[0] = c_wlast; assign y_wlast[1] = 1'b1;
        assign y_wvalid[0] = c_wvalid; assign y_wvalid[1] = q_wvalid;
        assign c_wready = y_wready[0]; assign q_wready = y_wready[1];
        assign c_bid = y_bid[0];
        assign c_bresp = y_bresp[0]; assign q_bresp = y_bresp[1];
        assign c_bvalid = y_bvalid[0]; assign q_bvalid = y_bvalid[1];
        assign y_bready[0] = c_bready; assign y_bready[1] = q_bready;
        assign y_arid[0] = c_arid; assign y_arid[1] = 2'b00;
        assign y_araddr[0] = c_araddr; assign y_araddr[1] = q_araddr;
        assign y_arlen[0] = c_arlen; assign y_arlen[1] = 8'd0;
        assign y_arsize[0] = c_arsize; assign y_arsize[1] = 3'd2;
        assign y_arburst[0] = c_arburst; assign y_arburst[1] = 2'b01;
        assign y_arvalid[0] = c_arvalid; assign y_arvalid[1] = q_arvalid;
        assign c_arready = y_arready[0]; assign q_arready = y_arready[1];
        assign c_rid = y_rid[0];
        assign c_rdata = y_rdata[0]; assign q_rdata = y_rdata[1];
        assign c_rresp = y_rresp[0]; assign q_rresp = y_rresp[1];
        assign c_rlast = y_rlast[0];
        assign c_rvalid = y_rvalid[0]; assign q_rvalid = y_rvalid[1];
        assign y_rready[0] = c_rready; assign y_rready[1] = q_rready;
        axi4_arb2 #(.ID_W(2)) u_ram_arb (
            .clk(clk_cpu), .rst_n(dbg_rst_n),
            .s_awid(y_awid), .s_awaddr(y_awaddr), .s_awlen(y_awlen), .s_awsize(y_awsize), .s_awburst(y_awburst), .s_awvalid(y_awvalid), .s_awready(y_awready), .s_wdata(y_wdata), .s_wstrb(y_wstrb), .s_wlast(y_wlast), .s_wvalid(y_wvalid), .s_wready(y_wready), .s_bid(y_bid), .s_bresp(y_bresp), .s_bvalid(y_bvalid), .s_bready(y_bready), .s_arid(y_arid), .s_araddr(y_araddr), .s_arlen(y_arlen), .s_arsize(y_arsize), .s_arburst(y_arburst), .s_arvalid(y_arvalid), .s_arready(y_arready), .s_rid(y_rid), .s_rdata(y_rdata), .s_rresp(y_rresp), .s_rlast(y_rlast), .s_rvalid(y_rvalid), .s_rready(y_rready),
            .m_awid(k_awid), .m_awaddr(k_awaddr), .m_awlen(k_awlen), .m_awsize(k_awsize), .m_awburst(k_awburst), .m_awvalid(k_awvalid), .m_awready(k_awready), .m_wdata(k_wdata), .m_wstrb(k_wstrb), .m_wlast(k_wlast), .m_wvalid(k_wvalid), .m_wready(k_wready), .m_bid(k_bid), .m_bresp(k_bresp), .m_bvalid(k_bvalid), .m_bready(k_bready), .m_arid(k_arid), .m_araddr(k_araddr), .m_arlen(k_arlen), .m_arsize(k_arsize), .m_arburst(k_arburst), .m_arvalid(k_arvalid), .m_arready(k_arready), .m_rid(k_rid), .m_rdata(k_rdata), .m_rresp(k_rresp), .m_rlast(k_rlast), .m_rvalid(k_rvalid), .m_rready(k_rready));
      end else begin : g_ram_direct
        // no DMA: the debugger is the port's only master (c_* stays unused and answered with 0)
        assign k_awid = 2'b00;
        assign k_awaddr = q_awaddr;
        assign k_awlen = 8'd0;
        assign k_awsize = 3'd2;
        assign k_awburst = 2'b01;
        assign k_awvalid = q_awvalid;
        assign q_awready = k_awready;
        assign c_awready = '0;
        assign k_wdata = q_wdata;
        assign k_wstrb = q_wstrb;
        assign k_wlast = 1'b1;
        assign k_wvalid = q_wvalid;
        assign q_wready = k_wready;
        assign c_wready = '0;
        assign c_bid = '0;
        assign q_bresp = k_bresp;
        assign c_bresp = '0;
        assign q_bvalid = k_bvalid;
        assign c_bvalid = '0;
        assign k_bready = q_bready;
        assign k_arid = 2'b00;
        assign k_araddr = q_araddr;
        assign k_arlen = 8'd0;
        assign k_arsize = 3'd2;
        assign k_arburst = 2'b01;
        assign k_arvalid = q_arvalid;
        assign q_arready = k_arready;
        assign c_arready = '0;
        assign c_rid = '0;
        assign q_rdata = k_rdata;
        assign c_rdata = '0;
        assign q_rresp = k_rresp;
        assign c_rresp = '0;
        assign c_rlast = '0;
        assign q_rvalid = k_rvalid;
        assign c_rvalid = '0;
        assign k_rready = q_rready;
      end
    end else begin : g_no_debug
      assign tdo = 1'b0;
      assign ndmreset = 1'b0;
      assign {dbg_halt_req, dbg_resume_req, dbg_reg_req, dbg_reg_we, dbg_reg_no, dbg_reg_wdata} = '0;
      assign {dbg_imem_en, dbg_imem_we, dbg_imem_be, dbg_imem_addr, dbg_imem_wdata} = '0;
      assign a_awaddr = br_awaddr;
      assign a_awprot = br_awprot;
      assign a_awvalid = br_awvalid;
      assign br_awready = a_awready;
      assign a_wdata = br_wdata;
      assign a_wstrb = br_wstrb;
      assign a_wvalid = br_wvalid;
      assign br_wready = a_wready;
      assign br_bresp = a_bresp;
      assign br_bvalid = a_bvalid;
      assign a_bready = br_bready;
      assign a_araddr = br_araddr;
      assign a_arprot = br_arprot;
      assign a_arvalid = br_arvalid;
      assign br_arready = a_arready;
      assign br_rdata = a_rdata;
      assign br_rresp = a_rresp;
      assign br_rvalid = a_rvalid;
      assign a_rready = br_rready;
      assign k_awid = c_awid;
      assign k_awaddr = c_awaddr;
      assign k_awlen = c_awlen;
      assign k_awsize = c_awsize;
      assign k_awburst = c_awburst;
      assign k_awvalid = c_awvalid;
      assign c_awready = k_awready;
      assign k_wdata = c_wdata;
      assign k_wstrb = c_wstrb;
      assign k_wlast = c_wlast;
      assign k_wvalid = c_wvalid;
      assign c_wready = k_wready;
      assign c_bid = k_bid;
      assign c_bresp = k_bresp;
      assign c_bvalid = k_bvalid;
      assign k_bready = c_bready;
      assign k_arid = c_arid;
      assign k_araddr = c_araddr;
      assign k_arlen = c_arlen;
      assign k_arsize = c_arsize;
      assign k_arburst = c_arburst;
      assign k_arvalid = c_arvalid;
      assign c_arready = k_arready;
      assign c_rid = k_rid;
      assign c_rdata = k_rdata;
      assign c_rresp = k_rresp;
      assign c_rlast = k_rlast;
      assign c_rvalid = k_rvalid;
      assign k_rready = c_rready;
      wire logic unused_dbg = &{1'b0, tck, tms, tdi, trst_n, dbg_halted, dbg_resume_ack, dbg_reg_ack, dbg_reg_err,
                                 dbg_reg_rdata, dbg_imem_rdata};
    end
  endgenerate

  // ------------------------------------------------------- the interconnect
  logic [N-1:0][31:0] s_awaddr, s_wdata, s_araddr, s_rdata;
  logic [N-1:0][2:0]  s_awprot, s_arprot;
  logic [N-1:0][3:0]  s_wstrb;
  logic [N-1:0][1:0]  s_bresp, s_rresp;
  logic [N-1:0]       s_awvalid, s_awready, s_wvalid, s_wready, s_bvalid, s_bready;
  logic [N-1:0]       s_arvalid, s_arready, s_rvalid, s_rready;
  logic               wdt_event, orphan_event;
  logic [$clog2(N+1)-1:0] evt_slave;

  axil_interconnect #(.N_SLAVES(N), .BASE(BASE), .MASK(MASK), .WDT_CYCLES(WDT_CYCLES)) u_icn (
      .clk(clk_cpu), .rst_n(cpu_rst_n),
      .s_axil_awaddr(a_awaddr), .s_axil_awprot(a_awprot), .s_axil_awvalid(a_awvalid), .s_axil_awready(a_awready),
      .s_axil_wdata(a_wdata), .s_axil_wstrb(a_wstrb), .s_axil_wvalid(a_wvalid), .s_axil_wready(a_wready),
      .s_axil_bresp(a_bresp), .s_axil_bvalid(a_bvalid), .s_axil_bready(a_bready),
      .s_axil_araddr(a_araddr), .s_axil_arprot(a_arprot), .s_axil_arvalid(a_arvalid), .s_axil_arready(a_arready),
      .s_axil_rdata(a_rdata), .s_axil_rresp(a_rresp), .s_axil_rvalid(a_rvalid), .s_axil_rready(a_rready),
      .m_axil_awaddr(s_awaddr), .m_axil_awprot(s_awprot), .m_axil_awvalid(s_awvalid), .m_axil_awready(s_awready),
      .m_axil_wdata(s_wdata), .m_axil_wstrb(s_wstrb), .m_axil_wvalid(s_wvalid), .m_axil_wready(s_wready),
      .m_axil_bresp(s_bresp), .m_axil_bvalid(s_bvalid), .m_axil_bready(s_bready),
      .m_axil_araddr(s_araddr), .m_axil_arprot(s_arprot), .m_axil_arvalid(s_arvalid), .m_axil_arready(s_arready),
      .m_axil_rdata(s_rdata), .m_axil_rresp(s_rresp), .m_axil_rvalid(s_rvalid), .m_axil_rready(s_rready),
      .wdt_event(wdt_event), .orphan_event(orphan_event), .evt_slave(evt_slave));

  // --------------------------------------------------------- [0] SPI master
  axil_spi u_spi (
      .clk(clk_cpu), .rst_n(cpu_rst_n),
      .s_axil_awaddr(s_awaddr[0][3:0]), .s_axil_awprot(s_awprot[0]), .s_axil_awvalid(s_awvalid[0]),
      .s_axil_awready(s_awready[0]), .s_axil_wdata(s_wdata[0]), .s_axil_wstrb(s_wstrb[0]),
      .s_axil_wvalid(s_wvalid[0]), .s_axil_wready(s_wready[0]), .s_axil_bresp(s_bresp[0]),
      .s_axil_bvalid(s_bvalid[0]), .s_axil_bready(s_bready[0]), .s_axil_araddr(s_araddr[0][3:0]),
      .s_axil_arprot(s_arprot[0]), .s_axil_arvalid(s_arvalid[0]), .s_axil_arready(s_arready[0]),
      .s_axil_rdata(s_rdata[0]), .s_axil_rresp(s_rresp[0]), .s_axil_rvalid(s_rvalid[0]),
      .s_axil_rready(s_rready[0]),
      .spi_miso(spi_miso), .spi_mosi(spi_mosi), .spi_sclk(spi_sclk), .spi_cs_n(spi_cs_n));

  // ------------------------------------------- [1] FFT control via axil_cdc
  logic [7:0]  f_awaddr, f_araddr;
  logic [2:0]  f_awprot, f_arprot;
  logic [31:0] f_wdata, f_rdata;
  logic [3:0]  f_wstrb;
  logic [1:0]  f_bresp, f_rresp;
  logic        f_awvalid, f_awready, f_wvalid, f_wready, f_bvalid, f_bready, f_arvalid, f_arready, f_rvalid, f_rready;

  axil_cdc #(.ADDR_W(8), .FIFO_ADDR_W(CDC_ADDR_W), .SYNC_STAGES(SYNC_STAGES)) u_cdc (
      .s_clk(clk_cpu), .s_rst_n(cpu_rst_n),
      .s_axil_awaddr(s_awaddr[1][7:0]), .s_axil_awprot(s_awprot[1]), .s_axil_awvalid(s_awvalid[1]),
      .s_axil_awready(s_awready[1]), .s_axil_wdata(s_wdata[1]), .s_axil_wstrb(s_wstrb[1]),
      .s_axil_wvalid(s_wvalid[1]), .s_axil_wready(s_wready[1]), .s_axil_bresp(s_bresp[1]),
      .s_axil_bvalid(s_bvalid[1]), .s_axil_bready(s_bready[1]), .s_axil_araddr(s_araddr[1][7:0]),
      .s_axil_arprot(s_arprot[1]), .s_axil_arvalid(s_arvalid[1]), .s_axil_arready(s_arready[1]),
      .s_axil_rdata(s_rdata[1]), .s_axil_rresp(s_rresp[1]), .s_axil_rvalid(s_rvalid[1]),
      .s_axil_rready(s_rready[1]),
      .m_clk(clk_dsp), .m_rst_n(dsp_rst_n),
      .m_axil_awaddr(f_awaddr), .m_axil_awprot(f_awprot), .m_axil_awvalid(f_awvalid), .m_axil_awready(f_awready),
      .m_axil_wdata(f_wdata), .m_axil_wstrb(f_wstrb), .m_axil_wvalid(f_wvalid), .m_axil_wready(f_wready),
      .m_axil_bresp(f_bresp), .m_axil_bvalid(f_bvalid), .m_axil_bready(f_bready),
      .m_axil_araddr(f_araddr), .m_axil_arprot(f_arprot), .m_axil_arvalid(f_arvalid), .m_axil_arready(f_arready),
      .m_axil_rdata(f_rdata), .m_axil_rresp(f_rresp), .m_axil_rvalid(f_rvalid), .m_axil_rready(f_rready));

  // ------------------------------------------- [2] TX port and TX FIFO
  logic             tx_tvalid, tx_tready, tx_tlast;
  logic [31:0]      tx_tdata;
  logic [TX_ADDR_W:0] tx_wr_level, tx_rd_level;
  logic             fi_tvalid, fi_tready, fi_tlast;
  logic [31:0]      fi_tdata;

  axil2axis_tx #(.DEPTH(1 << TX_ADDR_W), .LEVEL_W(TX_ADDR_W + 1)) u_tx (
      .clk(clk_cpu), .rst_n(cpu_rst_n),
      .s_axil_awaddr(s_awaddr[2][3:0]), .s_axil_awprot(s_awprot[2]), .s_axil_awvalid(s_awvalid[2]),
      .s_axil_awready(s_awready[2]), .s_axil_wdata(s_wdata[2]), .s_axil_wstrb(s_wstrb[2]),
      .s_axil_wvalid(s_wvalid[2]), .s_axil_wready(s_wready[2]), .s_axil_bresp(s_bresp[2]),
      .s_axil_bvalid(s_bvalid[2]), .s_axil_bready(s_bready[2]), .s_axil_araddr(s_araddr[2][3:0]),
      .s_axil_arprot(s_arprot[2]), .s_axil_arvalid(s_arvalid[2]), .s_axil_arready(s_arready[2]),
      .s_axil_rdata(s_rdata[2]), .s_axil_rresp(s_rresp[2]), .s_axil_rvalid(s_rvalid[2]),
      .s_axil_rready(s_rready[2]),
      .m_axis_tvalid(tx_tvalid), .m_axis_tready(tx_tready), .m_axis_tdata(tx_tdata), .m_axis_tlast(tx_tlast),
      .wr_level(tx_wr_level));

  // TX FIFO input: the PIO port, or (EN_DMA) whichever of PIO / MM2S the router selects
  logic             tf_tvalid, tf_tready, tf_tlast;
  logic [31:0]      tf_tdata;

  axis_async_fifo #(.DATA_WIDTH(32), .ADDR_WIDTH(TX_ADDR_W), .SYNC_STAGES(SYNC_STAGES), .HAS_TLAST(1),
                    .EN_LEVEL(1)) u_tx_fifo (
      .wr_clk(clk_cpu), .wr_rst_n(cpu_rst_n), .s_axis_tvalid(tf_tvalid), .s_axis_tready(tf_tready),
      .s_axis_tdata(tf_tdata), .s_axis_tlast(tf_tlast), .wr_level(tx_wr_level),
      .rd_clk(clk_dsp), .rd_rst_n(dsp_rst_n), .m_axis_tvalid(fi_tvalid), .m_axis_tready(fi_tready),
      .m_axis_tdata(fi_tdata), .m_axis_tlast(fi_tlast), .rd_level(tx_rd_level));

  // --------------------------------------------------------------- the FFT
  logic             fo_tvalid, fo_tready, fo_tlast;
  logic [31:0]      fo_tdata;

  fft_top #(.LOG2_N(LOG2_N)) u_fft (
      .clk(clk_dsp), .rst_n(dsp_rst_n),
      .s_axis_tvalid(fi_tvalid), .s_axis_tready(fi_tready), .s_axis_tdata(fi_tdata), .s_axis_tlast(fi_tlast),
      .m_axis_tvalid(fo_tvalid), .m_axis_tready(fo_tready), .m_axis_tdata(fo_tdata), .m_axis_tlast(fo_tlast),
      .s_axil_awaddr(f_awaddr), .s_axil_awprot(f_awprot), .s_axil_awvalid(f_awvalid), .s_axil_awready(f_awready),
      .s_axil_wdata(f_wdata), .s_axil_wstrb(f_wstrb), .s_axil_wvalid(f_wvalid), .s_axil_wready(f_wready),
      .s_axil_bresp(f_bresp), .s_axil_bvalid(f_bvalid), .s_axil_bready(f_bready),
      .s_axil_araddr(f_araddr), .s_axil_arprot(f_arprot), .s_axil_arvalid(f_arvalid), .s_axil_arready(f_arready),
      .s_axil_rdata(f_rdata), .s_axil_rresp(f_rresp), .s_axil_rvalid(f_rvalid), .s_axil_rready(f_rready));

  // ------------------------------------------- [3] RX FIFO and RX port
  logic             rx_tvalid, rx_tready, rx_tlast;   // the PIO RX port's input
  logic [31:0]      rx_tdata;
  logic             rf_tvalid, rf_tready, rf_tlast;   // the RX FIFO's output
  logic [31:0]      rf_tdata;
  logic [RX_ADDR_W:0] rx_wr_level, rx_rd_level;

  // Fault-injection hook (simulation only, never defined for synthesis): the
  // system fault campaign swaps this FIFO's core for a Project 1 variant
`ifdef SOC_RX_FIFO_FAULT
  axis_fault_fifo #(.DATA_WIDTH(32), .ADDR_WIDTH(RX_ADDR_W), .SYNC_STAGES(SYNC_STAGES), .HAS_TLAST(1),
                    .EN_LEVEL(1), .KIND(`SOC_RX_FIFO_FAULT)) u_rx_fifo (
`else
  axis_async_fifo #(.DATA_WIDTH(32), .ADDR_WIDTH(RX_ADDR_W), .SYNC_STAGES(SYNC_STAGES), .HAS_TLAST(1),
                    .EN_LEVEL(1)) u_rx_fifo (
`endif
      .wr_clk(clk_dsp), .wr_rst_n(dsp_rst_n), .s_axis_tvalid(fo_tvalid), .s_axis_tready(fo_tready),
      .s_axis_tdata(fo_tdata), .s_axis_tlast(fo_tlast), .wr_level(rx_wr_level),
      .rd_clk(clk_cpu), .rd_rst_n(cpu_rst_n), .m_axis_tvalid(rf_tvalid), .m_axis_tready(rf_tready),
      .m_axis_tdata(rf_tdata), .m_axis_tlast(rf_tlast), .rd_level(rx_rd_level));

  axis2axil_rx #(.LEVEL_W(RX_ADDR_W + 1)) u_rx (
      .clk(clk_cpu), .rst_n(cpu_rst_n),
      .s_axil_awaddr(s_awaddr[3][3:0]), .s_axil_awprot(s_awprot[3]), .s_axil_awvalid(s_awvalid[3]),
      .s_axil_awready(s_awready[3]), .s_axil_wdata(s_wdata[3]), .s_axil_wstrb(s_wstrb[3]),
      .s_axil_wvalid(s_wvalid[3]), .s_axil_wready(s_wready[3]), .s_axil_bresp(s_bresp[3]),
      .s_axil_bvalid(s_bvalid[3]), .s_axil_bready(s_bready[3]), .s_axil_araddr(s_araddr[3][3:0]),
      .s_axil_arprot(s_arprot[3]), .s_axil_arvalid(s_arvalid[3]), .s_axil_arready(s_arready[3]),
      .s_axil_rdata(s_rdata[3]), .s_axil_rresp(s_rresp[3]), .s_axil_rvalid(s_rvalid[3]),
      .s_axil_rready(s_rready[3]),
      .s_axis_tvalid(rx_tvalid), .s_axis_tready(rx_tready), .s_axis_tdata(rx_tdata), .s_axis_tlast(rx_tlast),
      .rd_level(rx_rd_level));

  // ------------------------------------------------------------ [4] timer
  axil_timer #(.LEVEL_W(16), .WDT_LIMIT(32'(WDT_CYCLES))) u_timer (
      .clk(clk_cpu), .rst_n(cpu_rst_n),
      .s_axil_awaddr(s_awaddr[4][5:0]), .s_axil_awprot(s_awprot[4]), .s_axil_awvalid(s_awvalid[4]),
      .s_axil_awready(s_awready[4]), .s_axil_wdata(s_wdata[4]), .s_axil_wstrb(s_wstrb[4]),
      .s_axil_wvalid(s_wvalid[4]), .s_axil_wready(s_wready[4]), .s_axil_bresp(s_bresp[4]),
      .s_axil_bvalid(s_bvalid[4]), .s_axil_bready(s_bready[4]), .s_axil_araddr(s_araddr[4][5:0]),
      .s_axil_arprot(s_arprot[4]), .s_axil_arvalid(s_arvalid[4]), .s_axil_arready(s_arready[4]),
      .s_axil_rdata(s_rdata[4]), .s_axil_rresp(s_rresp[4]), .s_axil_rvalid(s_rvalid[4]),
      .s_axil_rready(s_rready[4]),
      .err_valid(err_valid), .err_resp(err_resp), .err_addr(err_addr), .err_write(err_write),
      .wdt_event(wdt_event), .orphan_event(orphan_event),
      .tx_level(16'(tx_wr_level)), .rx_level(16'(rx_rd_level)),
      .test_we(test_we), .test_value(test_value), .console_we(console_we), .console_char(console_char));

  // --------------------------------------------- [5] / [6] CLINT (precise core only)
  generate
    if (PRECISE != 0) begin : g_clint
      axil_clint u_clint (
          .clk(clk_cpu), .rst_n(cpu_rst_n),
          .s_axil_awaddr(s_awaddr[CLINT_IX][15:0]), .s_axil_awprot(s_awprot[CLINT_IX]),
          .s_axil_awvalid(s_awvalid[CLINT_IX]), .s_axil_awready(s_awready[CLINT_IX]),
          .s_axil_wdata(s_wdata[CLINT_IX]), .s_axil_wstrb(s_wstrb[CLINT_IX]), .s_axil_wvalid(s_wvalid[CLINT_IX]),
          .s_axil_wready(s_wready[CLINT_IX]), .s_axil_bresp(s_bresp[CLINT_IX]), .s_axil_bvalid(s_bvalid[CLINT_IX]),
          .s_axil_bready(s_bready[CLINT_IX]), .s_axil_araddr(s_araddr[CLINT_IX][15:0]),
          .s_axil_arprot(s_arprot[CLINT_IX]), .s_axil_arvalid(s_arvalid[CLINT_IX]),
          .s_axil_arready(s_arready[CLINT_IX]), .s_axil_rdata(s_rdata[CLINT_IX]), .s_axil_rresp(s_rresp[CLINT_IX]),
          .s_axil_rvalid(s_rvalid[CLINT_IX]), .s_axil_rready(s_rready[CLINT_IX]),
          .irq_software(irq_software), .irq_timer(irq_timer), .mtime(mtime));
      /* verilator lint_off UNUSEDSIGNAL */
      logic unused_clint;
      assign unused_clint = ^{s_awaddr[CLINT_IX][31:16], s_araddr[CLINT_IX][31:16]};
      /* verilator lint_on UNUSEDSIGNAL */
    end else begin : g_no_clint
      assign irq_software = 1'b0;
      assign irq_timer    = 1'b0;
      assign mtime        = 64'h0;
    end
  endgenerate

  // ------------------------- v2.0: [5] intc, [7] DMA, stream routers (EN_DMA)
  generate
    if (EN_DMA != 0) begin : g_dma
      logic irq_mm2s, irq_s2mm, irq_dma_err, mode_dma, mode_target, tx_idle, rx_idle;
      logic [31:0] mmf_tdata, smf_tdata;      // the DMA's streams on the FFT side of the target switch
      logic        mmf_tlast, mmf_tvalid, mmf_tready, smf_tlast, smf_tvalid, smf_tready;
      logic [31:0] mm_tdata;
      logic        mm_tlast, mm_tvalid, mm_tready;
      logic [31:0] sm_tdata;
      logic        sm_tlast, sm_tvalid, sm_tready;

      axil_intc #(.N_SRC(4)) u_intc (
          .clk(clk_cpu), .rst_n(cpu_rst_n),
          .s_axil_awaddr(s_awaddr[5][3:0]), .s_axil_awprot(s_awprot[5]), .s_axil_awvalid(s_awvalid[5]),
          .s_axil_awready(s_awready[5]), .s_axil_wdata(s_wdata[5]), .s_axil_wstrb(s_wstrb[5]),
          .s_axil_wvalid(s_wvalid[5]), .s_axil_wready(s_wready[5]), .s_axil_bresp(s_bresp[5]),
          .s_axil_bvalid(s_bvalid[5]), .s_axil_bready(s_bready[5]), .s_axil_araddr(s_araddr[5][3:0]),
          .s_axil_arprot(s_arprot[5]), .s_axil_arvalid(s_arvalid[5]), .s_axil_arready(s_arready[5]),
          .s_axil_rdata(s_rdata[5]), .s_axil_rresp(s_rresp[5]), .s_axil_rvalid(s_rvalid[5]),
          .s_axil_rready(s_rready[5]),
          .src({irq_kf, irq_dma_err, irq_s2mm, irq_mm2s}), .irq(irq_external));

      axi4_dma #(.EN_TARGET(EN_KF)) u_dma (
          .clk(clk_cpu), .rst_n(cpu_rst_n),
          .s_axil_awaddr(s_awaddr[7][7:0]), .s_axil_awprot(s_awprot[7]), .s_axil_awvalid(s_awvalid[7]),
          .s_axil_awready(s_awready[7]), .s_axil_wdata(s_wdata[7]), .s_axil_wstrb(s_wstrb[7]),
          .s_axil_wvalid(s_wvalid[7]), .s_axil_wready(s_wready[7]), .s_axil_bresp(s_bresp[7]),
          .s_axil_bvalid(s_bvalid[7]), .s_axil_bready(s_bready[7]), .s_axil_araddr(s_araddr[7][7:0]),
          .s_axil_arprot(s_arprot[7]), .s_axil_arvalid(s_arvalid[7]), .s_axil_arready(s_arready[7]),
          .s_axil_rdata(s_rdata[7]), .s_axil_rresp(s_rresp[7]), .s_axil_rvalid(s_rvalid[7]),
          .s_axil_rready(s_rready[7]),
          .m_axi_awid(d_awid), .m_axi_awaddr(d_awaddr), .m_axi_awlen(d_awlen), .m_axi_awsize(d_awsize),
          .m_axi_awburst(d_awburst), .m_axi_awvalid(d_awvalid), .m_axi_awready(d_awready),
          .m_axi_wdata(d_wdata), .m_axi_wstrb(d_wstrb), .m_axi_wlast(d_wlast), .m_axi_wvalid(d_wvalid),
          .m_axi_wready(d_wready), .m_axi_bid(d_bid), .m_axi_bresp(d_bresp), .m_axi_bvalid(d_bvalid),
          .m_axi_bready(d_bready), .m_axi_arid(d_arid), .m_axi_araddr(d_araddr), .m_axi_arlen(d_arlen),
          .m_axi_arsize(d_arsize), .m_axi_arburst(d_arburst), .m_axi_arvalid(d_arvalid),
          .m_axi_arready(d_arready), .m_axi_rid(d_rid), .m_axi_rdata(d_rdata), .m_axi_rresp(d_rresp),
          .m_axi_rlast(d_rlast), .m_axi_rvalid(d_rvalid), .m_axi_rready(d_rready),
          .m_axis_tdata(mm_tdata), .m_axis_tlast(mm_tlast), .m_axis_tvalid(mm_tvalid), .m_axis_tready(mm_tready),
          .s_axis_tdata(sm_tdata), .s_axis_tlast(sm_tlast), .s_axis_tvalid(sm_tvalid), .s_axis_tready(sm_tready),
          .irq_mm2s_done(irq_mm2s), .irq_s2mm_done(irq_s2mm), .irq_error(irq_dma_err),
          .mode_dma(mode_dma), .mode_target(mode_target), .route_idle(tx_idle && rx_idle && kf_dma_idle));

      // v2.1 target switch: MM2S / S2MM to the FFT's routers (TARGET 0) or to kf_accel (TARGET 1). Without
      // EN_KF, mode_target is 0 and kf_accel's ready is 0, and this is the v2.0 wiring.
      assign {mmf_tdata, mmf_tlast} = {mm_tdata, mm_tlast};
      assign mmf_tvalid = mm_tvalid && !mode_target;
      assign {kmm_tdata, kmm_tlast} = {mm_tdata, mm_tlast};
      assign kmm_tvalid = mm_tvalid && mode_target;
      assign mm_tready  = mode_target ? kmm_tready : mmf_tready;
      assign {sm_tdata, sm_tlast, sm_tvalid} = mode_target ? {ksm_tdata, ksm_tlast, ksm_tvalid}
                                                           : {smf_tdata, smf_tlast, smf_tvalid};
      assign smf_tready = sm_tready && !mode_target;
      assign ksm_tready = sm_tready && mode_target;
      assign kf_dma_sel = mode_dma && mode_target;

      axis_route_tx u_route_tx (
          .clk(clk_cpu), .rst_n(cpu_rst_n), .sel(mode_dma && !mode_target),
          .s0_tdata(tx_tdata), .s0_tlast(tx_tlast), .s0_tvalid(tx_tvalid), .s0_tready(tx_tready),
          .s1_tdata(mmf_tdata), .s1_tlast(mmf_tlast), .s1_tvalid(mmf_tvalid), .s1_tready(mmf_tready),
          .m_tdata(tf_tdata), .m_tlast(tf_tlast), .m_tvalid(tf_tvalid), .m_tready(tf_tready), .idle(tx_idle));
      axis_route_rx u_route_rx (
          .clk(clk_cpu), .rst_n(cpu_rst_n), .sel(mode_dma && !mode_target),
          .s_tdata(rf_tdata), .s_tlast(rf_tlast), .s_tvalid(rf_tvalid), .s_tready(rf_tready),
          .m0_tdata(rx_tdata), .m0_tlast(rx_tlast), .m0_tvalid(rx_tvalid), .m0_tready(rx_tready),
          .m1_tdata(smf_tdata), .m1_tlast(smf_tlast), .m1_tvalid(smf_tvalid), .m1_tready(smf_tready),
          .idle(rx_idle));
      /* verilator lint_off UNUSEDSIGNAL */
      logic unused_dma;
      assign unused_dma = ^{s_awaddr[5][31:4], s_araddr[5][31:4], s_awaddr[7][31:8], s_araddr[7][31:8]};
      /* verilator lint_on UNUSEDSIGNAL */
    end else begin : g_no_dma
      assign irq_external = 1'b0;
      assign {kmm_tdata, kmm_tlast, kmm_tvalid, ksm_tready, kf_dma_sel} = '0;
      /* verilator lint_off UNUSEDSIGNAL */   // no intc and no DMA: kf_accel's lines end here (EN_KF needs EN_DMA)
      logic unused_kf_lines;
      assign unused_kf_lines = ^{irq_kf, ksm_tdata, ksm_tlast, ksm_tvalid, kmm_tready, kf_dma_idle};
      /* verilator lint_on UNUSEDSIGNAL */
      assign {tf_tdata, tf_tlast, tf_tvalid} = {tx_tdata, tx_tlast, tx_tvalid};
      assign tx_tready = tf_tready;
      assign {rx_tdata, rx_tlast, rx_tvalid} = {rf_tdata, rf_tlast, rf_tvalid};
      assign rf_tready = rx_tready;
      assign {d_awid, d_awaddr, d_awlen, d_awsize, d_awburst, d_awvalid} = '0;
      assign {d_wdata, d_wstrb, d_wlast, d_wvalid, d_bready} = '0;
      assign {d_arid, d_araddr, d_arlen, d_arsize, d_arburst, d_arvalid, d_rready} = '0;
      /* verilator lint_off UNUSEDSIGNAL */
      logic unused_dma;
      assign unused_dma = ^{d_awready, d_wready, d_bid, d_bresp, d_bvalid, d_arready, d_rid, d_rdata, d_rresp,
                            d_rlast, d_rvalid};
      /* verilator lint_on UNUSEDSIGNAL */
    end
  endgenerate

  // ---------------------- v2.1: [8]-[10] kf_accel and its stream ports, [11] plant_io (EN_KF)
  generate
    if (EN_KF != 0) begin : g_kf
      kf_subsys #(.W(18), .LANES(4), .DEPTH(256), .FIFO_DEPTH(16)) u_kf (
          .clk(clk_cpu), .rst_n(cpu_rst_n),
          .s_kf_axil_awaddr(s_awaddr[8][13:0]), .s_kf_axil_awprot(s_awprot[8]), .s_kf_axil_awvalid(s_awvalid[8]),
          .s_kf_axil_awready(s_awready[8]), .s_kf_axil_wdata(s_wdata[8]), .s_kf_axil_wstrb(s_wstrb[8]),
          .s_kf_axil_wvalid(s_wvalid[8]), .s_kf_axil_wready(s_wready[8]), .s_kf_axil_bresp(s_bresp[8]),
          .s_kf_axil_bvalid(s_bvalid[8]), .s_kf_axil_bready(s_bready[8]), .s_kf_axil_araddr(s_araddr[8][13:0]),
          .s_kf_axil_arprot(s_arprot[8]), .s_kf_axil_arvalid(s_arvalid[8]), .s_kf_axil_arready(s_arready[8]),
          .s_kf_axil_rdata(s_rdata[8]), .s_kf_axil_rresp(s_rresp[8]), .s_kf_axil_rvalid(s_rvalid[8]),
          .s_kf_axil_rready(s_rready[8]),
          .s_tx_axil_awaddr(s_awaddr[9][3:0]), .s_tx_axil_awprot(s_awprot[9]), .s_tx_axil_awvalid(s_awvalid[9]),
          .s_tx_axil_awready(s_awready[9]), .s_tx_axil_wdata(s_wdata[9]), .s_tx_axil_wstrb(s_wstrb[9]),
          .s_tx_axil_wvalid(s_wvalid[9]), .s_tx_axil_wready(s_wready[9]), .s_tx_axil_bresp(s_bresp[9]),
          .s_tx_axil_bvalid(s_bvalid[9]), .s_tx_axil_bready(s_bready[9]), .s_tx_axil_araddr(s_araddr[9][3:0]),
          .s_tx_axil_arprot(s_arprot[9]), .s_tx_axil_arvalid(s_arvalid[9]), .s_tx_axil_arready(s_arready[9]),
          .s_tx_axil_rdata(s_rdata[9]), .s_tx_axil_rresp(s_rresp[9]), .s_tx_axil_rvalid(s_rvalid[9]),
          .s_tx_axil_rready(s_rready[9]),
          .s_rx_axil_awaddr(s_awaddr[10][3:0]), .s_rx_axil_awprot(s_awprot[10]), .s_rx_axil_awvalid(s_awvalid[10]),
          .s_rx_axil_awready(s_awready[10]), .s_rx_axil_wdata(s_wdata[10]), .s_rx_axil_wstrb(s_wstrb[10]),
          .s_rx_axil_wvalid(s_wvalid[10]), .s_rx_axil_wready(s_wready[10]), .s_rx_axil_bresp(s_bresp[10]),
          .s_rx_axil_bvalid(s_bvalid[10]), .s_rx_axil_bready(s_bready[10]), .s_rx_axil_araddr(s_araddr[10][3:0]),
          .s_rx_axil_arprot(s_arprot[10]), .s_rx_axil_arvalid(s_arvalid[10]), .s_rx_axil_arready(s_arready[10]),
          .s_rx_axil_rdata(s_rdata[10]), .s_rx_axil_rresp(s_rresp[10]), .s_rx_axil_rvalid(s_rvalid[10]),
          .s_rx_axil_rready(s_rready[10]),
          .dma_sel(kf_dma_sel), .s_dma_tdata(kmm_tdata), .s_dma_tlast(kmm_tlast), .s_dma_tvalid(kmm_tvalid),
          .s_dma_tready(kmm_tready), .m_dma_tdata(ksm_tdata), .m_dma_tlast(ksm_tlast), .m_dma_tvalid(ksm_tvalid),
          .m_dma_tready(ksm_tready), .dma_idle(kf_dma_idle),
          .irq(irq_kf));
`ifdef SOC_PLANT_IO
      // simulation only (docs/kf_integration.md section 5): the cart-pole plant on the bus
      plant_io u_plant (
          .clk(clk_cpu), .rst_n(cpu_rst_n),
          .s_axil_awaddr(s_awaddr[11][15:0]), .s_axil_awprot(s_awprot[11]), .s_axil_awvalid(s_awvalid[11]),
          .s_axil_awready(s_awready[11]), .s_axil_wdata(s_wdata[11]), .s_axil_wstrb(s_wstrb[11]),
          .s_axil_wvalid(s_wvalid[11]), .s_axil_wready(s_wready[11]), .s_axil_bresp(s_bresp[11]),
          .s_axil_bvalid(s_bvalid[11]), .s_axil_bready(s_bready[11]), .s_axil_araddr(s_araddr[11][15:0]),
          .s_axil_arprot(s_arprot[11]), .s_axil_arvalid(s_arvalid[11]), .s_axil_arready(s_arready[11]),
          .s_axil_rdata(s_rdata[11]), .s_axil_rresp(s_rresp[11]), .s_axil_rvalid(s_rvalid[11]),
          .s_axil_rready(s_rready[11]));
`endif
      /* verilator lint_off UNUSEDSIGNAL */
      logic unused_kf;
      assign unused_kf = ^{s_awaddr[8][31:14], s_araddr[8][31:14], s_awaddr[9][31:4], s_araddr[9][31:4],
                           s_awaddr[10][31:4], s_araddr[10][31:4]};
      /* verilator lint_on UNUSEDSIGNAL */
    end else begin : g_no_kf
      assign irq_kf = 1'b0;
      assign {kmm_tready, ksm_tdata, ksm_tlast, ksm_tvalid} = '0;
      assign kf_dma_idle = 1'b1;
      /* verilator lint_off UNUSEDSIGNAL */
      logic unused_kf_dma;
      assign unused_kf_dma = ^{kmm_tdata, kmm_tlast, kmm_tvalid, ksm_tready, kf_dma_sel};
      /* verilator lint_on UNUSEDSIGNAL */
    end
  endgenerate

  // ------------ v2.2: [C] / [W] SDRAM controller, CPU window bridge, crossbar (EN_SDRAM)
  generate
    if (EN_SDRAM != 0) begin : g_sdram
      // crossbar: master 0 = the DMA, master 1 = the window bridge (master IDs 1 bit); slave 0 = the core's
      // data-RAM port, slave 1 = the controller (slave IDs {master, ID}: 2 bits, the RAM port's width)
      logic [0:0]  x_awid [2], x_bid [2], x_arid [2], x_rid [2];
      logic [31:0] x_awaddr [2], x_wdata [2], x_araddr [2], x_rdata [2];
      logic [7:0]  x_awlen [2], x_arlen [2];
      logic [2:0]  x_awsize [2], x_arsize [2];
      logic [1:0]  x_awburst [2], x_arburst [2], x_bresp [2], x_rresp [2];
      logic [3:0]  x_wstrb [2];
      logic        x_awvalid [2], x_awready [2], x_wvalid [2], x_wready [2], x_wlast [2], x_bvalid [2], x_bready [2];
      logic        x_arvalid [2], x_arready [2], x_rvalid [2], x_rready [2], x_rlast [2];
      logic [1:0]  y_awid [2], y_bid [2], y_arid [2], y_rid [2];
      logic [31:0] y_awaddr [2], y_wdata [2], y_araddr [2], y_rdata [2];
      logic [7:0]  y_awlen [2], y_arlen [2];
      logic [2:0]  y_awsize [2], y_arsize [2];
      logic [1:0]  y_awburst [2], y_arburst [2], y_bresp [2], y_rresp [2];
      logic [3:0]  y_wstrb [2];
      logic        y_awvalid [2], y_awready [2], y_wvalid [2], y_wready [2], y_wlast [2], y_bvalid [2], y_bready [2];
      logic        y_arvalid [2], y_arready [2], y_rvalid [2], y_rready [2], y_rlast [2];

      // master 0: the DMA. It drives constant IDs (reads 0, writes 1), so bit 1 of its 2-bit port is always 0
      // and only bit 0 enters the crossbar (checked below in simulation)
      assign x_awid[0] = d_awid[0:0];  assign x_awaddr[0] = d_awaddr;  assign x_awlen[0] = d_awlen;
      assign x_awsize[0] = d_awsize;   assign x_awburst[0] = d_awburst; assign x_awvalid[0] = d_awvalid;
      assign d_awready = x_awready[0];
      assign x_wdata[0] = d_wdata;     assign x_wstrb[0] = d_wstrb;    assign x_wlast[0] = d_wlast;
      assign x_wvalid[0] = d_wvalid;   assign d_wready = x_wready[0];
      assign d_bid = {1'b0, x_bid[0]}; assign d_bresp = x_bresp[0];  assign d_bvalid = x_bvalid[0];
      assign x_bready[0] = d_bready;
      assign x_arid[0] = d_arid[0:0];  assign x_araddr[0] = d_araddr;  assign x_arlen[0] = d_arlen;
      assign x_arsize[0] = d_arsize;   assign x_arburst[0] = d_arburst; assign x_arvalid[0] = d_arvalid;
      assign d_arready = x_arready[0];
      assign d_rid = {1'b0, x_rid[0]}; assign d_rdata = x_rdata[0];  assign d_rresp = x_rresp[0];
      assign d_rlast = x_rlast[0];     assign d_rvalid = x_rvalid[0]; assign x_rready[0] = d_rready;
`ifndef SYNTHESIS
      always_ff @(posedge clk_cpu)
        if (cpu_rst_n && ((d_awvalid && d_awid[1]) || (d_arvalid && d_arid[1])))
          $display("[ASSERT] soc_top: DMA ID bit 1 set (the crossbar carries only bit 0)");
`endif

      // master 1: the CPU's window, AXI4-Lite [W] -> single-beat AXI4
      axil2axi4 #(.ID_W(1)) u_win (
          .clk(clk_cpu), .rst_n(cpu_rst_n),
          .s_axil_awaddr(s_awaddr[SD_W_IX]), .s_axil_awprot(s_awprot[SD_W_IX]), .s_axil_awvalid(s_awvalid[SD_W_IX]),
          .s_axil_awready(s_awready[SD_W_IX]), .s_axil_wdata(s_wdata[SD_W_IX]), .s_axil_wstrb(s_wstrb[SD_W_IX]),
          .s_axil_wvalid(s_wvalid[SD_W_IX]), .s_axil_wready(s_wready[SD_W_IX]), .s_axil_bresp(s_bresp[SD_W_IX]),
          .s_axil_bvalid(s_bvalid[SD_W_IX]), .s_axil_bready(s_bready[SD_W_IX]), .s_axil_araddr(s_araddr[SD_W_IX]),
          .s_axil_arprot(s_arprot[SD_W_IX]), .s_axil_arvalid(s_arvalid[SD_W_IX]), .s_axil_arready(s_arready[SD_W_IX]),
          .s_axil_rdata(s_rdata[SD_W_IX]), .s_axil_rresp(s_rresp[SD_W_IX]), .s_axil_rvalid(s_rvalid[SD_W_IX]),
          .s_axil_rready(s_rready[SD_W_IX]),
          .m_axi_awid(x_awid[1]), .m_axi_awaddr(x_awaddr[1]), .m_axi_awlen(x_awlen[1]), .m_axi_awsize(x_awsize[1]),
          .m_axi_awburst(x_awburst[1]), .m_axi_awvalid(x_awvalid[1]), .m_axi_awready(x_awready[1]),
          .m_axi_wdata(x_wdata[1]), .m_axi_wstrb(x_wstrb[1]), .m_axi_wlast(x_wlast[1]), .m_axi_wvalid(x_wvalid[1]),
          .m_axi_wready(x_wready[1]), .m_axi_bid(x_bid[1]), .m_axi_bresp(x_bresp[1]), .m_axi_bvalid(x_bvalid[1]),
          .m_axi_bready(x_bready[1]), .m_axi_arid(x_arid[1]), .m_axi_araddr(x_araddr[1]), .m_axi_arlen(x_arlen[1]),
          .m_axi_arsize(x_arsize[1]), .m_axi_arburst(x_arburst[1]), .m_axi_arvalid(x_arvalid[1]),
          .m_axi_arready(x_arready[1]), .m_axi_rid(x_rid[1]), .m_axi_rdata(x_rdata[1]), .m_axi_rresp(x_rresp[1]),
          .m_axi_rlast(x_rlast[1]), .m_axi_rvalid(x_rvalid[1]), .m_axi_rready(x_rready[1]));

      axi4_xbar #(.NM(2), .NS(2), .ID_W(1), .SLV_BASE({32'h9000_0000, 32'h0001_0000}),
                  .SLV_MASK({32'hF000_0000, 32'hFFFF_C000})) u_xbar (
          .clk(clk_cpu), .rst_n(cpu_rst_n),
          .s_awid(x_awid), .s_awaddr(x_awaddr), .s_awlen(x_awlen), .s_awsize(x_awsize), .s_awburst(x_awburst),
          .s_awvalid(x_awvalid), .s_awready(x_awready), .s_wdata(x_wdata), .s_wstrb(x_wstrb), .s_wlast(x_wlast),
          .s_wvalid(x_wvalid), .s_wready(x_wready), .s_bid(x_bid), .s_bresp(x_bresp), .s_bvalid(x_bvalid),
          .s_bready(x_bready), .s_arid(x_arid), .s_araddr(x_araddr), .s_arlen(x_arlen), .s_arsize(x_arsize),
          .s_arburst(x_arburst), .s_arvalid(x_arvalid), .s_arready(x_arready), .s_rid(x_rid), .s_rdata(x_rdata),
          .s_rresp(x_rresp), .s_rlast(x_rlast), .s_rvalid(x_rvalid), .s_rready(x_rready),
          .m_awid(y_awid), .m_awaddr(y_awaddr), .m_awlen(y_awlen), .m_awsize(y_awsize), .m_awburst(y_awburst),
          .m_awvalid(y_awvalid), .m_awready(y_awready), .m_wdata(y_wdata), .m_wstrb(y_wstrb), .m_wlast(y_wlast),
          .m_wvalid(y_wvalid), .m_wready(y_wready), .m_bid(y_bid), .m_bresp(y_bresp), .m_bvalid(y_bvalid),
          .m_bready(y_bready), .m_arid(y_arid), .m_araddr(y_araddr), .m_arlen(y_arlen), .m_arsize(y_arsize),
          .m_arburst(y_arburst), .m_arvalid(y_arvalid), .m_arready(y_arready), .m_rid(y_rid), .m_rdata(y_rdata),
          .m_rresp(y_rresp), .m_rlast(y_rlast), .m_rvalid(y_rvalid), .m_rready(y_rready));

      // slave 0: the core's data-RAM port
      assign c_awid = y_awid[0];       assign c_awaddr = y_awaddr[0];   assign c_awlen = y_awlen[0];
      assign c_awsize = y_awsize[0];   assign c_awburst = y_awburst[0]; assign c_awvalid = y_awvalid[0];
      assign y_awready[0] = c_awready;
      assign c_wdata = y_wdata[0];     assign c_wstrb = y_wstrb[0];     assign c_wlast = y_wlast[0];
      assign c_wvalid = y_wvalid[0];   assign y_wready[0] = c_wready;
      assign y_bid[0] = c_bid;         assign y_bresp[0] = c_bresp;     assign y_bvalid[0] = c_bvalid;
      assign c_bready = y_bready[0];
      assign c_arid = y_arid[0];       assign c_araddr = y_araddr[0];   assign c_arlen = y_arlen[0];
      assign c_arsize = y_arsize[0];   assign c_arburst = y_arburst[0]; assign c_arvalid = y_arvalid[0];
      assign y_arready[0] = c_arready;
      assign y_rid[0] = c_rid;         assign y_rdata[0] = c_rdata;     assign y_rresp[0] = c_rresp;
      assign y_rlast[0] = c_rlast;     assign y_rvalid[0] = c_rvalid;   assign c_rready = y_rready[0];

      // slave 1: the SDRAM controller, its registers on [C]
      sdram_ctrl_top #(.DQ_WIDTH(SDRAM_DQ), .ID_W(2), .BASE(32'h9000_0000),
                       .TIMING_RST((SDRAM_GRADE == "7E") ? sdram_pkg::TIMING_7E_125 : sdram_pkg::TIMING_6A_125)) u_sdram (
          .clk(clk_cpu), .rst_n(cpu_rst_n),
          .s_axi_awid(y_awid[1]), .s_axi_awaddr(y_awaddr[1]), .s_axi_awlen(y_awlen[1]), .s_axi_awsize(y_awsize[1]),
          .s_axi_awburst(y_awburst[1]), .s_axi_awvalid(y_awvalid[1]), .s_axi_awready(y_awready[1]),
          .s_axi_wdata(y_wdata[1]), .s_axi_wstrb(y_wstrb[1]), .s_axi_wlast(y_wlast[1]), .s_axi_wvalid(y_wvalid[1]),
          .s_axi_wready(y_wready[1]), .s_axi_bid(y_bid[1]), .s_axi_bresp(y_bresp[1]), .s_axi_bvalid(y_bvalid[1]),
          .s_axi_bready(y_bready[1]), .s_axi_arid(y_arid[1]), .s_axi_araddr(y_araddr[1]), .s_axi_arlen(y_arlen[1]),
          .s_axi_arsize(y_arsize[1]), .s_axi_arburst(y_arburst[1]), .s_axi_arvalid(y_arvalid[1]),
          .s_axi_arready(y_arready[1]), .s_axi_rid(y_rid[1]), .s_axi_rdata(y_rdata[1]), .s_axi_rresp(y_rresp[1]),
          .s_axi_rlast(y_rlast[1]), .s_axi_rvalid(y_rvalid[1]), .s_axi_rready(y_rready[1]),
          .s_axil_awaddr(s_awaddr[SD_C_IX][7:0]), .s_axil_awvalid(s_awvalid[SD_C_IX]),
          .s_axil_awready(s_awready[SD_C_IX]), .s_axil_wdata(s_wdata[SD_C_IX]), .s_axil_wstrb(s_wstrb[SD_C_IX]),
          .s_axil_wvalid(s_wvalid[SD_C_IX]), .s_axil_wready(s_wready[SD_C_IX]), .s_axil_bresp(s_bresp[SD_C_IX]),
          .s_axil_bvalid(s_bvalid[SD_C_IX]), .s_axil_bready(s_bready[SD_C_IX]),
          .s_axil_araddr(s_araddr[SD_C_IX][7:0]), .s_axil_arvalid(s_arvalid[SD_C_IX]),
          .s_axil_arready(s_arready[SD_C_IX]), .s_axil_rdata(s_rdata[SD_C_IX]), .s_axil_rresp(s_rresp[SD_C_IX]),
          .s_axil_rvalid(s_rvalid[SD_C_IX]), .s_axil_rready(s_rready[SD_C_IX]),
          .sdram_clk(sdram_clk), .sdram_cke(sdram_cke), .sdram_cs_n(sdram_cs_n), .sdram_ras_n(sdram_ras_n),
          .sdram_cas_n(sdram_cas_n), .sdram_we_n(sdram_we_n), .sdram_ba(sdram_ba), .sdram_a(sdram_a),
          .sdram_dqm(sdram_dqm), .sdram_dq(sdram_dq));
      /* verilator lint_off UNUSEDSIGNAL */
      logic unused_sdram;
      assign unused_sdram = ^{s_awaddr[SD_C_IX][31:8], s_araddr[SD_C_IX][31:8], s_awprot[SD_C_IX],
                              s_arprot[SD_C_IX], d_awid[1], d_arid[1]};
      /* verilator lint_on UNUSEDSIGNAL */
    end else begin : g_no_sdram
      // v2.1: the DMA's master is point-to-point to the core's data-RAM port
      assign {c_awid, c_awaddr, c_awlen, c_awsize, c_awburst, c_awvalid} =
             {d_awid, d_awaddr, d_awlen, d_awsize, d_awburst, d_awvalid};
      assign {c_wdata, c_wstrb, c_wlast, c_wvalid, c_bready} = {d_wdata, d_wstrb, d_wlast, d_wvalid, d_bready};
      assign {c_arid, c_araddr, c_arlen, c_arsize, c_arburst, c_arvalid, c_rready} =
             {d_arid, d_araddr, d_arlen, d_arsize, d_arburst, d_arvalid, d_rready};
      assign {d_awready, d_wready, d_bid, d_bresp, d_bvalid} = {c_awready, c_wready, c_bid, c_bresp, c_bvalid};
      assign {d_arready, d_rid, d_rdata, d_rresp, d_rlast, d_rvalid} =
             {c_arready, c_rid, c_rdata, c_rresp, c_rlast, c_rvalid};
      // the SDRAM pins, inactive: no clock, CKE low, CS# high (deselected), DQM high, DQ released
      assign {sdram_clk, sdram_cke} = 2'b00;
      assign {sdram_cs_n, sdram_ras_n, sdram_cas_n, sdram_we_n} = 4'hF;
      assign {sdram_ba, sdram_a} = '0;
      assign sdram_dqm = '1;
      assign sdram_dq = 'z;
    end
  endgenerate

  /* verilator lint_off UNUSEDSIGNAL */
  logic unused;
  assign unused = ^{halt_inst, evt_slave, tx_rd_level, rx_wr_level, s_awaddr[2][31:4], s_araddr[2][31:4],
                    s_awaddr[0][31:4], s_araddr[0][31:4], s_awaddr[1][31:8], s_araddr[1][31:8],
                    s_awaddr[3][31:4], s_araddr[3][31:4], s_awaddr[4][31:6], s_araddr[4][31:6]};
  /* verilator lint_on UNUSEDSIGNAL */
endmodule

`default_nettype wire
