// accel_fft_body.h -- the benchmark frame through the accelerator: SCALE,
// push N samples, pop N results (natural order), check the same CRC-32, peak
// and saturation count as the software baseline. The timed region is the
// first push to the last pop (frame latency as seen by the CPU); the console
// line also gives the push and pop parts.
#include "fft_drv.h"

static uint32_t y[BENCH_N];

static uint32_t crc32_words(const uint32_t *w, uint32_t n) {
  uint32_t c = 0xFFFFFFFFu;
  for (uint32_t k = 0; k < n; k++)
    for (int byte = 0; byte < 4; byte++) {
      c ^= (w[k] >> (8 * byte)) & 0xFFu;
      for (int j = 0; j < 8; j++) c = (c >> 1) ^ (0xEDB88320u & -(c & 1));
    }
  return ~c;
}

int main(void) {
  if (fft_init(BENCH_LOG2N, BENCH_SHIFT)) return FAIL_CODE(9, 0);
  for (int f = 0; f < BENCH_FRAMES; f++) {
    // timer brackets: push | first pop (includes the wait for the FFT) | other pops
    uint32_t t0 = TIMER_CYCLE_LO;
    fft_push_frame(bench_stim, BENCH_N);
    uint32_t t1 = TIMER_CYCLE_LO;
    y[0] = RX_DATA;
    uint32_t t2 = TIMER_CYCLE_LO;
    for (uint32_t i = 1; i < BENCH_N; i++) y[i] = RX_DATA;
    uint32_t t3 = TIMER_CYCLE_LO;
    uint32_t dt = t3 - t0;
    fft_pop_cycles = t3 - t1;
    soc_puts("BENCH accel_fft n=");
    soc_putdec(BENCH_N);
    soc_puts(" frame=");
    soc_putdec(f);
    soc_puts(" cycles=");
    soc_putdec((int32_t)dt);
    soc_puts(" push=");
    soc_putdec((int32_t)fft_push_cycles);
    soc_puts(" pop=");
    soc_putdec((int32_t)fft_pop_cycles);
    soc_puts(" first_pop=");
    soc_putdec((int32_t)(t2 - t1));
    soc_puts(" rest_pop=");
    soc_putdec((int32_t)(t3 - t2));
    soc_putc('\n');
    if (crc32_words(y, BENCH_N) != BENCH_EXP_CRC) return FAIL_CODE(1, f);
    if ((FFT_PEAK_EXP & 0x1Fu) != BENCH_EXP_PEAK) return FAIL_CODE(2, FFT_PEAK_EXP);
    if (FFT_SAT_COUNT != BENCH_EXP_SAT) return FAIL_CODE(3, FFT_SAT_COUNT);
  }
  return 0;
}
