// bus_test.c -- Phase 4 firmware: the CPU -> bridge -> interconnect path, the
// timer's registers and error capture, the SPI master, and the watchdog /
// orphan behaviour, all through real MMIO from the RV32I core.
//
// Runs on tb/tb_cpu_bus.sv (slots 1-3 are memory models whose offset 0x8
// answers after LATE_CYCLES = 6000 > WDT_LIMIT). main returns 0, or
// FAIL_CODE(check, detail) for the first failing check.
#include "bus_probe.h"

#define LATE_CYCLES 6000u  // tb_cpu_bus.sv localparam LATE

#define CHECK(n, cond, detail)                 \
  do {                                         \
    if (!(cond)) {                             \
      soc_puts("bus_test: FAIL check ");       \
      soc_putdec(n);                           \
      soc_puts(" detail 0x");                  \
      soc_puthex((uint32_t)(detail));          \
      soc_putc('\n');                          \
      return FAIL_CODE(n, (uint32_t)(detail)); \
    }                                          \
  } while (0)

#define ERRBITS() (TIMER_BUS_ERR & 0x1Fu)

// Accesses that get an error response go through sw/include/bus_probe.h
// (on a precise-mode core each one is an access-fault trap); the timer's
// error capture sees the same responses either way, so every check holds on
// both cores, and the trap cores also check the trap record (FAULT_OK).
#ifdef TRAPS
#define FAULT_OK(n, cnt, cause, addr) CHECK(n, n_faults == (cnt) && last_cause == (cause) && last_tval == (addr), \
                                            (n_faults << 16) | (last_cause << 8))
#else
#define FAULT_OK(n, cnt, cause, addr) ((void)0)
#endif

static uint32_t spi_xfer(uint32_t byte) {
  SPI_DATA = byte;
  // busy = 0, TX FIFO empty, not full: the transfer is over
  while ((SPI_CTRL_STATUS & (SPI_ST_TX_FULL | SPI_ST_TX_EMPTY | SPI_ST_BUSY)) != SPI_ST_TX_EMPTY) {
  }
  return SPI_DATA & 0xFFu;
}

