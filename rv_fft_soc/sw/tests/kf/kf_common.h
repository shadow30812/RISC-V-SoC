// kf_common.h -- shared by the kf_accel firmware tests (sw/tests/kf/*.c, SOC_CORE=v2m_kf)
#ifndef KF_COMMON_H
#define KF_COMMON_H
#include "kf_drv.h"
#include "kf_cartpole.h"

#define FAIL_AT(code, index)              \
  do {                                    \
    soc_puts(KF_TEST ": FAIL code ");     \
    soc_putdec(code);                     \
    soc_puts(" index ");                  \
    soc_putdec((int32_t)(index));         \
    soc_putc('\n');                       \
    return FAIL_CODE(code, index);        \
  } while (0)

// the accelerator ready for its first step: the program image and the output format
static inline void kf_setup(void) {
  kf_load(kf_write_addr, kf_write_data, KF_N_WRITES);
  KF_OUT_EXP_REG = (uint32_t)KF_OUT_EXP;
}

static inline void irq_enable_kf(void) {
  INTC_ENABLE = 1u << (INTC_SRC_KF - 1);
  __asm__ volatile("csrs mie, %0" ::"r"(1u << 11));   // MEIE
  __asm__ volatile("csrs mstatus, 8");                // MIE
}

// the core's counters (deps/rv32imc_zicsr/src/csr.v): mcycle = minstret + the stall causes in mhpmcounter3..11
// (3 I-cache miss, 4 D-cache miss, 5 MMIO wait, 6 interlock, 7 mispredict, 8 divider, 9 trap/squash,
// 10 WFI, 11 other)
typedef struct { uint32_t c[11]; } kf_perf_t;   // mcycle, minstret, hpm3..11
#define KF_CSR(n) ({ uint32_t v_; __asm__ volatile("csrr %0, " #n : "=r"(v_)); v_; })
static inline void kf_perf(kf_perf_t *p) {
  p->c[0] = KF_CSR(mcycle); p->c[1] = KF_CSR(minstret);
  p->c[2] = KF_CSR(mhpmcounter3); p->c[3] = KF_CSR(mhpmcounter4); p->c[4] = KF_CSR(mhpmcounter5);
  p->c[5] = KF_CSR(mhpmcounter6); p->c[6] = KF_CSR(mhpmcounter7); p->c[7] = KF_CSR(mhpmcounter8);
  p->c[8] = KF_CSR(mhpmcounter9); p->c[9] = KF_CSR(mhpmcounter10); p->c[10] = KF_CSR(mhpmcounter11);
}
// acc += b - a: the counters of one bracketed region, summed over its repetitions
static inline void kf_perf_add(kf_perf_t *acc, const kf_perf_t *a, const kf_perf_t *b) {
  for (int i = 0; i < 11; i++) acc->c[i] += b->c[i] - a->c[i];
}
// "PERF <name> cycles instret icache dcache mmio interlock mispredict div trap wfi other" (scripts/kf_bench.py)
static inline void kf_perf_print(const char *name, const kf_perf_t *a, const kf_perf_t *b) {
  soc_puts("PERF ");
  soc_puts(name);
  for (int i = 0; i < 11; i++) {
    soc_putc(' ');
    soc_putdec((int32_t)(b->c[i] - a->c[i]));
  }
  soc_putc('\n');
}
#endif
