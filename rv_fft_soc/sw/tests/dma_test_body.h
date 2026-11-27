// dma_test_body.h -- the FFT firmware test with the DMA moving the samples
// (Project 5). Same vector sets and the same checks as fft_test_body.h
// (programmed I/O); only the data movement differs. Include after a vector
// header, with DMA_TEST_MODE set:
//   1  polling     per frame: arm S2MM, arm MM2S, poll both STATUS registers
//   3  stream      STREAM_FRAMES frames back to back: three result buffers, the
//                  NEXT registers refilled as soon as both are free (counted with
//                  COMPLETED); the CPU only re-queues. Checked: every frame's
//                  ACTUAL_LENGTH, the last three buffers word by word (the bench's
//                  stream scoreboards check every beat of every frame)
//   4  overlap     as 3, but while later frames are in flight the CPU computes the
//                  power spectrum |X|^2 of each finished frame (M extension) and
//                  sums it; the 64-bit sum over all frames must equal the sum
//                  computed from the reference outputs before the timed run
//   2  interrupt   per frame: arm both with IRQ_EN, sleep in WFI; the handler
//                  dispatches on INTC CLAIM and clears the DMA's DONE bits. The
//                  printed "wfi" figure is the cycles from arming to waking with
//                  both done (the CPU is free for other work in that time)
// For each frame: SCALE (from the vector set, or auto-scaled from the previous
// frame's PEAK_EXP), the DMA frame, then every result word, S2MM's
// ACTUAL_LENGTH, SAT_COUNT and PEAK_EXP against the reference; finally
// FRAME_COUNT and the sticky FFT error bits. The console prints each frame's
// clk_cpu cycles (arming to both channels done) and, in mode 2, the cycles
// the CPU spent in WFI.
#include "fft_drv.h"
#include "dma_drv.h"

#ifndef DMA_TEST_MODE
#define DMA_TEST_MODE 1
#endif

#if DMA_TEST_MODE >= 3
#define STREAM_FRAMES 16
static uint32_t yb[3][VEC_N];
#else
static uint32_t y[VEC_N];
#endif

#define FAIL_AT(code, index)              \
  do {                                    \
    soc_puts(VEC_NAME ": FAIL code ");    \
    soc_putdec(code);                     \
    soc_puts(" index ");                  \
    soc_putdec((int32_t)(index));         \
    soc_putc('\n');                       \
    return FAIL_CODE(code, index);        \
  } while (0)

#if DMA_TEST_MODE == 2
static volatile uint32_t irq_done;     // bit 0 MM2S done, bit 1 S2MM done, bit 2 error
static volatile uint32_t irq_count;

uint32_t trap_handler(uint32_t mcause, uint32_t mepc, uint32_t mtval) {
  (void)mtval;
  if (mcause != 0x8000000Bu) {        // only the machine external interrupt is expected
    TIMER_TEST = TEST_FAIL(30, mcause & 0xFFFFu);
    for (;;) {
    }
  }
  uint32_t src = INTC_CLAIM;
  if (src == INTC_SRC_MM2S) {
    DMA_STATUS(DMA_MM2S) = DMA_ST_DONE;
    irq_done |= 1u;
  } else if (src == INTC_SRC_S2MM) {
    DMA_STATUS(DMA_S2MM) = DMA_ST_DONE;
    irq_done |= 2u;
  } else {
    // an error (or nothing pending): disable the sources and report it to main
    INTC_ENABLE = 0;
    irq_done |= 4u;
  }
  INTC_CLAIM = src;                    // complete
  irq_count++;
  return mepc;
}

static inline uint32_t rd_mcycle(void) {
  uint32_t v;
  __asm__ volatile("csrr %0, mcycle" : "=r"(v));
  return v;
}
#endif


