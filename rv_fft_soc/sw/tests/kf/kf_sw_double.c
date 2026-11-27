// kf_sw_double.c -- the soft-float baseline (docs/kf_integration.md, Phase 9): the same filter written the
// way a straightforward embedded port would be, in double precision. RV32IM has no FPU, so GCC calls
// libgcc's soft-float routines for every operation. Same algorithm as the float reference
// (deps/kf_accel/python/kf_float.py, standard form): x = A x + B u, P = A P A^T + Q, then one scalar update
// per measurement (ph = P h^T, s = h ph + r, k = ph / s, x += k (z - h x), P -= k ph^T). Each product is
// computed in full, and the symmetric results take their lower triangle from the upper one, as the
// reference does. Checked against the reference's estimate after each of the first KF_F64_STEPS steps (same
// quantized inputs) to 1e-9 relative; prints the mean mcycle per step and the core's counters (PERF) summed
// over the steps only (the soft-float checks between steps are outside the brackets).
#define KF_TEST "kf_sw_double"
#include "kf_common.h"
#include "kf_cartpole_f64.h"

#define N KF_N
static double A[N][N], Bm[N], Q[N][N], H[KF_M][N], R[KF_M], P[N][N], x[N];

static void mirror(double M[N][N]) {
  for (int i = 0; i < N; i++)
    for (int j = 0; j < i; j++) M[i][j] = M[j][i];
}

static void step(double u, const double *z) {
  double t[N], AP[N][N];
  for (int i = 0; i < N; i++) {
    t[i] = 0;
    for (int j = 0; j < N; j++) t[i] += A[i][j] * x[j];
  }
  for (int i = 0; i < N; i++) x[i] = t[i] + Bm[i] * u;
  for (int i = 0; i < N; i++)
    for (int j = 0; j < N; j++) {
      double s = 0;
      for (int k = 0; k < N; k++) s += A[i][k] * P[k][j];
      AP[i][j] = s;
    }
  for (int i = 0; i < N; i++)
    for (int j = 0; j < N; j++) {
      double s = 0;
      for (int k = 0; k < N; k++) s += AP[i][k] * A[j][k];
      P[i][j] = s + Q[i][j];
    }
  mirror(P);
  for (int m = 0; m < KF_M; m++) {
    double ph[N], kg[N], s = 0, hx = 0;
    for (int i = 0; i < N; i++) {
      ph[i] = 0;
      for (int j = 0; j < N; j++) ph[i] += P[i][j] * H[m][j];
    }
    for (int i = 0; i < N; i++) s += H[m][i] * ph[i];
    s += R[m];
    double rinv = 1.0 / s;
    for (int i = 0; i < N; i++) kg[i] = ph[i] * rinv;
    for (int i = 0; i < N; i++) hx += H[m][i] * x[i];
    double inn = z[m] - hx;
    for (int i = 0; i < N; i++) x[i] = x[i] + kg[i] * inn;
    for (int i = 0; i < N; i++)
      for (int j = 0; j < N; j++) P[i][j] = P[i][j] - kg[i] * ph[j];
    mirror(P);
  }
}

static double fabs_(double v) { return v < 0 ? -v : v; }

int main(void) {
  for (int i = 0; i < N; i++) {
    Bm[i] = kf_f64_B[i];
    x[i] = 0;
    for (int j = 0; j < N; j++) {
      A[i][j] = kf_f64_A[N * i + j];
      Q[i][j] = kf_f64_Q[N * i + j];
      P[i][j] = kf_f64_P0[N * i + j];
    }
  }
  for (int m = 0; m < KF_M; m++) {
    R[m] = kf_f64_R[m];
    for (int j = 0; j < N; j++) H[m][j] = kf_f64_H[N * m + j];
  }
  kf_perf_t acc = {{0}}, p0, p1;      // the counters around step() only, summed over the steps
  uint32_t sum = 0;
  for (int k = 0; k < KF_F64_STEPS; k++) {
    const double *in = &kf_f64_in[KF_N_IN * k];
    kf_perf(&p0);
    step(in[0], &in[1]);
    kf_perf(&p1);
    kf_perf_add(&acc, &p0, &p1);
    sum += p1.c[0] - p0.c[0];
    for (int i = 0; i < N; i++) {
      double ref = kf_f64_x[N * k + i];
      double tol = 1e-9 * (fabs_(ref) > 1.0 ? fabs_(ref) : 1.0);
      if (fabs_(x[i] - ref) > tol) FAIL_AT(50, N * k + i);
    }
  }
  kf_perf_t zero = {{0}};
  kf_perf_print("sw_double", &zero, &acc);
  soc_puts("kf_sw_double: PASS, mcycle per step: mean ");
  soc_putdec((int32_t)(sum / KF_F64_STEPS));
  soc_putc('\n');
  return 0;
}
