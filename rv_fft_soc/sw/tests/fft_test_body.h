// fft_test_body.h -- the FFT firmware test, shared by every vector set.
//
// Include after a vector header (sw/vectors/vec_*.h). For each frame: set
// SCALE (from the vector set, or by auto-scaling from the previous frame's
// PEAK_EXP), push the frame's input beats, pop N results, and check every
// result word, LAST_POPPED, SAT_COUNT and PEAK_EXP against the reference.
// Finally check FRAME_COUNT and the sticky error bits the reference predicts.
// Per frame the console prints the push and pop cycle counts (clk_cpu).
#include "fft_drv.h"

static uint32_t y[VEC_N];

#define FAIL_AT(code, index)              \
  do {                                    \
    soc_puts(VEC_NAME ": FAIL code ");    \
    soc_putdec(code);                     \
    soc_puts(" index ");                  \
    soc_putdec((int32_t)(index));         \
    soc_putc('\n');                       \
    return FAIL_CODE(code, index);        \
  } while (0)

int main(void) {
  int r = fft_init(VEC_LOG2N, VEC_AUTOSCALE ? fft_s_max() : vec_shift[0]);
  if (r) FAIL_AT(1, r);
  if (fft_s_max() != VEC_S_MAX) FAIL_AT(2, fft_s_max());
  uint32_t shift = VEC_AUTOSCALE ? VEC_S_MAX : vec_shift[0];
  for (uint32_t f = 0; f < VEC_FRAMES; f++) {
    if (f > 0) shift = VEC_AUTOSCALE ? fft_autoscale() : vec_shift[f];
    if (shift != vec_shift[f]) FAIL_AT(3, f);  // auto-scaling chose another shift than the model
    FFT_SCALE = shift;                           // F3: before the first push
    fft_push_frame(&vec_stim[vec_frame_off[f]], vec_frame_len[f]);
    uint32_t st = fft_pop_frame(y, VEC_N);
    if (!(st & RX_ST_LAST_POPPED)) FAIL_AT(4, f);
    for (uint32_t i = 0; i < VEC_N; i++)
      if (y[i] != vec_exp[f * VEC_N + i]) FAIL_AT(5, f * VEC_N + i);
    uint32_t peak = FFT_PEAK_EXP;  // F4: after the frame's last pop
    uint32_t sat = FFT_SAT_COUNT;
    if (!(peak >> 31) || (peak & 0x1Fu) != (vec_stats[f] >> 24)) FAIL_AT(6, f);
    if (sat != (vec_stats[f] & 0xFFFFFFu)) FAIL_AT(7, f);
    soc_puts(VEC_NAME ": frame ");
    soc_putdec((int32_t)f);
    soc_puts(" push ");
    soc_putdec((int32_t)fft_push_cycles);
    soc_puts(" pop ");
    soc_putdec((int32_t)fft_pop_cycles);
    soc_putc('\n');
  }
  if (FFT_FRAME_COUNT != VEC_FRAMES) FAIL_AT(8, FFT_FRAME_COUNT);
  uint32_t st = FFT_STATUS;
  if (((st & FFT_ST_EARLY) != 0) != VEC_EXP_EARLY_TLAST) FAIL_AT(9, st);
  if (((st & FFT_ST_MISSING) != 0) != VEC_EXP_MISSING_TLAST) FAIL_AT(10, st);
  if (!(st & FFT_ST_DONE)) FAIL_AT(11, st);
  FFT_STATUS = FFT_ST_STICKY;  // W1C
  if (FFT_STATUS & (FFT_ST_STICKY | FFT_ST_ERROR)) FAIL_AT(12, FFT_STATUS);
  if (TIMER_BUS_ERR & 0x1Fu) FAIL_AT(13, TIMER_BUS_ERR);
  soc_puts(VEC_NAME ": PASS\n");
  return 0;
}
