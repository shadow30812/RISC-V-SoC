// sw_fft_body.h -- software FFT baseline: Project 2's fixed-point FFT model
// (deps/fft_amba/python/fft_reference.py, fft_fixed_core + output_scaler at
// the default configuration: W_IN 16, W_INT 22, TW_W 16, OUT_W 16, half-even
// rounding, grow-first schedule) ported to C, bit-exact.
//
// Radix-2 decimation in frequency, in place: stage s has butterflies of span
// 2D = N >> s; the difference is rotated by W_(2D)^n = W_N^(n * 2^s), rounded
// half-even by TW_W - 1 + sc bits (the multiplier is bypassed at n = 0, W = 1);
// the last n_scaled stages scale by 2 (sc = 1). Products need 38 bits, so on
// RV32I each one is a 64-bit multiply (libgcc __muldi3). The output scaler
// rounds by OUT_SHIFT, saturates to 16 bits, counts saturations and the peak
// magnitude-bit count. The timed region is unpack + stages + scaler; the
// result is left in bit-reversed order (the accelerator delivers natural
// order, so excluding the reorder favours the software side), and is read in
// natural order for the CRC check outside the timed region.
#include <stdint.h>

static int32_t xr[BENCH_N], xi[BENCH_N];

static inline int32_t rs32(int32_t x, int s) {  // round half-even, x / 2^s
  if (s == 0) return x;
  int32_t q = x >> s, r = x - (q << s), h = 1 << (s - 1);
  if (r > h || (r == h && (q & 1))) q++;
  return q;
}

static inline int32_t rs64(int64_t x, int s) {
  int64_t q = x >> s, r = x - (q << s), h = (int64_t)1 << (s - 1);
  if (r > h || (r == h && (q & 1))) q++;
  return (int32_t)q;
}

static int bits_of(int32_t x) {  // magnitude bits (excluding the sign)
  uint32_t v = (uint32_t)(x < 0 ? -x - 1 : x);
  int b = 0;
  while (v) {
    b++;
    v >>= 1;
  }
  return b;
}

static uint32_t peak, sat;

static void sw_fft(const uint32_t *in, int shift) {
  const int L = BENCH_LOG2N, N = BENCH_N;
  for (int i = 0; i < N; i++) {
    xr[i] = (int16_t)(in[i] & 0xFFFFu);
    xi[i] = (int16_t)(in[i] >> 16);
  }
  for (int s = 0; s < L; s++) {
    const int D = N >> (s + 1), sc = (s >= L - BENCH_N_SCALED), step = 1 << s;
    for (int b = 0; b < N; b += 2 * D) {
      for (int n = 0; n < D; n++) {
        int i0 = b + n, i1 = i0 + D;
        int32_t ar = xr[i0], ai = xi[i0], br = xr[i1], bi = xi[i1];
        int32_t dr = ar - br, di = ai - bi;
        xr[i0] = rs32(ar + br, sc);
        xi[i0] = rs32(ai + bi, sc);
        if (n == 0) {
          xr[i1] = rs32(dr, sc);
          xi[i1] = rs32(di, sc);
        } else {
          int32_t wr = bench_tw_re[n * step], wi = bench_tw_im[n * step];
          int64_t pr = (int64_t)dr * wr - (int64_t)di * wi;
          int64_t pi = (int64_t)dr * wi + (int64_t)di * wr;
          xr[i1] = rs64(pr, 15 + sc);
          xi[i1] = rs64(pi, 15 + sc);
        }
      }
    }
  }
  // output scaler, in place: xr[i] becomes the packed {imag, real} word
  peak = 0;
  sat = 0;
  for (int i = 0; i < N; i++) {
    int32_t c[2] = {xr[i], xi[i]};
    uint32_t w = 0;
    for (int k = 0; k < 2; k++) {
      int pb = bits_of(c[k]);
      if ((uint32_t)pb > peak) peak = (uint32_t)pb;
      int32_t v = rs32(c[k], shift);
      if (v > 32767) { v = 32767; sat++; }
      if (v < -32768) { v = -32768; sat++; }
      w |= ((uint32_t)v & 0xFFFFu) << (16 * k);
    }
    xr[i] = (int32_t)w;
  }
}

static uint32_t crc32_natural(void) {  // outputs in natural order: X[k] is at bitrev(k)
  uint32_t c = 0xFFFFFFFFu;
  for (uint32_t k = 0; k < BENCH_N; k++) {
    uint32_t r = 0, t = k;
    for (int b = 0; b < BENCH_LOG2N; b++, t >>= 1) r = (r << 1) | (t & 1);
    uint32_t w = (uint32_t)xr[r];
    for (int byte = 0; byte < 4; byte++) {
      c ^= (w >> (8 * byte)) & 0xFFu;
      for (int j = 0; j < 8; j++) c = (c >> 1) ^ (0xEDB88320u & -(c & 1));
    }
  }
  return ~c;
}

int main(void) {
  for (int f = 0; f < BENCH_FRAMES; f++) {
    uint32_t t0 = TIMER_CYCLE_LO;
    sw_fft(bench_stim, BENCH_SHIFT);
    uint32_t dt = TIMER_CYCLE_LO - t0;
    uint32_t crc = crc32_natural();
    soc_puts("BENCH sw_fft n=");
    soc_putdec(BENCH_N);
    soc_puts(" frame=");
    soc_putdec(f);
    soc_puts(" cycles=");
    soc_putdec((int32_t)dt);
    soc_putc('\n');
    if (crc != BENCH_EXP_CRC) return FAIL_CODE(1, f);
    if (peak != BENCH_EXP_PEAK) return FAIL_CODE(2, peak);
    if (sat != BENCH_EXP_SAT) return FAIL_CODE(3, sat);
  }
  return 0;
}
