// neg_small_rx.c -- deadlock negative test 2 (architecture.md 6), run on a
// SoC built with RX depth < N (ALLOW_SMALL_RX): the ordinary push-a-frame-
// then-pop-it firmware. Whether the push stalls depends on C_fft, the beats
// the FFT holds while its output is blocked, which the FFT's interface does
// not specify; this test measures it instead of assuming it. Console:
//   "neg_small_rx: stalled at beat <k>"  (watchdog SLVERR on a TX write), or
//   "neg_small_rx: frame completed"      (TX + FFT + RX absorbed the frame)
// PASS = one of those two, never a hang; the outcome goes to TIMER.TEST as
// 0xD000_0000 | k (stall) or 0xD100_0000 (completed).
#include "fft_drv.h"
#include "bus_probe.h"  // the deliberate watchdog timeout traps on a precise-mode core

int main(void) {
  uint32_t log2n = (FFT_CONFIG >> 4) & 0xFu, n = 1u << log2n;
  if (fft_init(log2n, fft_s_max())) return FAIL_CODE(1, 0);
  uint32_t i;
  for (i = 0; i < n; i++) {
    if (i == n - 1) PROBE_WR(TX_BASE + 0x4, i);  // TX_DATA_LAST
    else PROBE_WR(TX_BASE + 0x0, i);             // TX_DATA
    if (TIMER_BUS_ERR & BUS_ERR_WDT) break;
  }
  if (i < n) {
    soc_puts("neg_small_rx: stalled at beat ");
    soc_putdec((int32_t)i);
    soc_putc('\n');
    TIMER_TEST = 0xD0000000u | i;
    uint32_t be = TIMER_BUS_ERR;
    if (!(be & BUS_ERR_SLVERR) || !(be & BUS_ERR_WRITE)) return FAIL_CODE(2, be);
    return 0;
  }
  for (i = 0; i < n; i++) (void)RX_DATA;
  if (TIMER_BUS_ERR & 0x1Fu) return FAIL_CODE(3, TIMER_BUS_ERR);

  soc_puts("neg_small_rx: frame completed\n");
  TIMER_TEST = 0xD1000000u;
  return 0;
}
