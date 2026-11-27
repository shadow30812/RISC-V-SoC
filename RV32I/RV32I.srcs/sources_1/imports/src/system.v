`timescale 1ns / 1ps

/*
 * RV32I System Top-Level (legacy): rv32i_core plus the original MMIO-to-SPI
 * bridge, with the same ports and behaviour as v1.0. The checksum and SPI
 * programs run on this top unchanged.
 */

module system #(
    parameter INIT_HEX       = "imem.hex",  // program image (relative to the run directory)
    parameter DINIT_HEX      = "none",      // data RAM image, or "none"
    parameter RAM_ADDR_WIDTH = 12           // word address bits of each RAM (12 = 16 KB, 4 RAMB36)
) (
    // Control Signals
    input wire clk,
    input wire rst_n,

    // External SPI Bus
    input  wire spi_miso,
    output wire spi_mosi,
    output wire spi_sclk,
    output wire spi_cs_n
);

  // MMIO port of the core
  wire [31:0] mmio_addr, mmio_wdata, mmio_rdata;
  wire mmio_req, mmio_wr_en, mmio_ready;

  // Halt status (read hierarchically by the testbenches; not a port of the legacy top)
  wire        halted;
  wire [ 3:0] halt_cause;
  wire [31:0] halt_pc, halt_inst;

  rv32i_core #(
      .INIT_HEX      (INIT_HEX),
      .DINIT_HEX     (DINIT_HEX),
      .RAM_ADDR_WIDTH(RAM_ADDR_WIDTH)
  ) u_core (
      .clk       (clk),
      .rst_n     (rst_n),
      .mmio_req  (mmio_req),
      .mmio_wr_en(mmio_wr_en),
      .mmio_addr (mmio_addr),
      .mmio_wdata(mmio_wdata),
      .mmio_rdata(mmio_rdata),
      .mmio_ready(mmio_ready),
      .halted    (halted),
      .halt_cause(halt_cause),
      .halt_pc   (halt_pc),
      .halt_inst (halt_inst)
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
