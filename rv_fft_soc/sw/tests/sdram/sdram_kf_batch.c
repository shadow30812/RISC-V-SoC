// sdram_kf_batch.c -- the Kalman batch from SDRAM (plan section 6): a batch longer than the 16 KB data RAM
// could hold, through Project 6's DMA batch mode (sw/tests/kf/kf_batch.c, which runs 200 steps from the data
// RAM and is the baseline on the same build).
//
// The inputs are Project 6's open-loop sequence (kf_ol_in) written KF_LONG_REPS times into SDRAM through the
// window (untimed): KF_LONG_STEPS steps, 3 words each. The DMA streams them to kf_accel and the estimates back
// into SDRAM, one MM2S and one S2MM transfer per step kept back to back through the NEXT registers, as in
// kf_batch.c. Inputs and estimates together are 56 KB. Checked: both channels' COMPLETED counts, no error
// flags, STEP_COUNT, the first KF_OL_STEPS steps' estimate words against kf_ol_x, the last step's against
// kf_long_last, and a 32-bit FNV-1a hash over all KF_LONG_STEPS x 4 estimate words against
// sw/gen_kf_long.py's (the bit-exact model stepped on the same words). Prints the cycles per step.
#define SDRAM_TEST "sdram_kf_batch"
#include "sdram_common.h"
#include "kf_drv.h"
#include "kf_cartpole.h"
#include "kf_batch_long.h"
#include "dma_drv.h"

#define X_OFF 0x00A00000u
#define Y_OFF 0x00B00000u
#define X_STEP(q) ((const volatile uint32_t *)(SDRAM_WIN_BASE + X_OFF + 4u * KF_N_IN * (q)))
#define Y_STEP(q) ((volatile uint32_t *)(SDRAM_WIN_BASE + Y_OFF + 4u * KF_N * (q)))

static void queue_step(uint32_t q) {
  dma_queue(DMA_S2MM, Y_STEP(q), KF_N, DMA_CTL_DEFAULT);
  dma_queue(DMA_MM2S, X_STEP(q), KF_N_IN, DMA_CTL_DEFAULT);
}

int main(void) {
  if (!sdram_wait_init(SDRAM_INIT_POLLS)) FAIL_AT(1, SDRAM_REG(STATUS));
  kf_load(kf_write_addr, kf_write_data, KF_N_WRITES);
  KF_OUT_EXP_REG = (uint32_t)KF_OUT_EXP;
  for (uint32_t rep = 0; rep < KF_LONG_REPS; rep++)
    sdram_put(X_OFF + 4u * KF_N_IN * KF_OL_STEPS * rep, (const uint32_t *)kf_ol_in, KF_N_IN * KF_OL_STEPS);
  int r = dma_init();
  if (r) FAIL_AT(2, r);
  DMA_MODE = DMA_MODE_DMA | DMA_MODE_TARGET_KF | DMA_MODE_ERR;
  if (DMA_MODE != (DMA_MODE_DMA | DMA_MODE_TARGET_KF)) FAIL_AT(60, DMA_MODE);
  KF_CONTROL = KF_CTL_BATCH;
  uint32_t base_s = DMA_COMPLETED(DMA_S2MM), base_m = DMA_COMPLETED(DMA_MM2S);
  uint32_t t0 = TIMER_CYCLE_LO;
  dma_start(DMA_S2MM, Y_STEP(0), KF_N, DMA_CTL_DEFAULT);          // D3: S2MM armed before MM2S
  dma_start(DMA_MM2S, X_STEP(0), KF_N_IN, DMA_CTL_DEFAULT);
  queue_step(1);
  uint32_t queued = 2;
  while (DMA_COMPLETED(DMA_S2MM) - base_s < KF_LONG_STEPS) {
    if (queued < KF_LONG_STEPS && !((DMA_STATUS(DMA_S2MM) | DMA_STATUS(DMA_MM2S)) & DMA_ST_NEXT)) {
      queue_step(queued);
      queued++;
    }
  }
  dma_wait(DMA_MM2S);
  dma_wait(DMA_S2MM);
  uint32_t cyc = TIMER_CYCLE_LO - t0;
  KF_CONTROL = 0;
  if (DMA_COMPLETED(DMA_S2MM) - base_s != KF_LONG_STEPS) FAIL_AT(62, DMA_COMPLETED(DMA_S2MM) - base_s);
  if (DMA_COMPLETED(DMA_MM2S) - base_m != KF_LONG_STEPS) FAIL_AT(63, DMA_COMPLETED(DMA_MM2S) - base_m);
  if ((DMA_STATUS(DMA_S2MM) | DMA_STATUS(DMA_MM2S)) & DMA_ST_ERROR) FAIL_AT(64, DMA_STATUS(DMA_S2MM));
  if (KF_STATUS & KF_ST_ERRORS) FAIL_AT(65, KF_STATUS);
  if (KF_STEP_COUNT != KF_LONG_STEPS) FAIL_AT(66, KF_STEP_COUNT);
  for (uint32_t i = 0; i < KF_OL_STEPS * KF_N; i++)
    if ((int32_t)Y_STEP(0)[i] != kf_ol_x[i]) FAIL_AT(67, i);
  for (uint32_t i = 0; i < KF_N; i++)
    if ((int32_t)Y_STEP(KF_LONG_STEPS - 1u)[i] != kf_long_last[i]) FAIL_AT(68, i);
  uint32_t h = 0x811C9DC5u;
  for (uint32_t i = 0; i < KF_LONG_STEPS * KF_N; i++) {
    h ^= Y_STEP(0)[i];
    h *= 0x01000193u;
  }
  if (h != KF_LONG_HASH) FAIL_AT(69, h);
  if (SDRAM_REG(STATUS) & SDRAM_ST_ERRORS) FAIL_AT(70, SDRAM_REG(STATUS));
  if (TIMER_BUS_ERR & 0x1Fu) FAIL_AT(71, TIMER_BUS_ERR);
  if (faults) FAIL_AT(72, fault_addr);
  DMA_MODE = DMA_MODE_PIO;
  if (DMA_MODE != DMA_MODE_PIO) FAIL_AT(73, DMA_MODE);
  soc_puts(SDRAM_TEST ": PASS, steps ");
  soc_putdec(KF_LONG_STEPS);
  soc_puts(" cycles ");
  soc_putdec((int32_t)cyc);
  soc_puts(" per step ");
  soc_putdec((int32_t)(cyc / KF_LONG_STEPS));
  soc_putc('\n');
  return 0;
}
