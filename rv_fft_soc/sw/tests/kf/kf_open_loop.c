// kf_open_loop.c -- 200 cart-pole steps through the SoC, every estimate word against kf_fixed.py
// (docs/kf_integration.md section 6.2).
//
// The inputs are the study's cart-pole truth (sw/gen_kf.py, one seed), the filter starts from x = 0. Even
// steps poll STATUS.DONE, odd steps sleep in WFI until axil_intc source 4 fires; the handler clears DONE.
// Per step: no error flag, the 4 words of x equal to the model's, CYCLES = cost_rtl. At the end:
// STEP_COUNT, SAT_COUNT 0, one interrupt per odd step, and P read back word by word with its exponent.
// The console prints the mean clk_cpu cycles per step (push to last pop) for each mode.
#define KF_TEST "kf_open_loop"
#include "kf_common.h"

static volatile uint32_t kf_irqs, bad_irq;

uint32_t trap_handler(uint32_t mcause, uint32_t mepc, uint32_t mtval) {
  (void)mtval;
  if (mcause != 0x8000000Bu) {           // only the machine external interrupt is expected
    TIMER_TEST = TEST_FAIL(30, mcause & 0xFFFFu);
    for (;;) {
    }
  }
  uint32_t src = INTC_CLAIM;
  if (src == INTC_SRC_KF) {
    KF_STATUS = KF_ST_DONE;              // drops the level
    kf_irqs++;
  } else {
    INTC_ENABLE = 0;
    bad_irq = src;
  }
  INTC_CLAIM = src;
  return mepc;
}

int main(void) {
  kf_setup();
  irq_enable_kf();
  uint32_t cyc_poll = 0, cyc_irq = 0;
  int32_t x[KF_N];
  for (int k = 0; k < KF_OL_STEPS; k++) {
    uint32_t t0 = TIMER_CYCLE_LO;
    kf_push(&kf_ol_in[KF_N_IN * k], KF_N_IN);
    uint32_t st;
    if (k & 1) {
      uint32_t before = kf_irqs;
      KF_CONTROL = KF_CTL_STEP | KF_CTL_IRQ_EN;
      // race-free sleep (as dma_test_body.h): test with MIE = 0, WFI wakes on mip & mie
      __asm__ volatile("csrc mstatus, 8");
      while (kf_irqs == before && !bad_irq) {
        __asm__ volatile("wfi");
        __asm__ volatile("csrs mstatus, 8\n\tcsrc mstatus, 8" ::: "memory");
      }
      __asm__ volatile("csrs mstatus, 8");
      if (bad_irq) FAIL_AT(20, bad_irq);
      st = KF_STATUS;
    } else {
      st = kf_step_poll();
    }
    if (st & KF_ST_ERRORS) FAIL_AT(21, k);
    kf_pop(x, KF_N);
    uint32_t dt = TIMER_CYCLE_LO - t0;
    if (k & 1) cyc_irq += dt;
    else cyc_poll += dt;
    for (int j = 0; j < KF_N; j++)
      if (x[j] != kf_ol_x[KF_N * k + j]) FAIL_AT(22, KF_N * k + j);
    if (KF_CYCLES_LAST != KF_CYCLES) FAIL_AT(23, k);
  }
  if (KF_STEP_COUNT != KF_OL_STEPS) FAIL_AT(24, KF_STEP_COUNT);
  if (KF_SAT_COUNT != 0) FAIL_AT(25, KF_SAT_COUNT);
  if (kf_irqs != KF_OL_STEPS / 2) FAIL_AT(26, kf_irqs);
  for (int i = 0; i < KF_N; i++)
    for (int j = 0; j < KF_N; j++)
      if ((int32_t)KF_MAT(KF_ID_P, i, j) != kf_ol_P[KF_N * i + j]) FAIL_AT(27, KF_N * i + j);
  if ((int32_t)KF_EXP(KF_ID_P) != KF_OL_P_EXP) FAIL_AT(28, KF_EXP(KF_ID_P));
  soc_puts("kf_open_loop: PASS, cycles per step: poll ");
  soc_putdec((int32_t)(cyc_poll / (KF_OL_STEPS / 2)));
  soc_puts(" irq ");
  soc_putdec((int32_t)(cyc_irq / (KF_OL_STEPS / 2)));
  soc_putc('\n');
  return 0;
}
