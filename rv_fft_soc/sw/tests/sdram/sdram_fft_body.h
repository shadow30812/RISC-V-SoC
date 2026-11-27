// sdram_fft_body.h -- the FFT with its data in SDRAM, moved by the DMA through the crossbar
// (docs/sdram_integration.md section 5: sdram_dma, sdram_fft). Include after a vector header, with
// SDRAM_X (the samples are read from SDRAM) and / or SDRAM_Y (the results are written to SDRAM) set to 1;
// the other side is the data RAM, as in v2.0.
// Per frame: the samples are copied into SDRAM through the window (SDRAM_X), the DMA runs the frame
// (S2MM first, rule D3), and every result word is compared with the reference: read back through the
// window (SDRAM_Y) or from the data RAM. Then the controller's counters, snapshotted over the whole run:
// READS / WRITES must equal the AXI bursts the DMA issued to SDRAM (bursts of 2^DMA_BL beats, or fewer at
// a frame's end; the CPU's window accesses are single bursts and are counted separately here), DATA_CYC
// at least the words moved divided by the words per DQ cycle, and no error bit.
#include "sdram_common.h"
#include "fft_drv.h"
#include "dma_drv.h"

#ifndef SDRAM_X
#define SDRAM_X 0
#endif
#ifndef SDRAM_Y
#define SDRAM_Y 0
#endif
#define X_OFF 0x00100000u          // 1 MB into the device
#define Y_OFF 0x00200000u

#if !SDRAM_Y
static uint32_t y[VEC_N];
#endif

// AXI bursts the DMA issues for len words in bursts of 2^bl beats (none crosses 4 KB at these offsets)
static uint32_t bursts(uint32_t len, uint32_t bl) {
  uint32_t b = 1u << bl;
  return (len + b - 1u) / b;
}

int main(void) {
  if (!sdram_wait_init(SDRAM_INIT_POLLS)) FAIL_AT(1, SDRAM_REG(STATUS));
  int r = fft_init(VEC_LOG2N, vec_shift[0]);
  if (r) FAIL_AT(2, r);
  r = dma_init();
  if (r) FAIL_AT(3, r);
  uint32_t dq = sdram_dq_width();
  uint32_t win_rd = 0, win_wr = 0, dma_rd = 0, dma_wr = 0, words = 0, cyc_total = 0;
  sdram_clear_counters();
  for (uint32_t f = 0; f < VEC_FRAMES; f++) {
    FFT_SCALE = vec_shift[f];
#if SDRAM_X
    sdram_put(X_OFF, &vec_stim[vec_frame_off[f]], vec_frame_len[f]);
    win_wr += vec_frame_len[f];
    const uint32_t *x = (const uint32_t *)(SDRAM_WIN_BASE + X_OFF);
    dma_rd += bursts(vec_frame_len[f], DMA_BL);
    words += vec_frame_len[f];
#else
    const uint32_t *x = &vec_stim[vec_frame_off[f]];
#endif
#if SDRAM_Y
    uint32_t *yp = (uint32_t *)(SDRAM_WIN_BASE + Y_OFF);
    dma_wr += bursts(VEC_N, DMA_BL);
    words += VEC_N;
#else
    uint32_t *yp = y;
#endif
    uint32_t t0 = TIMER_CYCLE_LO;
    uint32_t st = dma_fft_frame(x, vec_frame_len[f], yp, VEC_N, DMA_CTL_DEFAULT);
    cyc_total += TIMER_CYCLE_LO - t0;
    uint32_t ss = st & 0xFFFFu, sm = st >> 16;
    if (ss & (DMA_ST_ERROR | DMA_ST_OVERFLOW) || !(ss & DMA_ST_DONE)) FAIL_AT(4, ss);
    if (sm & DMA_ST_ERROR || !(sm & DMA_ST_DONE)) FAIL_AT(5, sm);
    DMA_STATUS(DMA_MM2S) = DMA_ST_DONE;
    DMA_STATUS(DMA_S2MM) = DMA_ST_DONE;
    if (DMA_ACTUAL(DMA_S2MM) != VEC_N) FAIL_AT(6, DMA_ACTUAL(DMA_S2MM));
    for (uint32_t i = 0; i < VEC_N; i++) {
#if SDRAM_Y
      uint32_t v = SDRAM_WORD(Y_OFF + 4u * i);
      win_rd++;
#else
      uint32_t v = y[i];
#endif
      if (v != vec_exp[f * VEC_N + i]) FAIL_AT(7, f * VEC_N + i);
    }
    uint32_t peak = FFT_PEAK_EXP;
    if (!(peak >> 31) || (peak & 0x1Fu) != (vec_stats[f] >> 24)) FAIL_AT(8, f);
    if (FFT_SAT_COUNT != (vec_stats[f] & 0xFFFFFFu)) FAIL_AT(9, f);
  }
  sdram_snapshot();
  if (FFT_FRAME_COUNT != VEC_FRAMES) FAIL_AT(10, FFT_FRAME_COUNT);
  if (SDRAM_CTR(READS) != win_rd + dma_rd) FAIL_AT(11, SDRAM_CTR(READS));
  if (SDRAM_CTR(WRITES) != win_wr + dma_wr) FAIL_AT(12, SDRAM_CTR(WRITES));
  // every word moved occupies DQ for 32 / dq cycles; a burst may also carry masked or unused beats
  uint32_t min_cyc = (win_rd + win_wr + words) * (32u / dq);
  if (SDRAM_CTR(DATA_CYC) < min_cyc) FAIL_AT(13, SDRAM_CTR(DATA_CYC));
  if (SDRAM_REG(STATUS) & SDRAM_ST_ERRORS) FAIL_AT(14, SDRAM_REG(STATUS));
  if (TIMER_BUS_ERR & 0x1Fu) FAIL_AT(15, TIMER_BUS_ERR);
  if (faults) FAIL_AT(16, fault_addr);
  DMA_MODE = DMA_MODE_PIO;
  soc_puts(SDRAM_TEST ": dq ");
  soc_putdec((int32_t)dq);
  soc_puts(" dma cycles ");
  soc_putdec((int32_t)cyc_total);
  soc_puts(" reads ");
  soc_putdec((int32_t)SDRAM_CTR(READS));
  soc_puts(" writes ");
  soc_putdec((int32_t)SDRAM_CTR(WRITES));
  soc_puts(" row hits ");
  soc_putdec((int32_t)SDRAM_CTR(ROW_HITS));
  soc_puts(" data cycles ");
  soc_putdec((int32_t)SDRAM_CTR(DATA_CYC));
  soc_puts("\n" SDRAM_TEST ": PASS\n");
  return 0;
}
