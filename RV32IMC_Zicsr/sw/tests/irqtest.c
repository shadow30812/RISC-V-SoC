// requires: traps
// Interrupt-driven firmware test (precise-mode cores only, built with -DTRAPS).
//   1. Timer: mtimecmp re-armed every PERIOD cycles by the handler; main
//      sleeps with WFI until TICKS interrupts have arrived. Every wait uses
//      wait_while_eq() (lib/csr.h): a plain "while (!x) wfi();" can lose a
//      wake-up (an interrupt between the test and the WFI), which an early
//      version of this test did.
//   2. The same CRC-32 computed with interrupts off and then while timer
//      interrupts arrive every few hundred cycles: equal results show the
//      trap entry / exit (crt0.S) preserves every register main depends on.
//   3. Software interrupt (CLINT msip) and external interrupt (EXT_IRQ),
//      each cleared by the handler.
//   4. ECALL as a system call (a7 = number, a0 = argument, result in a0;
//      resume at mepc + 4) and an illegal instruction, skipped by the handler
//      using its length from mtval (16-bit encodings have bits 1:0 != 11).
// main returns the number of the first failing check (0 = pass).
#include "csr.h"
#include "rt.h"

#define PERIOD 300
#define TICKS  5

static volatile uint32_t ticks, soft, ext, ecalls, illegal, rearm = 1;

uint32_t trap_handler(uint32_t mcause, uint32_t mepc, uint32_t mtval) {
  if (mcause & MCAUSE_INT) {
    switch (mcause & 0xF) {
      case 7:
        ticks++;
        if (rearm)
          mtimecmp_write(mtime_read() + PERIOD);
        else
          CLINT_MTIMECMP_HI = 0xFFFFFFFFu;  // timer off
        break;
      case 3:
        soft++;
        CLINT_MSIP = 0;
        break;
      case 11:
        ext++;
        EXT_IRQ = 0;
        break;
      default:
        _exit(90);
    }
    return mepc;  // interrupted instruction runs next
  }
  if (mcause == 11) {  // ECALL: a0 is saved by crt0, so the result goes through a variable
    ecalls++;
    return mepc + 4;
  }
  if (mcause == 2) {
    illegal++;
    return mepc + ((mtval & 3) == 3 ? 4 : 2);
  }
  _exit(100 + (int)mcause);
}

static uint32_t crc32(const uint8_t *p, int n) {
  uint32_t c = 0xFFFFFFFFu;
  for (int i = 0; i < n; i++) {
    c ^= p[i];
    for (int k = 0; k < 8; k++) c = (c >> 1) ^ (0xEDB88320u & (0u - (c & 1)));
  }
  return ~c;
}

static uint8_t buf[256];

int main(void) {
  for (int i = 0; i < 256; i++) buf[i] = (uint8_t)(i * 37 + 11);
  uint32_t ref = crc32(buf, sizeof buf);

  // 1. timer ticks with WFI
  csr_write(mie, MIE_MTIE | MIE_MSIE | MIE_MEIE);
  mtimecmp_write(mtime_read() + PERIOD);
  csr_set(mstatus, MSTATUS_MIE);
  while (ticks < TICKS) wait_while_eq(&ticks, ticks);
  if (ticks < TICKS) return 1;

  // 2. the same CRC with interrupts arriving (the handler keeps re-arming)
  uint32_t t0 = ticks;
  uint32_t got = crc32(buf, sizeof buf);
  if (got != ref) return 2;
  if (ticks == t0) return 3;  // no interrupt during the computation: test did not test
  // Interrupts off while the handler is told to stop re-arming and the tick
  // count is sampled: a tick between the two would be counted in t1 and turn
  // the timer off, and the wait below would never end (it happened, in one
  // MMIO timing mode only: docs/v2_findings.md, T5). wait_while_eq() keeps
  // MIE clear until its WFI, so the pending tick is taken there.
  csr_clear(mstatus, MSTATUS_MIE);
  rearm = 0;
  uint32_t t1 = ticks;
  wait_while_eq(&ticks, t1);  // the last tick turns the timer off

  // 3. software and external interrupts
  CLINT_MSIP = 1;
  wait_while_eq(&soft, 0);
  EXT_IRQ = 1;
  wait_while_eq(&ext, 0);
  if (soft != 1 || ext != 1) return 4;

  // 4. ECALL and two illegal instructions (with C, one of them 16-bit)
  __asm__ volatile("li a7, 1\n\tli a0, 42\n\tecall" ::: "a0", "a7", "memory");
  // The 32-bit illegal word must have bits 1:0 = 11: the handler takes the
  // length from mtval, and 0x00000000 (an earlier choice) is ambiguous: with
  // C it is two 16-bit C.UNIMPs, without C its mtval of 0 looked 16-bit, the
  // handler returned to mepc + 2, mepc bit 1 reads 0 without C, and the same
  // instruction trapped forever (docs/v2_findings.md, T4).
  __asm__ volatile(".word 0xFFFFFFFF");
#ifdef __riscv_compressed
  __asm__ volatile(".half 0x0000");  // C.UNIMP (16-bit: the handler skips 2 bytes)
#else
  __asm__ volatile(".word 0xFFFFFFFF");  // without C a 16-bit item would misalign the code
#endif
  if (ecalls != 1) return 5;
  if (illegal != 2) return 6;

  csr_clear(mstatus, MSTATUS_MIE);
  rt_puts("irqtest: PASS\n");
  return 0;
}
