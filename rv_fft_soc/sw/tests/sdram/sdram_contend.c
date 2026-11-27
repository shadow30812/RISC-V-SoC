// sdram_contend.c -- CPU accesses to the SDRAM window while the DMA streams to and from SDRAM
// (docs/sdram_integration.md sections 3 and 5).
//
// Each frame of the random set (N = 256) runs with its samples and results in SDRAM; while both DMA
// channels are busy, the CPU writes and reads back its own SDRAM words (a separate region, so the values
// are known) as fast as it can. Every value must be correct, the FFT results as in sdram_fft, and no
// access may trip the interconnect's watchdog. The bench reports the longest MMIO stall of the run (STATS
// max_mmio_stall): the measured worst case of a CPU access waiting behind DMA bursts at the crossbar and
// inside the controller. The run script requires WDT_CYCLES to be at least 4 times that (architecture.md 8).
#define SDRAM_TEST "sdram_contend"
#include "soc.h"
#include "vec_random_n256.h"
#include "sdram_common.h"
#include "fft_drv.h"
#include "dma_drv.h"

#define X_OFF   0x00100000u
#define Y_OFF   0x00200000u
#define CPU_OFF 0x00300000u        // the CPU's own words: a different row and bank from the DMA's

int main(void) {
  if (!sdram_wait_init(SDRAM_INIT_POLLS)) FAIL_AT(1, SDRAM_REG(STATUS));
  int r = fft_init(VEC_LOG2N, vec_shift[0]);
  if (r) FAIL_AT(2, r);
  r = dma_init();
  if (r) FAIL_AT(3, r);
  uint32_t cpu_ops = 0, seq = 0, min_ops = 0xFFFFFFFFu;
  for (uint32_t f = 0; f < VEC_FRAMES; f++) {
    FFT_SCALE = vec_shift[f];
    sdram_put(X_OFF, &vec_stim[vec_frame_off[f]], vec_frame_len[f]);
    dma_start(DMA_S2MM, (uint32_t *)(SDRAM_WIN_BASE + Y_OFF), VEC_N, DMA_CTL_DEFAULT);
    dma_start(DMA_MM2S, (const uint32_t *)(SDRAM_WIN_BASE + X_OFF), vec_frame_len[f], DMA_CTL_DEFAULT);
    // while either channel is busy: write a word, read it back, alternating over 64 words
    uint32_t ops0 = cpu_ops;
    while ((DMA_STATUS(DMA_MM2S) | DMA_STATUS(DMA_S2MM)) & DMA_ST_BUSY) {
      uint32_t a = CPU_OFF + 4u * (seq & 63u);
      uint32_t v = 0xC0DE0000u ^ (seq * 0x9E3779B9u);
      SDRAM_WORD(a) = v;
      if (SDRAM_WORD(a) != v) FAIL_AT(4, seq);
      seq++;
      cpu_ops += 2;
    }
    if (cpu_ops - ops0 < min_ops) min_ops = cpu_ops - ops0;
    uint32_t ss = DMA_STATUS(DMA_S2MM), sm = DMA_STATUS(DMA_MM2S);
    if (ss & (DMA_ST_ERROR | DMA_ST_OVERFLOW) || !(ss & DMA_ST_DONE)) FAIL_AT(5, ss);
    if (sm & DMA_ST_ERROR || !(sm & DMA_ST_DONE)) FAIL_AT(6, sm);
    DMA_STATUS(DMA_MM2S) = DMA_ST_DONE;
    DMA_STATUS(DMA_S2MM) = DMA_ST_DONE;
    for (uint32_t i = 0; i < VEC_N; i++)
      if (SDRAM_WORD(Y_OFF + 4u * i) != vec_exp[f * VEC_N + i]) FAIL_AT(7, f * VEC_N + i);
  }
  // the last 64 words the CPU wrote are all still there
  for (uint32_t k = (seq > 64u ? seq - 64u : 0u); k < seq; k++)
    if (SDRAM_WORD(CPU_OFF + 4u * (k & 63u)) != (0xC0DE0000u ^ (k * 0x9E3779B9u))) FAIL_AT(8, k);
  // the CPU really ran alongside the DMA in every frame: each access waits behind DMA bursts (up to about
  // 300 cycles measured), so a frame of about 13,000 cycles leaves room for a few dozen, not hundreds
  if (min_ops < 8u) FAIL_AT(9, min_ops);
  if (SDRAM_REG(STATUS) & SDRAM_ST_ERRORS) FAIL_AT(10, SDRAM_REG(STATUS));
  if (TIMER_BUS_ERR & 0x1Fu) FAIL_AT(11, TIMER_BUS_ERR);
  if (faults) FAIL_AT(12, fault_addr);
  DMA_MODE = DMA_MODE_PIO;
  soc_puts(SDRAM_TEST ": cpu accesses during dma ");
  soc_putdec((int32_t)cpu_ops);
  soc_puts(" (fewest in a frame ");
  soc_putdec((int32_t)min_ops);
  soc_puts(")");
  soc_puts("\n" SDRAM_TEST ": PASS\n");
  return 0;
}
