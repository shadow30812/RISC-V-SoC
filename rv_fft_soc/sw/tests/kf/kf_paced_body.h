// kf_paced_body.h -- the closed loop of kf_loop.c paced by the CLINT timer (Phase 10: the sustainable rate).
// Include with KF_PERIOD (clk_cpu cycles per sample) defined.
//
// The timer interrupt fires every KF_PERIOD cycles; its handler re-arms mtimecmp one period later and
// counts the tick. Tick j (j = 1, 2, ...) is due at base + j * KF_PERIOD. Sample k answers tick k + 1: the
// loop sleeps in WFI until that tick, then runs the sample as kf_loop does (read the sensors, push u and z,
// step, pop x, LQR, actuate, advance the plant). Its latency is the time from the tick to the actuator
// write; a latency above KF_PERIOD (the actuator written after the next tick is due) is a missed
// deadline. The console prints the misses and the largest latency. The plant advances per sample, not per tick, so
// the trajectory is the same at every period; only the timing differs.
#ifndef KF_PERIOD
#error "define KF_PERIOD"
#endif
#include "kf_common.h"

static volatile uint32_t ticks;
static uint64_t next_tick;

static inline uint64_t rdtime64(void) {
  uint32_t hi, lo;
  do {
    hi = KF_CSR(timeh);
    lo = KF_CSR(time);
  } while (hi != KF_CSR(timeh));
  return ((uint64_t)hi << 32) | lo;
}

static void set_cmp(uint64_t t) {
  CLINT_MTIMECMP_HI = 0xFFFFFFFFu;     // no spurious interrupt between the two halves
  CLINT_MTIMECMP_LO = (uint32_t)t;
  CLINT_MTIMECMP_HI = (uint32_t)(t >> 32);
}

uint32_t trap_handler(uint32_t mcause, uint32_t mepc, uint32_t mtval) {
  (void)mtval;
  if (mcause != 0x80000007u) {           // only the machine timer is expected
    TIMER_TEST = TEST_FAIL(70, mcause & 0xFFFFu);
    for (;;) {
    }
  }
  next_tick += KF_PERIOD;
  set_cmp(next_tick);
  ticks++;
  return mepc;
}

int main(void) {
  kf_setup();
  int32_t in[KF_N_IN], x[KF_N];
  int32_t u = 0;
  uint32_t missed = 0, lat_max = 0;
  kf_perf_t p0, p1;
  kf_perf(&p0);
  uint64_t base = rdtime64();
  next_tick = base + KF_PERIOD;
  set_cmp(next_tick);
  __asm__ volatile("csrs mie, %0" ::"r"(1u << 7));   // MTIE
  __asm__ volatile("csrs mstatus, 8");               // MIE
  for (uint32_t k = 0; k < KF_LOOP_STEPS; k++) {
    __asm__ volatile("csrc mstatus, 8");
    while (ticks <= k) {
      __asm__ volatile("wfi");
      __asm__ volatile("csrs mstatus, 8\n\tcsrc mstatus, 8" ::: "memory");
    }
    __asm__ volatile("csrs mstatus, 8");
    uint64_t t_tick = base + (uint64_t)(k + 1) * KF_PERIOD;   // the tick this sample answers
    in[0] = u;
    in[1] = (int32_t)PLANT_Z0;
    in[2] = (int32_t)PLANT_Z1;
    kf_push(in, KF_N_IN);
    uint32_t st = kf_step_poll();
    if (st & KF_ST_ERRORS) FAIL_AT(71, k);
    kf_pop(x, KF_N);
    u = kf_lqr(kf_K_q, x, KF_N, KF_LQR_SHIFT, KF_U_MAX_Q);
    PLANT_U = (uint32_t)u;
    uint32_t lat = (uint32_t)(rdtime64() - t_tick);
    PLANT_CONTROL = 1;
    if (lat > lat_max) lat_max = lat;
    if (lat > KF_PERIOD) missed++;
  }
  __asm__ volatile("csrc mie, %0" ::"r"(1u << 7));
  kf_perf(&p1);
  kf_perf_print("paced", &p0, &p1);
  if (PLANT_STATUS & 1u) FAIL_AT(72, PLANT_STEPS);
  soc_puts("PACED period ");
  soc_putdec(KF_PERIOD);
  soc_puts(" missed ");
  soc_putdec((int32_t)missed);
  soc_puts(" max_latency ");
  soc_putdec((int32_t)lat_max);
  soc_putc('\n');
  soc_puts(KF_TEST ": PASS\n");
  return 0;
}
