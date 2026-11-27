// fft_irq_n256.c -- Project 4 Phase G: the FFT firmware test with interrupts
// arriving all the time (precise-mode SoC only, SOC_CORE=v2*, -DTRAPS).
//
// The unchanged FFT test (fft_test_body.h on the back_to_back vector set:
// several frames, pushes and pops back to back) runs while
//   * the CLINT timer interrupts every PERIOD clk_cpu cycles; its handler
//     re-arms mtimecmp (MMIO writes to the CLINT) and counts the tick;
//   * every 8th tick the timer handler raises the software interrupt (MSIP),
//     whose handler clears it and counts it: a second source, taken right
//     after the first handler's MRET.
// So interrupt entries land between, and right next to, the driver's MMIO
// accesses to the TX / RX ports and the FFT registers, and the handlers make
// MMIO accesses of their own. The interrupted instruction must never be one
// whose MMIO access is under way (docs/trap_design.md section 4): tb_soc's
// exactly-once counters (AR / AW / W handshakes = MMIO loads / stores) and
// the result check of every frame verify that. Expected: every frame correct,
// at least 50 timer and 6 software interrupts, no other trap.
#include "soc.h"

#ifdef TRAPS
#include "vec_back_to_back_n256.h"

#define main fft_body_main
#include "fft_test_body.h"
#undef main

#define PERIOD 150u

static volatile uint32_t ticks, softs;

static inline uint64_t clint_time(void) {
  uint32_t hi, lo;
  do {
    hi = CLINT_MTIME_HI;
    lo = CLINT_MTIME_LO;
  } while (hi != CLINT_MTIME_HI);
  return ((uint64_t)hi << 32) | lo;
}

static void arm(uint64_t t) {
  CLINT_MTIMECMP_HI = 0xFFFFFFFFu;  // no spurious interrupt between the two halves
  CLINT_MTIMECMP_LO = (uint32_t)t;
  CLINT_MTIMECMP_HI = (uint32_t)(t >> 32);
}

uint32_t trap_handler(uint32_t mcause, uint32_t mepc, uint32_t mtval) {
  if (mcause == 0x80000007u) {  // machine timer
    ticks++;
    arm(clint_time() + PERIOD);
    if ((ticks & 7u) == 0) CLINT_MSIP = 1;
    return mepc;
  }
  if (mcause == 0x80000003u) {  // machine software
    softs++;
    CLINT_MSIP = 0;
    return mepc;
  }
  soc_puts("fft_irq: unexpected trap mcause 0x");
  soc_puthex(mcause);
  soc_puts(" mtval 0x");
  soc_puthex(mtval);
  soc_putc('\n');
  _exit(FAIL_CODE(0xE0 | (mcause & 0x0F) | ((mcause >> 27) & 0x10), mepc));
}

int main(void) {
  __asm__ volatile("csrw mie, %0" ::"r"((1u << 7) | (1u << 3)));  // MTIE | MSIE
  arm(clint_time() + PERIOD);
  __asm__ volatile("csrsi mstatus, 8");  // MIE
  int r = fft_body_main();
  __asm__ volatile("csrci mstatus, 8");
  CLINT_MTIMECMP_HI = 0xFFFFFFFFu;
  if (r) return r;
  soc_puts("fft_irq: ");
  soc_putdec((int32_t)ticks);
  soc_puts(" timer and ");
  soc_putdec((int32_t)softs);
  soc_puts(" software interrupts\n");
  if (ticks < 50u) return FAIL_CODE(20, ticks);
  if (softs < 6u || softs != ticks / 8u) return FAIL_CODE(21, softs);
  return 0;
}
#else
// halt-mode core: no interrupts (the program exists so that every core builds every test)
int main(void) { return FAIL_CODE(0xFF, 0); }
#endif
