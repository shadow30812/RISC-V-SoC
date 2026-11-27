// 256-point Q15 software FFT (radix-2 DIT, 1/2 scaling per stage) checked
// bit-exactly against sw/gen_fft_vectors.py. Its working set (twiddles,
// input, expected output, the in-place buffer) is the RAM-size driver for
// firmware: it needs more than the 4 KB data RAM of RAM_ADDR_WIDTH = 10.
#include "rt.h"
#include "fft256_vectors.h"

static int16_t xr[FFT_N], xi[FFT_N];

static unsigned bitrev(unsigned i) {
  unsigned r = 0;
  for (int b = 0; b < FFT_LOG2N; b++, i >>= 1) r = (r << 1) | (i & 1);
  return r;
}

static void fft(void) {
  for (int len = 2; len <= FFT_N; len <<= 1) {
    int half = len >> 1, step = FFT_N / len;
    for (int i = 0; i < FFT_N; i += len) {
      for (int j = 0; j < half; j++) {
        int32_t wc = tw_cos[j * step], ws = tw_sin[j * step];
        int a = i + j, b = a + half;
        int32_t tr = (xr[b] * wc + xi[b] * ws) >> 15;  // b * e^{-j 2 pi k/N}
        int32_t ti = (xi[b] * wc - xr[b] * ws) >> 15;
        int32_t ar = xr[a], ai = xi[a];
        xr[a] = (int16_t)((ar + tr) >> 1);
        xi[a] = (int16_t)((ai + ti) >> 1);
        xr[b] = (int16_t)((ar - tr) >> 1);
        xi[b] = (int16_t)((ai - ti) >> 1);
      }
    }
  }
}

int main(void) {
  for (unsigned i = 0; i < FFT_N; i++) {
    xr[i] = in_re[bitrev(i)];
    xi[i] = in_im[bitrev(i)];
  }
  fft();
  int bad = 0, first = -1;
  for (int k = 0; k < FFT_N; k++) {
    if (xr[k] != exp_re[k] || xi[k] != exp_im[k]) {
      if (first < 0) first = k;
      bad++;
    }
  }
  MMIO_SCRATCH[0] = (uint32_t)bad;
  if (bad) {
    rt_puts("fft256: mismatches ");
    rt_putdec(bad);
    rt_puts(", first bin ");
    rt_putdec(first);
    rt_putc('\n');
    return 1;
  }
  rt_puts("fft256: PASS\n");
  return 0;
}