int main(void) {
  uint32_t v, be;

  // 1-3: identity, watchdog limit, a running cycle counter
  CHECK(1, TIMER_VERSION == 0x53010000u, TIMER_VERSION);
  uint32_t wdt = TIMER_WDT_LIMIT;
  CHECK(2, wdt == 4096u, wdt);
  uint64_t c0 = soc_cycles();
  uint64_t c1 = soc_cycles();
  CHECK(3, c1 > c0 && c1 - c0 < 100, (uint32_t)(c1 - c0));
  TIMER_TEST = 0x00000001u;  // progress marker (logged by the bench)

  // 4-9: a DECERR read (unmapped) returns 0 and is captured
  CHECK(4, ERRBITS() == 0 && TIMER_ERR_COUNT == 0, TIMER_BUS_ERR);
  v = PROBE_RD(0x800F0000u);
  CHECK(5, v == 0, v);
  FAULT_OK(28, 1, 5, 0x800F0000u);
  be = TIMER_BUS_ERR;
  CHECK(6, (be & 0x1Fu) == BUS_ERR_DECERR, be);
  CHECK(7, TIMER_ERR_ADDR == 0x800F0000u, TIMER_ERR_ADDR);
  CHECK(8, (be & BUS_ERR_WRITE) == 0, be);
  CHECK(9, TIMER_ERR_COUNT == 1, TIMER_ERR_COUNT);

  // 10-13: a second error (write to read-only VERSION: SLVERR, no effect)
  // sets OVERFLOW and leaves ERR_ADDR on the first error
  PROBE_WR(TIMER_BASE + 0x24, 0);  // TIMER_VERSION
  FAULT_OK(29, 2, 7, TIMER_BASE + 0x24);
  CHECK(10, TIMER_VERSION == 0x53010000u, TIMER_VERSION);
  be = TIMER_BUS_ERR;
  CHECK(11, (be & 0x1Fu) == (BUS_ERR_SLVERR | BUS_ERR_DECERR | BUS_ERR_OVERFLOW), be);
  CHECK(12, TIMER_ERR_ADDR == 0x800F0000u, TIMER_ERR_ADDR);
  CHECK(13, TIMER_ERR_COUNT == 2, TIMER_ERR_COUNT);

  // 14: write-1-to-clear
  TIMER_BUS_ERR = 0x1Fu;
  CHECK(14, ERRBITS() == 0, TIMER_BUS_ERR);

  // 15-17: a write error records its address and direction; ERR_COUNT clears
  PROBE_WR(0x80000008u, 5);  // SPI region, unimplemented offset: SLVERR
  FAULT_OK(30, 3, 7, 0x80000008u);
  be = TIMER_BUS_ERR;
  CHECK(15, (be & (0x1Fu | BUS_ERR_WRITE)) == (BUS_ERR_SLVERR | BUS_ERR_WRITE), be);
  CHECK(16, TIMER_ERR_ADDR == 0x80000008u, TIMER_ERR_ADDR);
  TIMER_BUS_ERR = 0x1Fu;
  TIMER_ERR_COUNT = 0;
  CHECK(17, TIMER_ERR_COUNT == 0, TIMER_ERR_COUNT);

  // 18: the memory models in slots 1-3 (back-to-back MMIO)
  REG32(0x80010004u) = 0x0BADF00Du;
  REG32(0x80020000u) = 0x12345678u;
  REG32(0x80030004u) = 0x9ABCDEF0u;
  CHECK(18, REG32(0x80020000u) == 0x12345678u && REG32(0x80030004u) == 0x9ABCDEF0u &&
                REG32(0x80010004u) == 0x0BADF00Du, 0);

  // 19: SPI loopback in the four modes (MISO = MOSI in the bench)
  for (uint32_t mode = 0; mode < 4; mode++) {
    SPI_CTRL_STATUS = mode;
    CHECK(19, (SPI_CTRL_STATUS & 3u) == mode, mode);
    static const uint8_t bytes[3] = {0xA5, 0x3C, 0x00};
    for (int i = 0; i < 3; i++) {
      uint32_t b = bytes[i] | (i == 2 ? (0x80u | mode) : 0u);
      uint32_t got = spi_xfer(b);
      CHECK(20, got == b, (mode << 8) | got);
    }
  }
  SPI_CTRL_STATUS = 0;

  // 21-24: watchdog: slot 1 offset 0x8 answers after LATE_CYCLES > WDT_LIMIT
  CHECK(21, ERRBITS() == 0, TIMER_BUS_ERR);
  uint64_t t0 = soc_cycles();
  v = PROBE_RD(0x80010008u);
  uint64_t dt = soc_cycles() - t0;
  FAULT_OK(31, 4, 5, 0x80010008u);
  be = TIMER_BUS_ERR;
  CHECK(22, v == 0 && (be & 0x1Fu) == (BUS_ERR_SLVERR | BUS_ERR_WDT), be);
  CHECK(23, dt >= wdt && dt < wdt + PROBE_TIME_MARGIN, (uint32_t)dt);
  CHECK(24, TIMER_ERR_ADDR == 0x80010008u, TIMER_ERR_ADDR);
  TIMER_BUS_ERR = 0x1Fu;

  // 25: while slot 1 still owes that response it is orphaned: SLVERR at once
  t0 = soc_cycles();
  v = PROBE_RD(0x80010004u);
  dt = soc_cycles() - t0;
  FAULT_OK(32, 5, 5, 0x80010004u);
  be = TIMER_BUS_ERR;
  CHECK(25, v == 0 && (be & 0x1Fu) == (BUS_ERR_SLVERR | BUS_ERR_ORPHAN) && dt < PROBE_TIME_MARGIN, be);
  TIMER_BUS_ERR = 0x1Fu;

  // 26: once the late response has been discarded, slot 1 works again
  while (soc_cycles() - t0 < 2 * LATE_CYCLES) {
  }
  CHECK(26, REG32(0x80010004u) == 0x0BADF00Du && ERRBITS() == 0, TIMER_BUS_ERR);
  CHECK(27, TIMER_ERR_COUNT == 2, TIMER_ERR_COUNT);  // the watchdog and the orphan response

  soc_puts("bus_test: PASS\n");
  return 0;
}
