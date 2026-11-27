// sdram_common.h -- shared by the SDRAM system tests (docs/sdram_integration.md section 5).
// Include after defining SDRAM_TEST (the test's name for the console).
#ifndef SDRAM_COMMON_H
#define SDRAM_COMMON_H

#include "soc.h"
#include "sdram_drv.h"

#define FAIL_AT(code, index)              \
  do {                                    \
    soc_puts(SDRAM_TEST ": FAIL code ");  \
    soc_putdec(code);                     \
    soc_puts(" index ");                  \
    soc_putdec((int32_t)(index));         \
    soc_putc('\n');                       \
    return FAIL_CODE(code, index);        \
  } while (0)

// INIT_DONE: the controller's power-up sequence takes 12,500 cycles of waiting plus the commands; each
// poll is one MMIO load (about 10 cycles), so 20,000 polls is ample and still ends a hung run
#define SDRAM_INIT_POLLS 20000u

// Access faults from the window (precise core): counted, and the faulting instruction skipped
static volatile uint32_t faults, fault_cause, fault_addr;

uint32_t trap_handler(uint32_t mcause, uint32_t mepc, uint32_t mtval) {
  if (mcause != 5u && mcause != 7u) {    // only load / store access faults are expected
    TIMER_TEST = TEST_FAIL(99, mcause & 0xFFFFu);
    for (;;) {
    }
  }
  faults++;
  fault_cause = mcause;
  fault_addr = mtval;
  return mepc + 4;                       // RV32IM: every instruction is 4 bytes
}

#endif
