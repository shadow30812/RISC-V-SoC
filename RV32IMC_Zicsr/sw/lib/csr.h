// CSR access and the tb_core.v interrupt sources, for precise-mode firmware
// (built with -march=..._zicsr -DTRAPS by sw/build_fw.py).
#ifndef CSR_H
#define CSR_H

#include <stdint.h>

#define csr_read(csr)                                     \
  ({                                                      \
    uint32_t v_;                                          \
    __asm__ volatile("csrr %0, " #csr : "=r"(v_));        \
    v_;                                                   \
  })
#define csr_write(csr, v) __asm__ volatile("csrw " #csr ", %0" ::"r"((uint32_t)(v)))
#define csr_set(csr, v)   __asm__ volatile("csrs " #csr ", %0" ::"r"((uint32_t)(v)))
#define csr_clear(csr, v) __asm__ volatile("csrc " #csr ", %0" ::"r"((uint32_t)(v)))
#define wfi()             __asm__ volatile("wfi")

#define MSTATUS_MIE (1u << 3)
#define MIE_MSIE    (1u << 3)
#define MIE_MTIE    (1u << 7)
#define MIE_MEIE    (1u << 11)
#define MCAUSE_INT  (1u << 31)

// tb_core.v CLINT and external-interrupt registers
#define CLINT_MSIP        (*(volatile uint32_t *)0x80010000u)
#define CLINT_MTIMECMP_LO (*(volatile uint32_t *)0x80014000u)
#define CLINT_MTIMECMP_HI (*(volatile uint32_t *)0x80014004u)
#define CLINT_MTIME_LO    (*(volatile uint32_t *)0x8001BFF8u)
#define CLINT_MTIME_HI    (*(volatile uint32_t *)0x8001BFFCu)
#define EXT_IRQ           (*(volatile uint32_t *)0x80001010u)

static inline uint64_t mtime_read(void) {
  uint32_t hi, lo;
  do {
    hi = CLINT_MTIME_HI;
    lo = CLINT_MTIME_LO;
  } while (hi != CLINT_MTIME_HI);
  return ((uint64_t)hi << 32) | lo;
}

// the standard glitch-free 64-bit compare update: no spurious interrupt in between
static inline void mtimecmp_write(uint64_t t) {
  CLINT_MTIMECMP_HI = 0xFFFFFFFFu;
  CLINT_MTIMECMP_LO = (uint32_t)t;
  CLINT_MTIMECMP_HI = (uint32_t)(t >> 32);
}

// Sleep until *flag != value, without the lost-wakeup race of
// "while (*flag == value) wfi();" (an interrupt between the test and the WFI
// would leave the hart asleep with nothing pending). The test runs with
// mstatus.MIE = 0; WFI still wakes on a pending enabled interrupt, which is
// taken as soon as MIE is set again. Returns with MIE = 1.
static inline void wait_while_eq(volatile uint32_t *flag, uint32_t value) {
  for (;;) {
    csr_clear(mstatus, MSTATUS_MIE);
    if (*flag != value) break;
    wfi();
    csr_set(mstatus, MSTATUS_MIE);
  }
  csr_set(mstatus, MSTATUS_MIE);
}

#endif
