// bus_probe.h -- MMIO accesses that are expected to get an error response
// (SLVERR / DECERR, the interconnect watchdog, an orphaned slave), for the
// tests that provoke them on purpose (bus_test, the deadlock negative tests).
// Include it in exactly one .c file of a program: it defines trap_handler.
//
// On the halt-mode core (SOC_CORE=v1) such an access simply completes (a read
// gives 0), and PROBE_RD / PROBE_WR are the plain volatile accesses, so the
// v1 firmware images are byte-identical to the versions without this header.
//
// On a precise-mode core (built with -DTRAPS) the bridge's error response is
// the core's mmio_err: the access is a load (cause 5) or store (cause 7)
// access-fault trap, mtval = the address, and a load's rd is not written.
// The handler below counts the fault and resumes after it. It must know the
// faulting instruction's length, and the instruction RAM cannot be read by a
// load (Harvard), so every access that may fault goes through a probe that is
// a fixed 32-bit instruction (.option norvc, even on C builds): the handler
// always resumes at mepc + 4. PROBE_RD clears rd first, so a faulting read
// gives 0 exactly as on v1, and every test's existing checks hold on both
// cores. Any other trap ends the run with the default FAIL code.
#ifndef BUS_PROBE_H
#define BUS_PROBE_H

#include "soc.h"

#ifdef TRAPS
static volatile uint32_t n_faults, last_cause, last_tval;

uint32_t trap_handler(uint32_t mcause, uint32_t mepc, uint32_t mtval) {
  if (mcause != 5 && mcause != 7) _exit(FAIL_CODE(0xE0 | (mcause & 0x0F) | ((mcause >> 27) & 0x10), mepc));
  n_faults++;
  last_cause = mcause;
  last_tval = mtval;
  return mepc + 4;
}

static inline uint32_t PROBE_RD(uint32_t a) {
  uint32_t v;
  __asm__ volatile(".option push\n\t.option norvc\n\tli %0, 0\n\tlw %0, 0(%1)\n\t.option pop"
                   : "=&r"(v)
                   : "r"(a)
                   : "memory");
  return v;
}
static inline void PROBE_WR(uint32_t a, uint32_t v) {
  __asm__ volatile(".option push\n\t.option norvc\n\tsw %1, 0(%0)\n\t.option pop" ::"r"(a), "r"(v) : "memory");
}
// the access-fault trap (entry, trap_handler, MRET: about 250 cycles) runs
// between a faulting access and the next timestamp
#define PROBE_TIME_MARGIN 600u
#else
#define PROBE_RD(a) REG32(a)
#define PROBE_WR(a, v) (REG32(a) = (v))
#define PROBE_TIME_MARGIN 100u
#endif

#endif
