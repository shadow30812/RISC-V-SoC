`timescale 1ns / 1ps

/*
 * RV32I System Top-Level (legacy): rv32i_core plus the original MMIO-to-SPI
 * bridge, with the same ports and behaviour as v1.0. The checksum and SPI
 * programs run on this top unchanged.
 *
 * v2.0: TRAP_MODE / EN_M / EN_C and the I-cache geometry select the core
 * configuration (defaults: the
 * v1.1 core, so the v1.1 build and its FPGA numbers are unchanged). With
 * TRAP_MODE = "precise" the top also gives the trap logic real inputs, so
 * synthesis keeps it and its cost can be measured (Phase H):
 *   - irq_software / irq_timer / irq_external come from three top-level pins;
 *   - mtime is a free-running 64-bit counter of clk (the CLINT time base);
 *   - an MMIO access outside the two SPI registers completes with mmio_err
 *     (a bus error: load / store access fault). In halt mode it still reads 0.
 */

module system #(
    parameter INIT_HEX       = "imem.hex",  // program image (relative to the run directory)
    parameter DINIT_HEX      = "none",      // data RAM image, or "none"
    parameter RAM_ADDR_WIDTH = 12,          // word address bits of each RAM (12 = 16 KB, 4 RAMB36)
    parameter TRAP_MODE      = "halt",      // "halt" (v1.1) or "precise"
    parameter EN_M           = 0,
    parameter EN_C           = 0,
    parameter ICACHE_ADDR_BITS  = 6,        // I-cache 2^n words (6: 256 B, the v1.1 / v2.0 default)
    parameter ICACHE_LINE_WORDS = 1         // words per I-cache line
) (
    // Control Signals
    input wire clk,
    input wire rst_n,

    // External SPI Bus
    input  wire spi_miso,
    output wire spi_mosi,
    output wire spi_sclk,
    output wire spi_cs_n,

    // Interrupt inputs (TRAP_MODE = "precise"; ignored in halt mode)
    input wire irq_software,
    input wire irq_timer,
    input wire irq_external
);

  // MMIO port of the core
  wire [31:0] mmio_addr, mmio_wdata, mmio_rdata;
  wire mmio_req, mmio_wr_en, mmio_ready;

  localparam PRECISE = (TRAP_MODE == "precise");

  // CLINT time base (precise mode); constant 0, and removed by synthesis, in halt mode
  reg [63:0] mtime;
  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) mtime <= 64'h0;
    else if (PRECISE) mtime <= mtime + 64'h1;
  end

  // Unmapped MMIO address: bus error in precise mode
  wire spi_reg  = (mmio_addr == 32'h8000_0000) || (mmio_addr == 32'h8000_0004);
  wire mmio_err = PRECISE && mmio_req && !spi_reg;

  // Halt status (read hierarchically by the testbenches; not a port of the legacy top)
  wire        halted;
  wire [ 3:0] halt_cause;
  wire [31:0] halt_pc, halt_inst;

  rv32i_core #(
      .INIT_HEX      (INIT_HEX),
      .DINIT_HEX     (DINIT_HEX),
      .RAM_ADDR_WIDTH(RAM_ADDR_WIDTH),
      .TRAP_MODE     (TRAP_MODE),
      .EN_M          (EN_M),
      .EN_C          (EN_C),
      .ICACHE_ADDR_BITS (ICACHE_ADDR_BITS),
      .ICACHE_LINE_WORDS(ICACHE_LINE_WORDS)
  ) u_core (
      .clk       (clk),
      .rst_n     (rst_n),
      .mmio_req  (mmio_req),
      .mmio_wr_en(mmio_wr_en),
      .mmio_addr (mmio_addr),
      .mmio_wdata(mmio_wdata),
      .mmio_rdata(mmio_rdata),
      .mmio_ready(mmio_ready),
      .mmio_err  (mmio_err),
      .irq_software(PRECISE && irq_software),
      .irq_timer (PRECISE && irq_timer),
      .irq_external(PRECISE && irq_external),
      .mtime     (mtime),
      .halted    (halted),
      .halt_cause(halt_cause),
      .halt_pc   (halt_pc),
      .halt_inst (halt_inst),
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
      .dbg_imem_addr({RAM_ADDR_WIDTH{1'b0}}), .dbg_imem_wdata(32'b0), .dbg_imem_rdata()
  );

  // MMIO to SPI Master Bridge
  // Memory Map:
  // 0x8000_0000 : SPI TX Data (Write) / RX Data (Read)
  // 0x8000_0004 : SPI Status/Control (Read/Write CPOL & CPHA)

  wire spi_full, spi_empty, spi_busy, spi_rx_valid;
  wire [7:0] spi_rx_data;

  // Control Registers
  reg spi_cpol, spi_cpha;

  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      spi_cpol <= 1'b0;
      spi_cpha <= 1'b0;

    end else if (mmio_req && mmio_wr_en && mmio_addr == 32'h8000_0004) begin
      // Write to bit 0 for CPHA, bit 1 for CPOL
      spi_cpha <= mmio_wdata[0];
      spi_cpol <= mmio_wdata[1];
    end
  end

  // Map CPU Write to SPI TX FIFO
  wire spi_wr_en = (mmio_req && mmio_wr_en && mmio_addr == 32'h8000_0000);

  // Map CPU Read from SPI Registers
  assign mmio_rdata = (mmio_addr == 32'h8000_0000) ? {24'h0, spi_rx_data} :
        ((mmio_addr == 32'h8000_0004) ? {
        26'h0, spi_rx_valid, spi_busy, spi_empty, spi_full, spi_cpol, spi_cpha
        } : 32'h0);

  assign mmio_ready = 1'b1;

  top #(
      .DATA_WIDTH(8),
      .ADDR_WIDTH(3),
      .CLK_DIV   (4)
  ) spi_ctrl (
      .clk     (clk),
      .rst_n   (rst_n),
      .wr_en   (spi_wr_en),
      .wr_data (mmio_wdata[7:0]),
      .full    (spi_full),
      .empty   (spi_empty),
      .cpol    (spi_cpol),
      .cpha    (spi_cpha),
      .miso    (spi_miso),
      .sclk    (spi_sclk),
      .mosi    (spi_mosi),
      .cs_n    (spi_cs_n),
      .rx_data (spi_rx_data),
      .rx_valid(spi_rx_valid),
      .busy    (spi_busy)
  );

endmodule
