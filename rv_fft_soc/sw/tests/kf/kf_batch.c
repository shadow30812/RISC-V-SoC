// kf_batch.c -- batch mode through the DMA (docs/kf_integration.md section 7, Phase 9).
//
// The DMA's streams go to kf_accel (MODE = DMA | TARGET), kf_top runs in BATCH mode (a step starts when
// the engine is idle and the TX FIFO holds a word), and the 200 open-loop steps stream from RAM: one MM2S
// transfer of the step's 3 input words (TLAST on the last) and one S2MM transfer of its 4 estimate words
// (S2MM completes on kf_accel's TLAST), kept back to back through the NEXT registers. The CPU only
// re-queues. Then: every one of the 800 words equal to kf_fixed.py's, STEP_COUNT, no error flags, both
// channels' COMPLETED counts, MODE back to PIO. Prints the clk_cpu cycles per step (throughput).
#define KF_TEST "kf_batch"
#include "kf_common.h"
#include "dma_drv.h"

static int32_t y[KF_OL_STEPS * KF_N];

static void queue_step(uint32_t q) {
  dma_queue(DMA_S2MM, &y[KF_N * q], KF_N, DMA_CTL_DEFAULT);
  dma_queue(DMA_MM2S, &kf_ol_in[KF_N_IN * q], KF_N_IN, DMA_CTL_DEFAULT);
}

int main(void) {
  kf_setup();
  DMA_STATUS(DMA_MM2S) = DMA_ST_W1C;
  DMA_STATUS(DMA_S2MM) = DMA_ST_W1C;
  DMA_MODE = DMA_MODE_DMA | DMA_MODE_TARGET_KF | DMA_MODE_ERR;
  if (DMA_MODE != (DMA_MODE_DMA | DMA_MODE_TARGET_KF)) FAIL_AT(60, DMA_MODE);
  if ((KF_TX_STATUS & 0xFFFFu) != 0) FAIL_AT(61, KF_TX_STATUS);   // the PIO port sees no space now
  KF_CONTROL = KF_CTL_BATCH;
  uint32_t base_s = DMA_COMPLETED(DMA_S2MM), base_m = DMA_COMPLETED(DMA_MM2S);
  uint32_t t0 = TIMER_CYCLE_LO;
  dma_start(DMA_S2MM, &y[0], KF_N, DMA_CTL_DEFAULT);          // D3: S2MM armed before MM2S
  dma_start(DMA_MM2S, &kf_ol_in[0], KF_N_IN, DMA_CTL_DEFAULT);
  queue_step(1);
  uint32_t queued = 2;
  while (DMA_COMPLETED(DMA_S2MM) - base_s < KF_OL_STEPS) {
    if (queued < KF_OL_STEPS && !((DMA_STATUS(DMA_S2MM) | DMA_STATUS(DMA_MM2S)) & DMA_ST_NEXT)) {
      queue_step(queued);
      queued++;
    }
  }
  dma_wait(DMA_MM2S);
  dma_wait(DMA_S2MM);
  uint32_t cyc = TIMER_CYCLE_LO - t0;
  dma_rx_coherent();
  KF_CONTROL = 0;
  if (DMA_COMPLETED(DMA_S2MM) - base_s != KF_OL_STEPS) FAIL_AT(62, DMA_COMPLETED(DMA_S2MM) - base_s);
  if (DMA_COMPLETED(DMA_MM2S) - base_m != KF_OL_STEPS) FAIL_AT(63, DMA_COMPLETED(DMA_MM2S) - base_m);
  if ((DMA_STATUS(DMA_S2MM) | DMA_STATUS(DMA_MM2S)) & DMA_ST_ERROR) FAIL_AT(64, DMA_STATUS(DMA_S2MM));
  if (KF_STATUS & KF_ST_ERRORS) FAIL_AT(65, KF_STATUS);
  if (KF_STEP_COUNT != KF_OL_STEPS) FAIL_AT(66, KF_STEP_COUNT);
  for (int i = 0; i < KF_OL_STEPS * KF_N; i++)
    if (y[i] != kf_ol_x[i]) FAIL_AT(67, i);
  DMA_MODE = DMA_MODE_PIO;
  if (DMA_MODE != DMA_MODE_PIO) FAIL_AT(68, DMA_MODE);
  soc_puts("kf_batch: PASS, steps ");
  soc_putdec(KF_OL_STEPS);
  soc_puts(" cycles ");
  soc_putdec((int32_t)cyc);
  soc_puts(" per step ");
  soc_putdec((int32_t)(cyc / KF_OL_STEPS));
  soc_putc('\n');
  return 0;
}
