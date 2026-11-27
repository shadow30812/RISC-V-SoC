// fft_drv.h -- firmware driver for the FFT accelerator (docs/architecture.md 7).
//
// Firmware rules: F1 push a frame only after popping the previous one;
// F2 a frame is exactly N beats, the last written to TX DATA_LAST (or fewer,
// ending in DATA_LAST, to provoke ERR_EARLY_TLAST); F3 write SCALE / CONFIG
// before the frame's first push; F4 read SAT_COUNT / PEAK_EXP after popping
// the frame's last beat; F5 word MMIO only.
#ifndef FFT_DRV_H
#define FFT_DRV_H

#include "soc.h"

#define FFT_VERSION_V100 0x46010000u
#define FFT_ST_BUSY       (1u << 0)
#define FFT_ST_DONE       (1u << 1)
#define FFT_ST_ERROR      (1u << 2)
#define FFT_ST_SAT        (1u << 3)
#define FFT_ST_EARLY      (1u << 4)
#define FFT_ST_MISSING    (1u << 5)
#define FFT_ST_STICKY     (FFT_ST_DONE | FFT_ST_SAT | FFT_ST_EARLY | FFT_ST_MISSING)
#define FFT_OUT_W         16

// cycle counts of the last fft_push_frame / fft_pop_frame (clk_cpu, TIMER)
extern uint32_t fft_push_cycles, fft_pop_cycles;

// check VERSION and CONFIG.LOG2_N, clear sticky STATUS and FRAME_COUNT,
// set SCALE: 0 on success, else a nonzero code
int fft_init(uint32_t log2n, uint32_t out_shift);
// push n beats; the last goes to DATA_LAST
void fft_push_frame(const uint32_t *x, uint32_t n);
// pop n beats into y; returns STATUS of the RX port after the last pop
uint32_t fft_pop_frame(uint32_t *y, uint32_t n);
// the CONFIG.S_MAX field
uint32_t fft_s_max(void);
// next OUT_SHIFT from the last frame's PEAK_EXP (fft_amba interface 5):
// clamp(PEAK_EXP - (OUT_W - 1), 0, S_MAX)
uint32_t fft_autoscale(void);

#endif
