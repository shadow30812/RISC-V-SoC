// sdram_drv.h -- the SDRAM controller in rv_fft_soc v2.2 (SOC_CORE=v2m_sdram; docs/sdram_integration.md 4).
//
// Header-only (static inline), as dma_drv.h: only SDRAM programs include it.
// Register offsets come from deps/sdram_ctrl/sw/sdram_regs.h, which scripts/gen_regs.py generates from the
// same SystemRDL source as the controller's registers (rdl/sdram_ctrl.rdl), so firmware and hardware cannot
// drift apart. Only the offsets are taken from it (offsetof): its structs are packed, and GCC may access a
// member of a packed struct with byte loads, while the SoC's bus is word-only (RV32I's MMIO contract).
//
// The window: 0x9000_0000 + byte offset, word accesses only; the device is 32 MB (x16) or 64 MB (x32).
// An access beyond the device is answered SLVERR (a load / store access fault on the precise core) and
// sets STATUS.ERR_RANGE.
#ifndef SDRAM_DRV_H
#define SDRAM_DRV_H

#include "soc.h"
#include "sdram_regs.h"

#define SDRAM_CSR_BASE    0x800A0000u
#define SDRAM_WIN_BASE    0x90000000u
#define SDRAM_REG(r)      REG32(SDRAM_CSR_BASE + offsetof(sdram_ctrl_regs_t, r))
#define SDRAM_CTR(c)      REG32(SDRAM_CSR_BASE + offsetof(sdram_ctrl_regs_t, COUNTERS) + \
                                offsetof(sdram_ctrl_regs__COUNTERS_t, c))
#define SDRAM_WORD(off)   REG32(SDRAM_WIN_BASE + (off))
#define SDRAM_FIELD(v, reg, f) \
  (((v) & SDRAM_CTRL_REGS__##reg##__##f##_bm) >> SDRAM_CTRL_REGS__##reg##__##f##_bp)
#define SDRAM_BIT(reg, f) ((uint32_t)SDRAM_CTRL_REGS__##reg##__##f##_bm)

// Wait for the power-up sequence (100 us, then PRECHARGE ALL, refreshes, LOAD MODE REGISTER). Returns the
// polls it took, or 0 if INIT_DONE did not rise within max_polls.
static inline uint32_t sdram_wait_init(uint32_t max_polls) {
  for (uint32_t i = 1; i <= max_polls; i++)
    if (SDRAM_REG(STATUS) & SDRAM_BIT(STATUS, INIT_DONE)) return i;
  return 0;
}

static inline uint32_t sdram_dq_width(void) { return SDRAM_FIELD(SDRAM_REG(CAPABILITY), CAPABILITY, DQ_WIDTH); }

// device bytes: 2^(BANK_BITS + ROW_BITS + COL_BITS) locations of DQ_WIDTH / 8 bytes
static inline uint32_t sdram_bytes(void) {
  uint32_t cap = SDRAM_REG(CAPABILITY);
  uint32_t bits = SDRAM_FIELD(cap, CAPABILITY, BANK_BITS) + SDRAM_FIELD(cap, CAPABILITY, ROW_BITS) +
                  SDRAM_FIELD(cap, CAPABILITY, COL_BITS);
  return (SDRAM_FIELD(cap, CAPABILITY, DQ_WIDTH) / 8u) << bits;
}

// CONTROL's action bits are write-1 pulses that read 0, so a read-modify-write is safe
static inline void sdram_snapshot(void) { SDRAM_REG(CONTROL) = SDRAM_REG(CONTROL) | SDRAM_BIT(CONTROL, SNAPSHOT); }
static inline void sdram_clear_counters(void) {
  SDRAM_REG(CONTROL) = SDRAM_REG(CONTROL) | SDRAM_BIT(CONTROL, CLEAR_COUNTERS);
}

// the sticky error bits of STATUS (write 1 to clear)
#define SDRAM_ST_ERRORS (SDRAM_BIT(STATUS, ERR_SLVERR) | SDRAM_BIT(STATUS, ERR_BURST) | \
                         SDRAM_BIT(STATUS, ERR_RANGE) | SDRAM_BIT(STATUS, ERR_LOCKED))

// word copies through the window (the CPU's only access path: uncached MMIO)
static inline void sdram_put(uint32_t off, const uint32_t *src, uint32_t words) {
  for (uint32_t i = 0; i < words; i++) SDRAM_WORD(off + 4u * i) = src[i];
}
static inline void sdram_get(uint32_t off, uint32_t *dst, uint32_t words) {
  for (uint32_t i = 0; i < words; i++) dst[i] = SDRAM_WORD(off + 4u * i);
}

#endif
