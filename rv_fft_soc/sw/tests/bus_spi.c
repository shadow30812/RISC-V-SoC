// bus_spi.c -- the legacy SPI program's checks on the full SoC (plan section
// 7, "SPI access at 0x8000_0000 / 0x8000_0004 still works through the
// interconnect"), plus the control path across axil_cdc.
//
// The same transfers as RV32I's tests/programs/spi_loopback.s (3 bytes in each
// of the 4 CPOL / CPHA modes, MISO looped to MOSI by the bench); then reads of
// the FFT's VERSION / CONFIG through the clock-domain crossing, a SCALE write
// read back, and no bus error anywhere.
#include "soc.h"

#define CHECK(n, cond, detail)                 \
  do {                                         \
    if (!(cond)) {                             \
      soc_puts("bus_spi: FAIL check ");        \
      soc_putdec(n);                           \
      soc_putc('\n');                          \
      return FAIL_CODE(n, (uint32_t)(detail)); \
    }                                          \
  } while (0)

static uint32_t spi_xfer(uint32_t byte) {
  SPI_DATA = byte;
  while ((SPI_CTRL_STATUS & (SPI_ST_TX_FULL | SPI_ST_TX_EMPTY | SPI_ST_BUSY)) != SPI_ST_TX_EMPTY) {
  }
  return SPI_DATA & 0xFFu;
}

int main(void) {
  uint32_t sum = 0;
  for (uint32_t mode = 0; mode < 4; mode++) {
    SPI_CTRL_STATUS = mode;
    CHECK(1, (SPI_CTRL_STATUS & 3u) == mode, mode);
    const uint32_t bytes[3] = {0xA5u, 0x3Cu, 0x80u | mode};
    for (int i = 0; i < 3; i++) {
      uint32_t got = spi_xfer(bytes[i]);
      CHECK(2, got == bytes[i], (mode << 8) | got);
      sum += got;
    }
  }
  CHECK(3, sum == 0x58Au, sum);  // the spi_loopback.exp value of x20

  // control path through axil_cdc (clk_cpu -> clk_dsp -> clk_cpu)
  CHECK(4, FFT_VERSION == 0x46010000u, FFT_VERSION);
  uint32_t cfg = FFT_CONFIG;
  CHECK(5, ((cfg >> 4) & 0xFu) == 8u, cfg);  // LOG2_N of the default SoC
  FFT_SCALE = 3;
  CHECK(6, FFT_SCALE == 3u, FFT_SCALE);
  FFT_SCALE = 0xFu;  // clamped to S_MAX
  CHECK(7, FFT_SCALE == ((cfg >> 26) & 0xFu), FFT_SCALE);
  CHECK(8, (TIMER_BUS_ERR & 0x1Fu) == 0, TIMER_BUS_ERR);
  soc_puts("bus_spi: PASS\n");
  return 0;
}
