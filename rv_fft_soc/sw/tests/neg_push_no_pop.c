// neg_push_no_pop.c -- deadlock negative test 1 (architecture.md section 6):
// break firmware rule F1 by pushing samples continuously without ever popping.
//
// The path holds TX_DEPTH + C_fft + RX_DEPTH beats; the next push blocks for
// good, and the interconnect watchdog must turn that hang into an SLVERR on
// the TX DATA write (BUS_ERR.WDT_TIMEOUT, ERR_ADDR = TX DATA, a write). The
// firmware checks the error after every push, so the beat index at which the
// path stopped accepting is the measured capacity C. Console:
//   "neg_push_no_pop: capacity <C> beats (RX depth <RX>, frames of <N>)"
// PASS = the watchdog fired, on a TX write, with C >= RX depth.
#include "fft_drv.h"
#include "bus_probe.h"  // the deliberate watchdog timeout traps on a precise-mode core

#ifndef MAX_BEATS
#define MAX_BEATS 8192u
#endif

int main(void) {
  uint32_t log2n = (FFT_CONFIG >> 4) & 0xFu, n = 1u << log2n;
  if (fft_init(log2n, fft_s_max())) return FAIL_CODE(1, 0);
  uint32_t i;
  for (i = 0; i < MAX_BEATS; i++) {
    uint32_t x = (i * 2654435761u) ^ 0x1234u;
    if ((i % n) == n - 1) PROBE_WR(TX_BASE + 0x4, x);  // TX_DATA_LAST
    else PROBE_WR(TX_BASE + 0x0, x);                   // TX_DATA
    if (TIMER_BUS_ERR & BUS_ERR_WDT) break;
  }
  uint32_t be = TIMER_BUS_ERR;
  if (i == MAX_BEATS) return FAIL_CODE(2, 0);  // never stalled: no deadlock reached
  if (!(be & BUS_ERR_SLVERR) || !(be & BUS_ERR_WRITE)) return FAIL_CODE(3, be);
  if (TIMER_ERR_ADDR != (TX_BASE + 0x0) && TIMER_ERR_ADDR != (TX_BASE + 0x4)) return FAIL_CODE(4, 0);
  soc_puts("neg_push_no_pop: capacity ");
  soc_putdec((int32_t)i);
  soc_puts(" beats (frames of ");
  soc_putdec((int32_t)n);
  soc_puts(")\n");
  TIMER_TEST = 0xC0000000u | i;  // measured capacity, logged by the bench
  if (i < n) return FAIL_CODE(5, i);  // the RX FIFO alone holds N beats
  return 0;
}