#if DMA_TEST_MODE >= 3
#if DMA_TEST_MODE == 4
// |X|^2 summed over one result frame ({imag, real}, 16-bit two's complement each)
static uint64_t frame_power(const volatile uint32_t *v) {
  uint64_t sum = 0;
  for (uint32_t i = 0; i < VEC_N; i++) {
    int32_t re = (int16_t)(v[i] & 0xFFFFu), im = (int16_t)(v[i] >> 16);
    sum += (uint32_t)(re * re) + (uint32_t)(im * im);
  }
  return sum;
}
#endif

static void queue_frame(uint32_t q) {
  uint32_t f = q % VEC_FRAMES;
  dma_queue(DMA_S2MM, yb[q % 3], VEC_N, DMA_CTL_DEFAULT);
  dma_queue(DMA_MM2S, &vec_stim[vec_frame_off[f]], vec_frame_len[f], DMA_CTL_DEFAULT);
}

int main(void) {
  int r = fft_init(VEC_LOG2N, vec_shift[0]);
  if (r) FAIL_AT(1, r);
  for (uint32_t f = 1; f < VEC_FRAMES; f++)
    if (vec_shift[f] != vec_shift[0]) FAIL_AT(40, f);   // one SCALE for the whole stream
  r = dma_init();
  if (r) FAIL_AT(20, r);
#if DMA_TEST_MODE == 4
  uint64_t ref = 0, psum = 0;
  for (uint32_t k = 0; k < STREAM_FRAMES; k++) ref += frame_power(&vec_exp[(k % VEC_FRAMES) * VEC_N]);
#endif
  uint32_t base_s = DMA_COMPLETED(DMA_S2MM), base_m = DMA_COMPLETED(DMA_MM2S);
  uint32_t t0 = TIMER_CYCLE_LO;
  dma_start(DMA_S2MM, yb[0], VEC_N, DMA_CTL_DEFAULT);
  dma_start(DMA_MM2S, &vec_stim[vec_frame_off[0]], vec_frame_len[0], DMA_CTL_DEFAULT);
  queue_frame(1);
  uint32_t queued = 2;           // frames handed to the DMA
#if DMA_TEST_MODE == 4
  uint32_t busy_cpu = 0;         // cycles of |X|^2 work done while frames were in flight
#endif
  for (uint32_t k = 0; k < STREAM_FRAMES; k++) {
    // frame k may use buffer k % 3 only after frame k - 3 there is processed: queue frame q <= k + 2
    while (DMA_COMPLETED(DMA_S2MM) - base_s < k + 1) {
      if (queued < STREAM_FRAMES && queued <= k + 2 &&
          !((DMA_STATUS(DMA_S2MM) | DMA_STATUS(DMA_MM2S)) & DMA_ST_NEXT)) {
        queue_frame(queued);
        queued++;
      }
    }
    dma_rx_coherent();
    if (DMA_STATUS(DMA_S2MM) & DMA_ST_ERROR) FAIL_AT(41, k);
#if DMA_TEST_MODE == 4
    uint32_t c0 = TIMER_CYCLE_LO;
    psum += frame_power(yb[k % 3]);
    busy_cpu += TIMER_CYCLE_LO - c0;
#endif
    if (queued < STREAM_FRAMES && queued <= k + 3 &&
        !((DMA_STATUS(DMA_S2MM) | DMA_STATUS(DMA_MM2S)) & DMA_ST_NEXT)) {
      queue_frame(queued);
      queued++;
    }
  }
  dma_wait(DMA_MM2S);
  dma_wait(DMA_S2MM);
  uint32_t cyc = TIMER_CYCLE_LO - t0;
  dma_rx_coherent();
  if (DMA_COMPLETED(DMA_S2MM) - base_s != STREAM_FRAMES) FAIL_AT(42, DMA_COMPLETED(DMA_S2MM) - base_s);
  if (DMA_COMPLETED(DMA_MM2S) - base_m != STREAM_FRAMES) FAIL_AT(43, DMA_COMPLETED(DMA_MM2S) - base_m);
  if ((DMA_STATUS(DMA_S2MM) | DMA_STATUS(DMA_MM2S)) & DMA_ST_ERROR) FAIL_AT(44, DMA_STATUS(DMA_S2MM));
  for (uint32_t k = STREAM_FRAMES - 3; k < STREAM_FRAMES; k++)
    for (uint32_t i = 0; i < VEC_N; i++)
      if (yb[k % 3][i] != vec_exp[(k % VEC_FRAMES) * VEC_N + i]) FAIL_AT(45, k * VEC_N + i);
#if DMA_TEST_MODE == 4
  if (psum != ref) FAIL_AT(46, (uint32_t)(psum ^ ref));
#endif
  if (FFT_FRAME_COUNT != STREAM_FRAMES) FAIL_AT(8, FFT_FRAME_COUNT);
  if (FFT_STATUS & FFT_ST_ERROR) FAIL_AT(12, FFT_STATUS);
  if (TIMER_BUS_ERR & 0x1Fu) FAIL_AT(13, TIMER_BUS_ERR);
  DMA_MODE = DMA_MODE_PIO;
  if (DMA_MODE != DMA_MODE_PIO) FAIL_AT(26, DMA_MODE);
  soc_puts(VEC_NAME ": stream frames ");
  soc_putdec(STREAM_FRAMES);
  soc_puts(" cycles ");
  soc_putdec((int32_t)cyc);
#if DMA_TEST_MODE == 4
  soc_puts(" power_cycles ");
  soc_putdec((int32_t)busy_cpu);
#endif
  soc_puts("\n" VEC_NAME ": PASS\n");
  return 0;
}
#else
int main(void) {
  int r = fft_init(VEC_LOG2N, VEC_AUTOSCALE ? fft_s_max() : vec_shift[0]);
  if (r) FAIL_AT(1, r);
  if (fft_s_max() != VEC_S_MAX) FAIL_AT(2, fft_s_max());
  r = dma_init();
  if (r) FAIL_AT(20, r);
#if DMA_TEST_MODE == 2
  INTC_ENABLE = (1u << (INTC_SRC_MM2S - 1)) | (1u << (INTC_SRC_S2MM - 1)) | (1u << (INTC_SRC_DMA_ERR - 1));
  __asm__ volatile("csrs mie, %0" ::"r"(1u << 11));   // MEIE
  __asm__ volatile("csrs mstatus, 8");                // MIE
  uint32_t sleep_total = 0;
#endif
  uint32_t shift = VEC_AUTOSCALE ? VEC_S_MAX : vec_shift[0];
  uint32_t cyc_total = 0;
  for (uint32_t f = 0; f < VEC_FRAMES; f++) {
    if (f > 0) shift = VEC_AUTOSCALE ? fft_autoscale() : vec_shift[f];
    if (shift != vec_shift[f]) FAIL_AT(3, f);
    FFT_SCALE = shift;                           // F3: before the frame's first beat
    uint32_t t0 = TIMER_CYCLE_LO;
#if DMA_TEST_MODE == 1 && defined(DMA_MM2S_FIRST)
    // the deadlock pair's wrong order (dma_design.md section 6 rule 2): MM2S first, S2MM only
    // DMA_MM2S_FIRST cycles later; with a small RX FIFO the frame must stall, lose nothing, recover
    dma_start(DMA_MM2S, &vec_stim[vec_frame_off[f]], vec_frame_len[f], DMA_CTL_DEFAULT);
    while (TIMER_CYCLE_LO - t0 < DMA_MM2S_FIRST) {
    }
    dma_start(DMA_S2MM, y, VEC_N, DMA_CTL_DEFAULT);
    uint32_t sm = dma_wait(DMA_MM2S), ss = dma_wait(DMA_S2MM);
    dma_rx_coherent();
    uint32_t cyc = TIMER_CYCLE_LO - t0;
    if (ss & (DMA_ST_ERROR | DMA_ST_OVERFLOW) || !(ss & DMA_ST_DONE)) FAIL_AT(21, ss);
    if (sm & DMA_ST_ERROR || !(sm & DMA_ST_DONE)) FAIL_AT(22, sm);
    DMA_STATUS(DMA_MM2S) = DMA_ST_DONE;
    DMA_STATUS(DMA_S2MM) = DMA_ST_DONE;
#elif DMA_TEST_MODE == 1
    uint32_t st = dma_fft_frame(&vec_stim[vec_frame_off[f]], vec_frame_len[f], y, VEC_N, DMA_CTL_DEFAULT);
    uint32_t cyc = TIMER_CYCLE_LO - t0;
    uint32_t ss = st & 0xFFFFu, sm = st >> 16;
    if (ss & (DMA_ST_ERROR | DMA_ST_OVERFLOW) || !(ss & DMA_ST_DONE)) FAIL_AT(21, ss);
    if (sm & DMA_ST_ERROR || !(sm & DMA_ST_DONE)) FAIL_AT(22, sm);
    DMA_STATUS(DMA_MM2S) = DMA_ST_DONE;
    DMA_STATUS(DMA_S2MM) = DMA_ST_DONE;
#else
    irq_done = 0;
    dma_start(DMA_S2MM, y, VEC_N, DMA_CTL_DEFAULT | DMA_CTL_IRQ_EN);
    dma_start(DMA_MM2S, &vec_stim[vec_frame_off[f]], vec_frame_len[f], DMA_CTL_DEFAULT | DMA_CTL_IRQ_EN);
    // race-free sleep: test the flags with MIE = 0; WFI still wakes on a pending interrupt
    // (mip & mie), and the window with MIE = 1 lets the handler run before the next test
    uint32_t s0 = rd_mcycle();
    __asm__ volatile("csrc mstatus, 8");
    while ((irq_done & 3u) != 3u && !(irq_done & 4u)) {
      __asm__ volatile("wfi");
      __asm__ volatile("csrs mstatus, 8\n\tcsrc mstatus, 8" ::: "memory");
    }
    __asm__ volatile("csrs mstatus, 8");
    sleep_total += rd_mcycle() - s0;
    uint32_t cyc = TIMER_CYCLE_LO - t0;
    dma_rx_coherent();
    if (irq_done & 4u) FAIL_AT(23, DMA_STATUS(DMA_S2MM) | (DMA_STATUS(DMA_MM2S) << 16));
#endif
    cyc_total += cyc;
    if (DMA_ACTUAL(DMA_S2MM) != VEC_N) FAIL_AT(24, DMA_ACTUAL(DMA_S2MM));
    for (uint32_t i = 0; i < VEC_N; i++)
      if (y[i] != vec_exp[f * VEC_N + i]) FAIL_AT(5, f * VEC_N + i);
    uint32_t peak = FFT_PEAK_EXP;  // F4: after the frame's last result beat
    uint32_t sat = FFT_SAT_COUNT;
    if (!(peak >> 31) || (peak & 0x1Fu) != (vec_stats[f] >> 24)) FAIL_AT(6, f);
    if (sat != (vec_stats[f] & 0xFFFFFFu)) FAIL_AT(7, f);
    soc_puts(VEC_NAME ": dma frame ");
    soc_putdec((int32_t)f);
    soc_puts(" cycles ");
    soc_putdec((int32_t)cyc);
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
  if (DMA_MODE != DMA_MODE_DMA) FAIL_AT(25, DMA_MODE);
  DMA_MODE = DMA_MODE_PIO;                       // D4: between frames, so it must be accepted
  if (DMA_MODE != DMA_MODE_PIO) FAIL_AT(26, DMA_MODE);
  soc_puts(VEC_NAME ": dma total ");
  soc_putdec((int32_t)cyc_total);
#if DMA_TEST_MODE == 2
  soc_puts(" wfi ");
  soc_putdec((int32_t)sleep_total);
  if (irq_count != 2 * VEC_FRAMES) FAIL_AT(27, irq_count);
#endif
  soc_puts("\n" VEC_NAME ": PASS\n");
  return 0;
}
#endif
