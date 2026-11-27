// fpga_top_sdram_dbg.sv -- fpga_top_sdram with the v2.3 JTAG debug module built in (rv_fft_soc v2.3,
// Project 8 Phase 7, implementation only): soc_top EN_DEBUG = 1 and five JTAG pins (tck, tms, tdi, trst_n in,
// tdo out) for a probe such as an FTDI FT2232H cable. Everything else is fpga_top_sdram.sv unchanged (that
// file stays as it was, so the published v2.2 build keeps its meaning); constraints_jtag.xdc adds the TCK
// clock and the crossings. The notes below are fpga_top_sdram.sv's.
//
// As fpga_top: one MMCM makes clk_cpu and clk_dsp from 100 MHz; ext_rst_n = button AND locked; firmware in
// the RAM initial value; status pins keep the CPU and the timer from being optimised away.
//
// The SDRAM clock. The controller launches every pin from IOB flops on the rising edge of clk_cpu and
// captures DQ on the rising edge (sdram_phy.sv). The device clock is a third MMCM output, forwarded through
// an ODDR. The controller's Micron simulation (deps/sdram_ctrl, postmortem T18) models the relation at the
// device's pins with zero I/O delay: the device edge 6.5 ns after the controller's, a pin launched at edge E
// registered by the device between edges E and E+1, read data captured at the second clk_cpu edge after the
// device edge that launched it. On the FPGA the forwarded clock's path to its pin (BUFG, ODDR, output buffer)
// is about 2 ns longer than a data pin's (the build reports' clock skew), so the MMCM phase is set that much
// earlier: 202.5 degrees, 4.5 ns at 125 MHz. The first builds used 292.5 degrees (6.5 ns, the simulation's
// number taken directly) and failed the read setup by 0.88 ns and the output hold by 0.18 ns; 2 ns earlier
// balances the four pin slacks (constraints_sdram.xdc checks them against the data sheet), and the capture
// edges stay the ones the simulation uses, which the multicycle constraint fixes.

