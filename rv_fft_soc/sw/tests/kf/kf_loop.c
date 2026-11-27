// kf_loop.c -- the closed cart-pole loop: plant (tb/plant_io.sv) -> kf_accel -> LQR -> plant
// (docs/kf_integration.md sections 5, 6).
//
// Per sample k: read the sensor words z_k, push u_{k-1} and z_k, run the step (polled), pop x_k|k,
// u_k = -K x (kf_lqr, M extension), write the actuator, advance the plant. The filter starts from
// x = 0; u_{-1} = 0. Fails if a step flags an error or the pole falls (|theta| > 0.5 rad). Every actuator
// word is checked afterwards by scripts/kf_check_loop.py against the bit-exact model, from the plant log.
// The console prints the mean and largest clk_cpu cycles per sample (sensor read to plant advance).
#define KF_TEST "kf_loop"
#include "kf_common.h"

int main(void) {
  kf_setup();
  int32_t in[KF_N_IN], x[KF_N];
  int32_t u = 0;
  uint32_t cyc_sum = 0, cyc_max = 0;
  kf_perf_t p0, p1;
  kf_perf(&p0);
  for (int k = 0; k < KF_LOOP_STEPS; k++) {
    uint32_t t0 = TIMER_CYCLE_LO;
    in[0] = u;
    in[1] = (int32_t)PLANT_Z0;
    in[2] = (int32_t)PLANT_Z1;
    kf_push(in, KF_N_IN);
    uint32_t st = kf_step_poll();
    if (st & KF_ST_ERRORS) FAIL_AT(30, k);
    kf_pop(x, KF_N);
    u = kf_lqr(kf_K_q, x, KF_N, KF_LQR_SHIFT, KF_U_MAX_Q);
    PLANT_U = (uint32_t)u;
    PLANT_CONTROL = 1;
    uint32_t dt = TIMER_CYCLE_LO - t0;
    cyc_sum += dt;
    if (dt > cyc_max) cyc_max = dt;
  }
  kf_perf(&p1);
  kf_perf_print("loop", &p0, &p1);
  if (PLANT_STATUS & 1u) FAIL_AT(31, PLANT_STEPS);
  if (PLANT_STEPS != KF_LOOP_STEPS) FAIL_AT(32, PLANT_STEPS);
  if (KF_STEP_COUNT != KF_LOOP_STEPS) FAIL_AT(33, KF_STEP_COUNT);
  soc_puts("kf_loop: PASS, cycles per sample: mean ");
  soc_putdec((int32_t)(cyc_sum / KF_LOOP_STEPS));
  soc_puts(" max ");
  soc_putdec((int32_t)cyc_max);
  soc_putc('\n');
  return 0;
}
