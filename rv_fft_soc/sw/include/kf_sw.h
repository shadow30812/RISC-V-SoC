// kf_sw.h -- kf_accel's arithmetic in C on the core: the fixed-point software baseline (docs/kf_integration.md,
// Phase 9), bit-exact with the accelerator.
//
// It runs the same program image the accelerator is given (the host-write list of sw/gen_kf.py:
// descriptors, microcode, exponents, matrices), decodes the same microcode words (deps/kf_accel/docs/
// microcode.md section 3) and does every operation as deps/kf_accel/python/kf_fixed.py specifies for
// W = 18, block floating point, round half to even, upper-stored symmetric results:
//   GEMM   exact 64-bit dot products; the addend aligned as the combine stage does (cap W + 3); writeback:
//          block exponent from the largest computed element, one rounded shift, saturation, exponent clamp
//          to -128..127 (above: divergence cause 2), the lower triangle mirrored for sym, the diagonal
//          check for CHKDIAG (cause 1)
//   RECIP  normalise, 2^(2W - 2 + G) / s with the remainder as sticky bit, s <= 0 -> VMAX and cause 0
//   IN / OUT  the stream words; OUT at the OUT_EXP format, rounded and saturated (counted in SAT_COUNT)
// Matrices are held in full (symmetric ones mirrored), so reads need no reflection.
// A plain interpreter over the operation list: the per-operation dispatch is a few dozen cycles
// against hundreds for each GEMM's loops.
#ifndef KF_SW_H
#define KF_SW_H

#include <stdint.h>

#define KFS_W      18
#define KFS_G      2
#define KFS_LIM    (1 << (KFS_W - 1))
#define KFS_VMAX   (KFS_LIM - 1)
#define KFS_POOL   512                    // mantissa words for all matrices of a program

typedef struct {
  uint32_t desc[32];
  uint32_t ucode[64];
  int32_t  exp[32];
  uint16_t off[32];                       // each matrix's first word in pool (row-major, rows x cols)
  int32_t  pool[KFS_POOL];
  uint32_t sat_count;
  uint32_t diverged;
  uint32_t steps;
} kf_sw_t;

static inline int kfs_rows(uint32_t d) { return (int)((d >> 19) & 7u) + 1; }
static inline int kfs_cols(uint32_t d) { return (int)((d >> 16) & 7u) + 1; }

// magnitude bits: v needs kfs_blen(v) + 1 bits signed (kf_fixed.blen)
static inline int kfs_blen(int64_t v) {
  uint64_t t = (uint64_t)(v < 0 ? ~v : v);
  return t ? 64 - __builtin_clzll(t) : 0;
}

// acc * 2^-sh, rounded half to even for sh > 0 (sticky: a nonzero remainder below acc's LSB), exact for
// sh <= 0; shifts capped at 62 as kf_fixed.shift_round does (the capped cases saturate or round to 0)
static inline int64_t kfs_shift_round(int64_t acc, int sh, int sticky) {
  if (sh == 0) return acc;
  if (sh < 0) {
    int sl = -sh > 62 ? 62 : -sh;
    return (int64_t)((uint64_t)acc << sl);
  }
  int sr = sh > 62 ? 62 : sh;
  int64_t q = acc >> sr;
  int64_t rem = acc - (int64_t)((uint64_t)q << sr);
  int64_t half = ((int64_t)1 << sr) >> 1;
  int tie = (rem == half) && (sticky || (q & 1));
  return q + ((rem > half || tie) ? 1 : 0);
}

static inline void kfs_div_event(kf_sw_t *k) { k->diverged = 1; }

// one writeback (kf_fixed._writeback): acc holds r x c values (only i <= j used when upper)
static void kfs_writeback(kf_sw_t *k, int dst, const int64_t *acc, int r, int c, int e_c, int upper,
                          const uint8_t *sticky) {
  int bmax = 0;
  for (int i = 0; i < r; i++)
    for (int j = upper ? i : 0; j < c; j++) {
      int b = kfs_blen(acc[i * c + j]);
      if (b > bmax) bmax = b;
    }
  int sh = bmax > 0 ? bmax - (KFS_W - 1) : 0;
  int e_new = e_c + sh;
  if (e_new < -128) sh = -128 - e_c;
  else if (e_new > 127) {
    sh = 127 - e_c;
    kfs_div_event(k);
  }
  int32_t *m = &k->pool[k->off[dst]];
  for (int i = 0; i < r; i++)
    for (int j = upper ? i : 0; j < c; j++) {
      int64_t a = acc[i * c + j];
      int64_t v = kfs_shift_round(a, sh, sticky ? sticky[i * c + j] : 0);
      int sat;
      if (sh < 0) sat = a != 0 && kfs_blen(a) - sh > KFS_W - 1;
      else sat = v > KFS_VMAX || v < -KFS_LIM;
      if (sat) {
        v = a < 0 ? -KFS_LIM : KFS_VMAX;
        k->sat_count++;
      }
      m[i * c + j] = (int32_t)v;
      if (upper && j > i) m[j * c + i] = (int32_t)v;
    }
  k->exp[dst] = e_c + sh;
  if ((k->desc[dst] >> 14) & 1u)                       // CHKDIAG
    for (int i = 0; i < r && i < c; i++)
      if (m[i * c + i] < 0) kfs_div_event(k);
}

