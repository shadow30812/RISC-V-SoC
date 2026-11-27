// sdram_stream_body.h -- FFT streaming with every buffer in SDRAM (plan section 6: FFT from SDRAM,
// double-buffered streaming; Project 7 Phase 10 benchmarks). Include after defining SDRAM_TEST, with
// soc.h and vec_stream_n256.h included.
//
// The same stream as Project 5's DMA_TEST_MODE 3 (sw/tests/dma_test_body.h): frames back to back, three
// result buffers, the DMA's NEXT registers refilled as soon as both are free, the CPU only re-queueing.
// The difference is where the data lives: the stream vector set's input frames are copied into SDRAM
// first (untimed), and the DMA reads them from there and writes its results to three buffers in SDRAM.
// The baseline is Project 5's own test (tests/gen_dma/dma_stream_stream_n256) on the same build, with
// its buffers in the data RAM.
//
// stream_run checks what Project 5's test checks: both channels' COMPLETED counts, no error, the FFT's
// frame count and error bits, and the last three result buffers word by word (read back through the
// window). With cpu = 1 the CPU also makes one random SDRAM access per poll (cpu_op, sdram_interf.c).
#include "sdram_common.h"
#include "fft_drv.h"
#include "dma_drv.h"

#define X_OFF 0x00100000u          // the input frames, at their offsets in vec_stim
#define Y_OFF 0x00200000u          // three result buffers
#define X_FRAME(f) ((const volatile uint32_t *)(SDRAM_WIN_BASE + X_OFF + 4u * vec_frame_off[f]))
#define Y_BUF(k)   ((volatile uint32_t *)(SDRAM_WIN_BASE + Y_OFF + 4u * VEC_N * ((k) % 3u)))

static inline uint32_t rd_mcycle(void) {
  uint32_t v;
  __asm__ volatile("csrr %0, mcycle" : "=r"(v));
  return v;
}

// the input frames into SDRAM (again after every ADDR_MAP change: the map moves every word)
static inline void stream_load(void) {
  for (uint32_t f = 0; f < VEC_FRAMES; f++)
    sdram_put(X_OFF + 4u * vec_frame_off[f], &vec_stim[vec_frame_off[f]], vec_frame_len[f]);
}

static inline void stream_queue(uint32_t q) {
  uint32_t f = q % VEC_FRAMES;
  dma_queue(DMA_S2MM, Y_BUF(q), VEC_N, DMA_CTL_DEFAULT);
  dma_queue(DMA_MM2S, X_FRAME(f), vec_frame_len[f], DMA_CTL_DEFAULT);
}

#ifdef STREAM_WITH_CPU
static int cpu_op(void);
#endif

// frames >= 3; returns 0 or the FAIL_CODE; *cyc: clk_cpu cycles from arming to both channels done
static inline int stream_run(uint32_t frames, int cpu, uint32_t *cyc) {
  (void)cpu;
  uint32_t fc0 = FFT_FRAME_COUNT;
  uint32_t base_s = DMA_COMPLETED(DMA_S2MM), base_m = DMA_COMPLETED(DMA_MM2S);
  uint32_t t0 = TIMER_CYCLE_LO;
  dma_start(DMA_S2MM, Y_BUF(0), VEC_N, DMA_CTL_DEFAULT);       // D3: S2MM armed before MM2S
  dma_start(DMA_MM2S, X_FRAME(0), vec_frame_len[0], DMA_CTL_DEFAULT);
  stream_queue(1);
  uint32_t queued = 2;
  for (uint32_t k = 0; k < frames; k++) {
    // frame k may use buffer k % 3 only after frame k - 3 there is done: queue frame q <= k + 2
    while (DMA_COMPLETED(DMA_S2MM) - base_s < k + 1) {
      if (queued < frames && queued <= k + 2 && !((DMA_STATUS(DMA_S2MM) | DMA_STATUS(DMA_MM2S)) & DMA_ST_NEXT)) {
        stream_queue(queued);
        queued++;
      }
#ifdef STREAM_WITH_CPU
      if (cpu) {
        int e = cpu_op();
        if (e) return e;
      }
#endif
    }
    if (DMA_STATUS(DMA_S2MM) & DMA_ST_ERROR) FAIL_AT(41, k);
    if (queued < frames && queued <= k + 3 && !((DMA_STATUS(DMA_S2MM) | DMA_STATUS(DMA_MM2S)) & DMA_ST_NEXT)) {
      stream_queue(queued);
      queued++;
    }
  }
  dma_wait(DMA_MM2S);
  dma_wait(DMA_S2MM);
  *cyc = TIMER_CYCLE_LO - t0;
  if (DMA_COMPLETED(DMA_S2MM) - base_s != frames) FAIL_AT(42, DMA_COMPLETED(DMA_S2MM) - base_s);
  if (DMA_COMPLETED(DMA_MM2S) - base_m != frames) FAIL_AT(43, DMA_COMPLETED(DMA_MM2S) - base_m);
  if ((DMA_STATUS(DMA_S2MM) | DMA_STATUS(DMA_MM2S)) & DMA_ST_ERROR) FAIL_AT(44, DMA_STATUS(DMA_S2MM));
  for (uint32_t k = frames - 3; k < frames; k++)
    for (uint32_t i = 0; i < VEC_N; i++)
      if (Y_BUF(k)[i] != vec_exp[(k % VEC_FRAMES) * VEC_N + i]) FAIL_AT(45, k * VEC_N + i);
  if (FFT_FRAME_COUNT - fc0 != frames) FAIL_AT(46, FFT_FRAME_COUNT - fc0);
  if (FFT_STATUS & FFT_ST_ERROR) FAIL_AT(47, FFT_STATUS);
  if (SDRAM_REG(STATUS) & SDRAM_ST_ERRORS) FAIL_AT(48, SDRAM_REG(STATUS));
  return 0;
}

// the controller's counters over the last stream (snapshotted together), all 16 in register order, as one line:
// "SDCTR <tag> reads writes row_hits row_empty row_confl acts pres refs ref_maxowed data_cyc en_cyc turns
//  raw_holds age_esc rlat_sum rlat_max"
static inline void stream_counters(const char *tag) {
  sdram_snapshot();
  soc_puts("SDCTR ");
  soc_puts(tag);
  for (uint32_t i = 0; i < 16; i++) {
    soc_putc(' ');
    soc_putdec((int32_t)REG32(SDRAM_CSR_BASE + offsetof(sdram_ctrl_regs_t, COUNTERS) + 4u * i));
  }
  soc_putc('\n');
}

// the stream's setup, once: the controller up, the FFT at the stream set's single SCALE, the DMA
static inline int stream_setup(void) {
  if (!sdram_wait_init(SDRAM_INIT_POLLS)) FAIL_AT(1, SDRAM_REG(STATUS));
  int r = fft_init(VEC_LOG2N, vec_shift[0]);
  if (r) FAIL_AT(2, r);
  for (uint32_t f = 1; f < VEC_FRAMES; f++)
    if (vec_shift[f] != vec_shift[0]) FAIL_AT(40, f);
  r = dma_init();
  if (r) FAIL_AT(3, r);
  return 0;
}
