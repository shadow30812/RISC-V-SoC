// fft_drv.c -- FFT accelerator driver (see fft_drv.h).
#include "fft_drv.h"

uint32_t fft_push_cycles, fft_pop_cycles;

int fft_init(uint32_t log2n, uint32_t out_shift) {
  if (FFT_VERSION != FFT_VERSION_V100) return 1;
  if (((FFT_CONFIG >> 4) & 0xFu) != log2n) return 2;
  FFT_STATUS = FFT_ST_STICKY;  // W1C
  FFT_CONTROL = 1u | (1u << 2);  // ENABLE, CLEAR_COUNT
  FFT_SCALE = out_shift;
  if ((FFT_STATUS & (FFT_ST_STICKY | FFT_ST_ERROR)) != 0) return 3;
  if (FFT_FRAME_COUNT != 0) return 4;
  return 0;
}

void fft_push_frame(const uint32_t *x, uint32_t n) {
  uint32_t t0 = TIMER_CYCLE_LO;
  for (uint32_t i = 0; i + 1 < n; i++) TX_DATA = x[i];
  TX_DATA_LAST = x[n - 1];
  fft_push_cycles = TIMER_CYCLE_LO - t0;
}

uint32_t fft_pop_frame(uint32_t *y, uint32_t n) {
  uint32_t t0 = TIMER_CYCLE_LO;
  for (uint32_t i = 0; i < n; i++) y[i] = RX_DATA;
  fft_pop_cycles = TIMER_CYCLE_LO - t0;
  return RX_STATUS;
}

uint32_t fft_s_max(void) { return (FFT_CONFIG >> 26) & 0xFu; }

uint32_t fft_autoscale(void) {
  int32_t peak = (int32_t)(FFT_PEAK_EXP & 0x1Fu);
  int32_t s = peak - (FFT_OUT_W - 1);
  int32_t s_max = (int32_t)fft_s_max();
  if (s < 0) s = 0;
  if (s > s_max) s = s_max;
  return (uint32_t)s;
}
