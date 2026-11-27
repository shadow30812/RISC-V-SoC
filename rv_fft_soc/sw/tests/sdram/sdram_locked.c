// sdram_locked.c -- the negative test of a configuration write while the controller is busy (plan section 6,
// registers.md ADDR_MAP): while a DMA frame streams to and from SDRAM (STATUS.BUSY = 1, checked first), the
// CPU writes a different ADDR_MAP. The write must be ignored (ADDR_MAP reads back unchanged) and set the
// sticky STATUS.ERR_LOCKED; the frame must still be correct (its data was placed with the unchanged map).
// Then ERR_LOCKED clears by writing 1, and the same ADDR_MAP write made while idle takes effect (restored
// after).
#define SDRAM_TEST "sdram_locked"
#include "soc.h"
#include "vec_stream_n256.h"
#include "sdram_stream_body.h"

#define ST_LOCKED SDRAM_BIT(STATUS, ERR_LOCKED)
#define ST_BUSY   SDRAM_BIT(STATUS, BUSY)

int main(void) {
  int r = stream_setup();
  if (r) return r;
  stream_load();
  const uint32_t map0 = SDRAM_REG(ADDR_MAP), other = map0 == 0u ? 1u : 0u;
  if (SDRAM_REG(STATUS) & ST_LOCKED) FAIL_AT(30, SDRAM_REG(STATUS));
  dma_start(DMA_S2MM, Y_BUF(0), VEC_N, DMA_CTL_DEFAULT);
  dma_start(DMA_MM2S, X_FRAME(0), vec_frame_len[0], DMA_CTL_DEFAULT);
  // the first MM2S bursts reach the controller within a few dozen cycles; wait for BUSY (bounded)
  uint32_t polls = 0;
  while (!(SDRAM_REG(STATUS) & ST_BUSY) && polls < 1000u) polls++;
  if (!(SDRAM_REG(STATUS) & ST_BUSY)) FAIL_AT(31, polls);
  SDRAM_REG(ADDR_MAP) = other;
  uint32_t map_busy = SDRAM_REG(ADDR_MAP), st_busy = SDRAM_REG(STATUS);
  dma_wait(DMA_MM2S);
  dma_wait(DMA_S2MM);
  if (map_busy != map0) FAIL_AT(32, map_busy);
  if (!(st_busy & ST_LOCKED)) FAIL_AT(33, st_busy);
  uint32_t ss = DMA_STATUS(DMA_S2MM), sm = DMA_STATUS(DMA_MM2S);
  if (ss & (DMA_ST_ERROR | DMA_ST_OVERFLOW) || !(ss & DMA_ST_DONE)) FAIL_AT(34, ss);
  if (sm & DMA_ST_ERROR || !(sm & DMA_ST_DONE)) FAIL_AT(35, sm);
  DMA_STATUS(DMA_MM2S) = DMA_ST_DONE;
  DMA_STATUS(DMA_S2MM) = DMA_ST_DONE;
  for (uint32_t i = 0; i < VEC_N; i++)
    if (Y_BUF(0)[i] != vec_exp[i]) FAIL_AT(36, i);
  // only ERR_LOCKED is set; it clears by writing 1
  if ((SDRAM_REG(STATUS) & SDRAM_ST_ERRORS) != ST_LOCKED) FAIL_AT(37, SDRAM_REG(STATUS));
  SDRAM_REG(STATUS) = ST_LOCKED;
  if (SDRAM_REG(STATUS) & SDRAM_ST_ERRORS) FAIL_AT(38, SDRAM_REG(STATUS));
  // idle now: the same write is accepted, and flags nothing
  if (SDRAM_REG(STATUS) & ST_BUSY) FAIL_AT(39, SDRAM_REG(STATUS));
  SDRAM_REG(ADDR_MAP) = other;
  if (SDRAM_REG(ADDR_MAP) != other) FAIL_AT(40, SDRAM_REG(ADDR_MAP));
  if (SDRAM_REG(STATUS) & SDRAM_ST_ERRORS) FAIL_AT(41, SDRAM_REG(STATUS));
  SDRAM_REG(ADDR_MAP) = map0;
  if (SDRAM_REG(ADDR_MAP) != map0) FAIL_AT(42, SDRAM_REG(ADDR_MAP));
  if (TIMER_BUS_ERR & 0x1Fu) FAIL_AT(13, TIMER_BUS_ERR);
  if (faults) FAIL_AT(14, fault_addr);
  DMA_MODE = DMA_MODE_PIO;
  soc_puts(SDRAM_TEST ": busy write ignored, ERR_LOCKED set and cleared, idle write accepted\n");
  soc_puts(SDRAM_TEST ": PASS\n");
  return 0;
}
