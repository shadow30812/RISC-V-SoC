// neg_incomplete_frame.c -- deadlock negative test 3 (architecture.md 6):
// break rule F2 by pushing N - 1 samples and then reading a result.
//
// The FFT waits for the frame's last sample, so the RX DATA read never gets
// data; the watchdog must answer it with SLVERR (read data 0), with ERR_ADDR =
// RX DATA and a read. Then the firmware completes the frame: the stalled read
// is still owed by the RX port (orphan), so a new RX access answers SLVERR at
// once until that read's late response, which pops (and the interconnect
// discards) result 0, has come back. The remaining N - 1 results must then pop
// normally. PASS = all of that.
#include "fft_drv.h"
#include "bus_probe.h"  // the deliberate watchdog timeout traps on a precise-mode core

int main(void) {
  uint32_t log2n = (FFT_CONFIG >> 4) & 0xFu, n = 1u << log2n;
  if (fft_init(log2n, fft_s_max())) return FAIL_CODE(1, 0);
  for (uint32_t i = 0; i + 1 < n; i++) TX_DATA = i;
  uint32_t t0 = TIMER_CYCLE_LO;
  uint32_t v = PROBE_RD(RX_BASE + 0x0);  // RX_DATA: blocks, the frame is incomplete
  uint32_t dt = TIMER_CYCLE_LO - t0;
  uint32_t be = TIMER_BUS_ERR;
  if (v != 0 || (be & 0x1Fu) != (BUS_ERR_SLVERR | BUS_ERR_WDT) || (be & BUS_ERR_WRITE)) return FAIL_CODE(2, be);
  if (TIMER_ERR_ADDR != RX_BASE) return FAIL_CODE(3, 0);
  if (dt < TIMER_WDT_LIMIT) return FAIL_CODE(4, dt);
  TIMER_BUS_ERR = 0x1Fu;
  // while the RX port still owes the timed-out read, accesses to it are SLVERR (orphan)
  (void)PROBE_RD(RX_BASE + 0x4);  // RX_STATUS
  be = TIMER_BUS_ERR;
  if ((be & 0x1Fu) != (BUS_ERR_SLVERR | BUS_ERR_ORPHAN)) return FAIL_CODE(5, be);
  TIMER_BUS_ERR = 0x1Fu;
  TX_DATA_LAST = n - 1;  // complete the frame: result 0 goes to the stalled read
  // wait until the orphan has been released (an RX STATUS read succeeds)
  uint32_t tries = 0;
  do {
    (void)PROBE_RD(RX_BASE + 0x4);  // RX_STATUS
    be = TIMER_BUS_ERR;
    TIMER_BUS_ERR = 0x1Fu;
  } while ((be & BUS_ERR_ORPHAN) && ++tries < 100000u);
  if (be & 0x1Fu) return FAIL_CODE(6, be);
  for (uint32_t i = 1; i < n; i++) (void)RX_DATA;  // results 1 .. N-1
  if (!(RX_STATUS & RX_ST_LAST_POPPED)) return FAIL_CODE(7, 0);
  if (TIMER_BUS_ERR & 0x1Fu) return FAIL_CODE(8, TIMER_BUS_ERR);
  soc_puts("neg_incomplete_frame: watchdog after ");
  soc_putdec((int32_t)dt);
  soc_puts(" cycles, recovered\n");
  return 0;
}
