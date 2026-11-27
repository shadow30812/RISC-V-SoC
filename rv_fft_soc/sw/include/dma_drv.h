// dma_drv.h -- firmware driver for the axi4_dma (Project 5, docs/dma_design.md).
//
// Header-only (static inline): only DMA programs include it, so every other
// firmware image stays byte-identical to v1.0 (an extra linked object would
// move code and could change cycle counts through the I-cache).
//
// Firmware rules for DMA buffers:
//   D1 the CPU leaves a buffer alone while a DMA transfer on it runs (the two
//      RAM ports must not touch one word in one cycle: ram.v asserts);
//   D2 after an S2MM transfer completes and before the CPU reads its buffer,
//      call dma_rx_coherent(): a compiler barrier always, plus FENCE i,r on the
//      software-coherency core (SOC_CORE=v2m_dma_sw); with the snoop (default)
//      the hardware has already invalidated every stale D-cache line;
//   D3 arm S2MM before MM2S for an FFT frame (dma_design.md section 6, rule 2);
//   D4 switch MODE only between frames (the DMA refuses otherwise: MODE_ERR).
#ifndef DMA_DRV_H
#define DMA_DRV_H

#include "soc.h"

// default transfer configuration: 16-beat bursts, 4 outstanding reads
#ifndef DMA_BL
#define DMA_BL 4
#endif
#ifndef DMA_OUT
#define DMA_OUT 4
#endif
#define DMA_CTL_DEFAULT (DMA_CTL_BL(DMA_BL) | DMA_CTL_OUT(DMA_OUT))

static inline void dma_barrier(void) { __asm__ volatile("" ::: "memory"); }

// D2: make DMA-written memory visible to the CPU's loads
static inline void dma_rx_coherent(void) {
#ifdef DMA_SW_COHERENCY
  __asm__ volatile("fence i, r" ::: "memory");
#else
  dma_barrier();
#endif
}

// check VERSION, clear both channels, put the FFT streams on the DMA: 0 or a nonzero code
static inline int dma_init(void) {
  if (DMA_VERSION != DMA_VERSION_V200) return 1;
  DMA_STATUS(DMA_MM2S) = DMA_ST_W1C;
  DMA_STATUS(DMA_S2MM) = DMA_ST_W1C;
  DMA_MODE = DMA_MODE_DMA | DMA_MODE_ERR;  // also clears a stale MODE_ERR
  if (DMA_MODE != DMA_MODE_DMA) return 2;
  return 0;
}

static inline void dma_start(uint32_t ch, const volatile void *addr, uint32_t len, uint32_t ctl) {
  dma_barrier();                            // the buffer's stores are issued before the DMA starts
  DMA_ADDR(ch) = (uint32_t)addr;
  DMA_LENGTH(ch) = len;
  DMA_CONTROL(ch) = ctl | DMA_CTL_START;
}

// queue the transfer that starts when the current one completes (double buffering)
static inline void dma_queue(uint32_t ch, const volatile void *addr, uint32_t len, uint32_t ctl) {
  dma_barrier();
  DMA_NEXT_ADDR(ch) = (uint32_t)addr;
  DMA_NEXT_LEN(ch) = len;
  DMA_CONTROL(ch) = ctl | DMA_CTL_QUEUE;
}

// poll until the channel is idle; returns STATUS
static inline uint32_t dma_wait(uint32_t ch) {
  uint32_t st;
  do st = DMA_STATUS(ch); while (st & DMA_ST_BUSY);
  dma_barrier();
  return st;
}

// one FFT frame through the DMA (rule D3: S2MM first). Returns S2MM STATUS | MM2S STATUS << 16.
static inline uint32_t dma_fft_frame(const uint32_t *x, uint32_t nx, uint32_t *y, uint32_t ny, uint32_t ctl) {
  dma_start(DMA_S2MM, y, ny, ctl);
  dma_start(DMA_MM2S, x, nx, ctl);
  uint32_t sm = dma_wait(DMA_MM2S);
  uint32_t ss = dma_wait(DMA_S2MM);
  dma_rx_coherent();
  return ss | (sm << 16);
}

#endif