`default_nettype none

module fpga_top_sdram_dbg #(
  parameter        INIT_HEX  = "fw.hex",
  parameter        DINIT_HEX = "fw.data.hex",
  parameter real   M         = 10.0,
  parameter int    D_CPU     = 8,          // integer here: the SDRAM clock output divides by the same
  parameter int    D_DSP     = 4,
  parameter int    SDRAM_DQ  = 16,
  parameter int    GRADE_7E  = 0,          // 1: -7E parts (an integer: a quoted string generic is fragile in -tclargs)
  parameter real   SDRAM_PHASE = 202.5     // degrees of clk_cpu: 4.5 ns at 125 MHz (see above)
) (
  input  wire logic                  sys_clk,    // 100 MHz
  input  wire logic                  btn_rst_n,
  input  wire logic                  tck,        // JTAG (rv_debug spec 4): TCK up to 30 MHz (constraints_jtag.xdc)
  input  wire logic                  tms,
  input  wire logic                  tdi,
  input  wire logic                  trst_n,     // optional on the probe: tie high on the board if absent
  output logic                       tdo,
  input  wire logic                  spi_miso,
  output logic                       spi_mosi,
  output logic                       spi_sclk,
  output logic                       spi_cs_n,
  output logic                       led_halted,
  output logic                       led_pass,
  output logic                       sdram_clk,
  output logic                       sdram_cke,
  output logic                       sdram_cs_n,
  output logic                       sdram_ras_n,
  output logic                       sdram_cas_n,
  output logic                       sdram_we_n,
  output logic [1:0]                 sdram_ba,
  output logic [12:0]                sdram_a,
  output logic [SDRAM_DQ/8-1:0]      sdram_dqm,
  inout  wire  [SDRAM_DQ-1:0]        sdram_dq
);
  logic clk_fb, clk_cpu_mmcm, clk_dsp_mmcm, clk_sd_mmcm, clk_cpu, clk_dsp, clk_sd, locked;

  MMCME2_BASE #(
      .CLKIN1_PERIOD   (10.0),
      .CLKFBOUT_MULT_F (M),
      .DIVCLK_DIVIDE   (1),
      .CLKOUT0_DIVIDE_F(real'(D_CPU)),
      .CLKOUT1_DIVIDE  (D_DSP),
      .CLKOUT2_DIVIDE  (D_CPU),
      .CLKOUT2_PHASE   (SDRAM_PHASE)
  ) u_mmcm (
      .CLKIN1(sys_clk), .CLKFBIN(clk_fb), .CLKFBOUT(clk_fb), .CLKFBOUTB(),
      .CLKOUT0(clk_cpu_mmcm), .CLKOUT0B(), .CLKOUT1(clk_dsp_mmcm), .CLKOUT1B(),
      .CLKOUT2(clk_sd_mmcm), .CLKOUT2B(), .CLKOUT3(), .CLKOUT3B(), .CLKOUT4(), .CLKOUT5(), .CLKOUT6(),
      .LOCKED(locked), .PWRDWN(1'b0), .RST(1'b0));

  BUFG u_bufg_cpu (.I(clk_cpu_mmcm), .O(clk_cpu));
  BUFG u_bufg_dsp (.I(clk_dsp_mmcm), .O(clk_dsp));
  BUFG u_bufg_sd  (.I(clk_sd_mmcm),  .O(clk_sd));

  // the forwarded device clock: an ODDR in the clock pin's IOB (D1 = 1, D2 = 0 reproduces clk_sd)
  ODDR #(.DDR_CLK_EDGE("SAME_EDGE"), .INIT(1'b0), .SRTYPE("SYNC")) u_oddr_clk (
      .Q(sdram_clk), .C(clk_sd), .CE(1'b1), .D1(1'b1), .D2(1'b0), .R(1'b0), .S(1'b0));

  logic        halted, test_we, console_we;
  logic [3:0]  halt_cause;
  logic [31:0] halt_pc, test_value;
  logic [7:0]  console_char;
  logic        soc_sdram_clk;            // soc_top's copy of clk_cpu for simulation; replaced by the ODDR here

  soc_top #(.INIT_HEX(INIT_HEX), .DINIT_HEX(DINIT_HEX), .PRECISE(1), .EN_M(1), .EN_C(0), .EN_DMA(1), .EN_KF(1),
            .EN_SDRAM(1), .SDRAM_DQ(SDRAM_DQ), .SDRAM_GRADE(GRADE_7E ? "7E" : "6A"), .EN_DEBUG(1)) u_soc (
      .clk_cpu(clk_cpu), .clk_dsp(clk_dsp), .ext_rst_n(btn_rst_n && locked),
      .spi_miso(spi_miso), .spi_mosi(spi_mosi), .spi_sclk(spi_sclk), .spi_cs_n(spi_cs_n),
      .halted(halted), .halt_cause(halt_cause), .halt_pc(halt_pc),
      .test_we(test_we), .test_value(test_value), .console_we(console_we), .console_char(console_char),
      .tck(tck), .tms(tms), .tdi(tdi), .trst_n(trst_n), .tdo(tdo),
      .sdram_clk(soc_sdram_clk), .sdram_cke(sdram_cke), .sdram_cs_n(sdram_cs_n), .sdram_ras_n(sdram_ras_n),
      .sdram_cas_n(sdram_cas_n), .sdram_we_n(sdram_we_n), .sdram_ba(sdram_ba), .sdram_a(sdram_a),
      .sdram_dqm(sdram_dqm), .sdram_dq(sdram_dq));

  always_ff @(posedge clk_cpu) begin
    if (!locked) led_pass <= 1'b0;
    else if (test_we && test_value == 32'h600D_C0DE) led_pass <= 1'b1;
  end
  assign led_halted = halted;
endmodule

`default_nettype wire