static void kfs_gemm(kf_sw_t *k, uint32_t w) {
  int dst = (int)((w >> 23) & 31u), a = (int)((w >> 18) & 31u), b = (int)((w >> 12) & 31u);
  int tb = (int)((w >> 11) & 1u), d = (int)((w >> 6) & 31u), has_d = (int)((w >> 5) & 1u);
  int neg = (int)((w >> 4) & 1u), sym = (int)((w >> 3) & 1u);
  int r = kfs_rows(k->desc[a]), kk = kfs_cols(k->desc[a]);
  int cb = kfs_cols(k->desc[b]);
  int c = tb ? kfs_rows(k->desc[b]) : cb;
  const int32_t *A = &k->pool[k->off[a]], *B = &k->pool[k->off[b]];
  int64_t acc[64];
  for (int i = 0; i < r; i++)
    for (int j = sym ? i : 0; j < c; j++) {
      int64_t s = 0;
      for (int t = 0; t < kk; t++) s += (int64_t)A[i * kk + t] * (tb ? B[j * cb + t] : B[t * cb + j]);
      acc[i * c + j] = neg ? -s : s;
    }
  int ea = k->exp[a] + k->exp[b];
  int e_c = ea;
  if (has_d) {
    int eD = k->exp[d];
    if (eD - (KFS_W + 3) > e_c) e_c = eD - (KFS_W + 3);
    int dd = eD - e_c;
    const int32_t *D = &k->pool[k->off[d]];
    for (int i = 0; i < r; i++)
      for (int j = sym ? i : 0; j < c; j++) {
        int64_t v = kfs_shift_round(acc[i * c + j], e_c - ea, 0);
        acc[i * c + j] = v + kfs_shift_round(D[i * c + j], -dd, 0);
      }
  }
  kfs_writeback(k, dst, acc, r, c, e_c, sym, 0);
}

static void kfs_recip(kf_sw_t *k, uint32_t w) {
  int dst = (int)((w >> 23) & 31u), src = (int)((w >> 18) & 31u);
  int64_t ms = k->pool[k->off[src]];
  int bad = ms <= 0;
  if (bad) {
    kfs_div_event(k);
    ms = 1;
  }
  int c = (KFS_W - 1) - kfs_blen(ms);
  uint64_t msn = (uint64_t)ms << c;
  uint64_t num = (uint64_t)1 << (2 * KFS_W - 2 + KFS_G);
  int64_t q = (int64_t)(num / msn);
  uint8_t sticky = (num % msn) != 0;
  int e_q = c - k->exp[src] - (2 * KFS_W - 2 + KFS_G);
  kfs_writeback(k, dst, &q, 1, 1, e_q, 0, &sticky);
  if (bad) k->pool[k->off[dst]] = KFS_VMAX;
}

// the OUT operation (kf_fixed.output): src's mantissas at exponent out_exp
static int kfs_output(kf_sw_t *k, int src, int out_exp, int32_t *out) {
  int n = kfs_rows(k->desc[src]) * kfs_cols(k->desc[src]);
  int sh = out_exp - k->exp[src];
  const int32_t *m = &k->pool[k->off[src]];
  for (int i = 0; i < n; i++) {
    int64_t v = kfs_shift_round(m[i], sh, 0);
    int bits = m[i] == 0 ? 0 : (sh < 0 ? kfs_blen(m[i]) - sh : kfs_blen(v));
    if (bits > KFS_W - 1) {
      v = m[i] < 0 ? -KFS_LIM : KFS_VMAX;
      k->sat_count++;
    }
    out[i] = (int32_t)v;
  }
  return n;
}

// the program image: the host-write list the accelerator is given (word offsets as kf_top's host port)
static void kf_sw_load(kf_sw_t *k, const uint16_t *addr, const uint32_t *data, int n) {
  for (int i = 0; i < n; i++) {
    uint32_t a = addr[i], v = data[i];
    if (a >= 0x40 && a < 0x60) k->desc[a - 0x40] = v;
    else if (a >= 0x80 && a < 0xC0) k->ucode[a - 0x80] = v;
    else if (a >= 0x60 && a < 0x80) k->exp[a - 0x60] = (int32_t)(int8_t)v;
  }
  int off = 0;
  for (int i = 0; i < 32; i++) {
    k->off[i] = (uint16_t)off;
    if ((k->desc[i] >> 12) & 1u) off += kfs_rows(k->desc[i]) * kfs_cols(k->desc[i]);
  }
  for (int i = 0; i < n; i++) {
    uint32_t a = addr[i];
    if (a >= 0x800) {
      int id = (int)((a - 0x800) >> 6), r = (int)((a >> 3) & 7u), c = (int)(a & 7u);
      int cols = kfs_cols(k->desc[id]);
      k->pool[k->off[id] + r * cols + c] = (int32_t)data[i];
    }
  }
  k->sat_count = 0;
  k->diverged = 0;
  k->steps = 0;
}

// one step: inputs in, the OUT words out; returns the number of output words
static int kf_sw_step(kf_sw_t *k, const int32_t *in, int out_exp, int32_t *out) {
  int nin = 0, nout = 0;
  for (int pc = 0; pc < 64; pc++) {
    uint32_t w = k->ucode[pc];
    uint32_t op = w >> 28;
    if (op == 0) break;
    if (op == 1) kfs_gemm(k, w);
    else if (op == 2) kfs_recip(k, w);
    else if (op == 3) {
      int dst = (int)((w >> 23) & 31u);
      int n = kfs_rows(k->desc[dst]) * kfs_cols(k->desc[dst]);
      for (int i = 0; i < n; i++) k->pool[k->off[dst] + i] = in[nin++];
    } else if (op == 4) {
      nout += kfs_output(k, (int)((w >> 18) & 31u), out_exp, &out[nout]);
    }
  }
  k->steps++;
  return nout;
}

#endif
