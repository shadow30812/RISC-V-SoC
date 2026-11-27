// fpga_top.sv -- Kintex-7 wrapper for soc_top (Phase 10, implementation only).
//
// One MMCM makes both clocks from a 100 MHz input:
//   VCO = 100 MHz * M, clk_cpu = VCO / D_CPU, clk_dsp = VCO / D_DSP
// They share the MMCM and are therefore related, but the design treats them
// as unrelated (docs/architecture.md section 9; constraints.xdc bounds every
// crossing explicitly, with no clock-group exception).
// ext_rst_n = button AND MMCM locked: both domains stay in reset until their
// clocks are stable (rst_sync releases each one synchronously).
// The firmware image is the RAM initial value (INIT_HEX / DINIT_HEX).
// Outputs: SPI, and two status pins (halted, firmware PASS) so the CPU, the
// timer's TEST register and the FFT path are not optimised away.

`default_nettype none

module fpga_top #(
  parameter        INIT_HEX  = "fw.hex",
  parameter        DINIT_HEX = "fw.data.hex",
  parameter real   M         = 10.0,
  parameter real   D_CPU     = 8.0,
  parameter int    D_DSP     = 4,
  // core configuration (Project 4 Phase G/H; defaults: the v1.0 SoC)
  parameter int    PRECISE   = 0,
  parameter int    EN_M      = 0,
  parameter int    EN_C      = 0,
  parameter int    EN_DMA    = 0,         // Project 5: DMA, interrupt controller, stream routers
  parameter int    EN_KF     = 0,         // Project 6: kf_accel (rv_fft_soc v2.1; needs EN_DMA)
  parameter int    COH       = 0          // D-cache coherency with the DMA: 0 snoop, 1 software, 2 none
                                          // (an integer: a quoted string generic is fragile in -tclargs)
) (
  input  wire logic sys_clk,    // 100 MHz
  input  wire logic btn_rst_n,
  input  wire logic spi_miso,
  output logic      spi_mosi,
  output logic      spi_sclk,
  output logic      spi_cs_n,
  output logic      led_halted,
  output logic      led_pass
);
  logic clk_fb, clk_cpu_mmcm, clk_dsp_mmcm, clk_cpu, clk_dsp, locked;

  MMCME2_BASE #(
      .CLKIN1_PERIOD   (10.0),
      .CLKFBOUT_MULT_F (M),
      .DIVCLK_DIVIDE   (1),
      .CLKOUT0_DIVIDE_F(D_CPU),
      .CLKOUT1_DIVIDE  (D_DSP)
  ) u_mmcm (
      .CLKIN1(sys_clk), .CLKFBIN(clk_fb), .CLKFBOUT(clk_fb), .CLKFBOUTB(),
      .CLKOUT0(clk_cpu_mmcm), .CLKOUT0B(), .CLKOUT1(clk_dsp_mmcm), .CLKOUT1B(),
      .CLKOUT2(), .CLKOUT2B(), .CLKOUT3(), .CLKOUT3B(), .CLKOUT4(), .CLKOUT5(), .CLKOUT6(),
      .LOCKED(locked), .PWRDWN(1'b0), .RST(1'b0));

  BUFG u_bufg_cpu (.I(clk_cpu_mmcm), .O(clk_cpu));
  BUFG u_bufg_dsp (.I(clk_dsp_mmcm), .O(clk_dsp));

  logic        halted, test_we, console_we;
  logic [3:0]  halt_cause;
  logic [31:0] halt_pc, test_value;
  logic [7:0]  console_char;

  localparam COH_STR = (COH == 1) ? "software" : ((COH == 2) ? "none" : "snoop");
  soc_top #(.INIT_HEX(INIT_HEX), .DINIT_HEX(DINIT_HEX), .PRECISE(PRECISE), .EN_M(EN_M), .EN_C(EN_C),
            .EN_DMA(EN_DMA), .EN_KF(EN_KF), .DMA_COHERENCY(COH_STR)) u_soc (
      .clk_cpu(clk_cpu), .clk_dsp(clk_dsp), .ext_rst_n(btn_rst_n && locked),
      .spi_miso(spi_miso), .spi_mosi(spi_mosi), .spi_sclk(spi_sclk), .spi_cs_n(spi_cs_n),
      .halted(halted), .halt_cause(halt_cause), .halt_pc(halt_pc),
      .test_we(test_we), .test_value(test_value), .console_we(console_we), .console_char(console_char),
      .tck(1'b0), .tms(1'b1), .tdi(1'b0), .trst_n(1'b1), .tdo());   // v2.3 JTAG: unused (EN_DEBUG = 0)

  always_ff @(posedge clk_cpu) begin
    if (!locked) led_pass <= 1'b0;
    else if (test_we && test_value == 32'h600D_C0DE) led_pass <= 1'b1;
  end
  assign led_halted = halted;
endmodule

`default_nettype wire
