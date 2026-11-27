// kf_sw_fixed.c -- the fixed-point software baseline (docs/kf_integration.md, Phase 9): kf_accel's
// arithmetic in C on the core (sw/include/kf_sw.h), on the same program image and the same 200 open-loop
// steps as kf_open_loop. Every output word, P and its exponent at the end, SAT_COUNT and DIVERGED must
// equal the accelerator's (the vectors kf_fixed.py produced, which the accelerator matches bit for bit).
// The console prints the mean, smallest and largest mcycle count per step (inputs in to outputs out), and the
// core's counters (PERF) summed over the steps only: the output checks between steps are outside the brackets.
// Each bracket includes the counter reads themselves (about 20 cycles per step).
#define KF_TEST "kf_sw_fixed"
#include "kf_common.h"
#include "kf_sw.h"

static kf_sw_t sw;

int main(void) {
  kf_sw_load(&sw, kf_write_addr, kf_write_data, KF_N_WRITES);
  int32_t x[KF_N];
  kf_perf_t acc = {{0}}, p0, p1;      // the counters around kf_sw_step only, summed over the steps
  uint32_t sum = 0, mn = 0xFFFFFFFFu, mx = 0;
  for (int k = 0; k < KF_OL_STEPS; k++) {
    kf_perf(&p0);
    int nout = kf_sw_step(&sw, &kf_ol_in[KF_N_IN * k], KF_OUT_EXP, x);
    kf_perf(&p1);
    kf_perf_add(&acc, &p0, &p1);
    uint32_t dt = p1.c[0] - p0.c[0];
    sum += dt;
    if (dt < mn) mn = dt;
    if (dt > mx) mx = dt;
    if (nout != KF_N) FAIL_AT(40, nout);
    for (int j = 0; j < KF_N; j++)
      if (x[j] != kf_ol_x[KF_N * k + j]) FAIL_AT(41, KF_N * k + j);
  }
  for (int i = 0; i < KF_N * KF_N; i++)
    if (sw.pool[sw.off[KF_ID_P] + i] != kf_ol_P[i]) FAIL_AT(42, i);
  if (sw.exp[KF_ID_P] != KF_OL_P_EXP) FAIL_AT(43, sw.exp[KF_ID_P]);
  if (sw.sat_count != 0 || sw.diverged) FAIL_AT(44, sw.sat_count);
  kf_perf_t zero = {{0}};
  kf_perf_print("sw_fixed", &zero, &acc);
  soc_puts("kf_sw_fixed: PASS, mcycle per step: mean ");
  soc_putdec((int32_t)(sum / KF_OL_STEPS));
  soc_puts(" min ");
  soc_putdec((int32_t)mn);
  soc_puts(" max ");
  soc_putdec((int32_t)mx);
  soc_putc('\n');
  return 0;
}
