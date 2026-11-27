// kf_loop_sw.c -- the closed loop of kf_loop.c with the filter in software (sw/include/kf_sw.h) instead of
// kf_accel (Phase 10: the software loop's rate). The C filter is bit-exact with the accelerator, so the
// plant log must be identical to kf_loop's on the same noise: scripts/kf_check_loop.py checks it the same
// way. The console prints the mean and largest clk_cpu cycles per sample.
#define KF_TEST "kf_loop_sw"
#include "kf_common.h"
#include "kf_sw.h"

static kf_sw_t sw;

int main(void) {
  kf_sw_load(&sw, kf_write_addr, kf_write_data, KF_N_WRITES);
  int32_t in[KF_N_IN], x[KF_N];
  int32_t u = 0;
  uint32_t cyc_sum = 0, cyc_max = 0;
  for (int k = 0; k < KF_LOOP_STEPS; k++) {
    uint32_t t0 = TIMER_CYCLE_LO;
    in[0] = u;
    in[1] = (int32_t)PLANT_Z0;
    in[2] = (int32_t)PLANT_Z1;
    if (kf_sw_step(&sw, in, KF_OUT_EXP, x) != KF_N) FAIL_AT(80, k);
    u = kf_lqr(kf_K_q, x, KF_N, KF_LQR_SHIFT, KF_U_MAX_Q);
    PLANT_U = (uint32_t)u;
    PLANT_CONTROL = 1;
    uint32_t dt = TIMER_CYCLE_LO - t0;
    cyc_sum += dt;
    if (dt > cyc_max) cyc_max = dt;
  }
  if (sw.diverged) FAIL_AT(81, 0);
  if (PLANT_STATUS & 1u) FAIL_AT(82, PLANT_STEPS);
  soc_puts("kf_loop_sw: PASS, cycles per sample: mean ");
  soc_putdec((int32_t)(cyc_sum / KF_LOOP_STEPS));
  soc_puts(" max ");
  soc_putdec((int32_t)cyc_max);
  soc_putc('\n');
  return 0;
}
