// sdram_err.c -- DMA bursts that fail, and the system going on (docs/sdram_integration.md sections 2, 5).
//
// 1. MM2S from 0x7000_0000, which no crossbar slave decodes: the crossbar answers DECERR. The DMA stops at
//    the end of that burst with ERROR, response code 3 and ERR_ADDR = the address (dma_design.md 5.4); the
//    failing burst still reaches the FFT, as zeros ending in TLAST, so the FFT sees an early TLAST and its
//    frame (zero-padded) is all zero, which S2MM writes to the data RAM.
// 2. MM2S from the first byte beyond the SDRAM device: the controller answers SLVERR (code 2) without
//    touching the device and sets its STATUS.ERR_RANGE.
// 3. A normal frame from SDRAM to SDRAM afterwards is correct: an error leaves nothing stuck.
#define SDRAM_TEST "sdram_err"
#include "soc.h"
#include "vec_random_n256.h"
#include "sdram_common.h"
#include "fft_drv.h"
#include "dma_drv.h"

#define X_OFF 0x00100000u
#define Y_OFF 0x00200000u
static uint32_t y[VEC_N];

// one frame whose MM2S fails at its first burst; returns 0 or a failure code
static int bad_frame(uint32_t addr, uint32_t resp) {
  for (uint32_t i = 0; i < VEC_N; i++) y[i] = 0xDEADBEEFu;
  uint32_t st = dma_fft_frame((const uint32_t *)addr, VEC_N, y, VEC_N, DMA_CTL_DEFAULT);
  uint32_t ss = st & 0xFFFFu, sm = st >> 16;
  if (!(sm & DMA_ST_ERROR) || DMA_ST_RESP(sm) != resp) return 1;
  if (DMA_ERR_ADDR(DMA_MM2S) != addr) return 2;
  if (!(ss & DMA_ST_DONE) || (ss & DMA_ST_ERROR)) return 3;
  for (uint32_t i = 0; i < VEC_N; i++)
    if (y[i] != 0u) return 4;
  if (!(FFT_STATUS & FFT_ST_EARLY)) return 5;
  FFT_STATUS = FFT_ST_STICKY;                      // W1C
  DMA_STATUS(DMA_MM2S) = DMA_ST_W1C;
  DMA_STATUS(DMA_S2MM) = DMA_ST_W1C;
  return 0;
}

int main(void) {
  if (!sdram_wait_init(SDRAM_INIT_POLLS)) FAIL_AT(1, SDRAM_REG(STATUS));
  int r = fft_init(VEC_LOG2N, vec_shift[0]);
  if (r) FAIL_AT(2, r);
  r = dma_init();
  if (r) FAIL_AT(3, r);
  FFT_SCALE = vec_shift[0];
  r = bad_frame(0x70000000u, 3u);                  // DECERR from the crossbar
  if (r) FAIL_AT(10 + r, DMA_STATUS(DMA_MM2S));
  if (SDRAM_REG(STATUS) & SDRAM_ST_ERRORS) FAIL_AT(16, SDRAM_REG(STATUS));   // the controller saw nothing
  uint32_t beyond = SDRAM_WIN_BASE + sdram_bytes();
  r = bad_frame(beyond, 2u);                       // SLVERR from the controller
  if (r) FAIL_AT(20 + r, DMA_STATUS(DMA_MM2S));
  if (!(SDRAM_REG(STATUS) & SDRAM_BIT(STATUS, ERR_RANGE))) FAIL_AT(26, SDRAM_REG(STATUS));
  SDRAM_REG(STATUS) = SDRAM_ST_ERRORS;
  // a normal frame afterwards
  sdram_put(X_OFF, &vec_stim[vec_frame_off[0]], vec_frame_len[0]);
  uint32_t st = dma_fft_frame((const uint32_t *)(SDRAM_WIN_BASE + X_OFF), vec_frame_len[0],
                              (uint32_t *)(SDRAM_WIN_BASE + Y_OFF), VEC_N, DMA_CTL_DEFAULT);
  if ((st & (DMA_ST_ERROR | (DMA_ST_ERROR << 16))) || !(st & DMA_ST_DONE)) FAIL_AT(30, st);
  for (uint32_t i = 0; i < VEC_N; i++)
    if (SDRAM_WORD(Y_OFF + 4u * i) != vec_exp[i]) FAIL_AT(31, i);
  if (SDRAM_REG(STATUS) & SDRAM_ST_ERRORS) FAIL_AT(32, SDRAM_REG(STATUS));
  if (TIMER_BUS_ERR & (BUS_ERR_WDT | BUS_ERR_ORPHAN)) FAIL_AT(33, TIMER_BUS_ERR);
  DMA_MODE = DMA_MODE_PIO;
  soc_puts(SDRAM_TEST ": PASS\n");
  return 0;
}
