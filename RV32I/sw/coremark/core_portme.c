/*
 * CoreMark port for the RV32I core in tests/tb_core.v (simulation).
 * Derived from third_party/coremark/barebones/core_portme.c,
 * Copyright 2018 Embedded Microprocessor Benchmark Consortium (EEMBC),
 * Licensed under the Apache License, Version 2.0
 * (http://www.apache.org/licenses/LICENSE-2.0).
 * Changes: cycle timer, console output through tb_core.v's CONSOLE register,
 * a small ee_printf (the conversions CoreMark uses), and the measurement
 * hooks below. Nothing in the timed code is changed.
 *
 * Timer: precise-mode cores (built with -DTRAPS, Zicsr) read mcycle; the
 * halt-mode cores have no CSRs and read the testbench CYCLE register (a
 * non-architectural MMIO counter of the same clock).
 *
 * Measurement hooks around the timed region (start_time / stop_time):
 *   MARK writes (tb_core.v prints its cycle-cause counters: "MARK 1 ..." at
 *   the start, "MARK 2 ..." at the end), on every core;
 *   on the precise-mode cores also a snapshot of the hardware counters
 *   (mcycle, minstret, mhpmcounter3..11) taken with all of them stopped
 *   through mcountinhibit, printed by portable_fini as "PERF <name> <delta>".
 *   Stopping them first makes the snapshot consistent: the counters are read
 *   one after another, but none moves while they are read (an instruction
 *   that writes mcountinhibit is counted under the value it writes,
 *   docs/v2_findings.md F1), so mcycle = minstret + sum(hpm3..11) holds for
 *   the deltas exactly.
 */
#include <stdarg.h>

#include "coremark.h"
#include "core_portme.h"
#include "rt.h"
#ifdef TRAPS
#include "csr.h"
#endif

#define MMIO_MARK (*(volatile uint32_t *)0x80001014u)

#if VALIDATION_RUN
volatile ee_s32 seed1_volatile = 0x3415;
volatile ee_s32 seed2_volatile = 0x3415;
volatile ee_s32 seed3_volatile = 0x66;
#endif
#if PERFORMANCE_RUN
volatile ee_s32 seed1_volatile = 0x0;
volatile ee_s32 seed2_volatile = 0x0;
volatile ee_s32 seed3_volatile = 0x66;
#endif
#if PROFILE_RUN
volatile ee_s32 seed1_volatile = 0x8;
volatile ee_s32 seed2_volatile = 0x8;
volatile ee_s32 seed3_volatile = 0x8;
#endif
volatile ee_s32 seed4_volatile = ITERATIONS;
volatile ee_s32 seed5_volatile = 0;

ee_u32 default_num_contexts = 1;

// ------------------------------------------------------------------ timer
#ifdef TRAPS
#define NPERF 11  // mcycle, minstret, mhpmcounter3..11
static uint32_t perf0[NPERF], perf1[NPERF];
static const char *const perf_name[NPERF] = {"cycles", "instret", "icache", "dcache", "mmio", "hazard",
                                             "mispredict", "div", "trap", "wfi", "other"};

static void perf_snapshot(uint32_t *v) {
  csr_write(0x320, 0xFFDu);  // mcountinhibit: stop CY, IR, HPM3..11
  v[0] = csr_read(mcycle);
  v[1] = csr_read(minstret);
  v[2] = csr_read(mhpmcounter3);
  v[3] = csr_read(mhpmcounter4);
  v[4] = csr_read(mhpmcounter5);
  v[5] = csr_read(mhpmcounter6);
  v[6] = csr_read(mhpmcounter7);
  v[7] = csr_read(mhpmcounter8);
  v[8] = csr_read(mhpmcounter9);
  v[9] = csr_read(mhpmcounter10);
  v[10] = csr_read(mhpmcounter11);
  csr_write(0x320, 0u);  // run
}
#endif

static CORETIMETYPE start_time_val, stop_time_val;

static CORETIMETYPE read_cycles(void) {
#ifdef TRAPS
  return csr_read(mcycle);
#else
  return MMIO_CYCLE;
#endif
}

void start_time(void) {
#ifdef TRAPS
  perf_snapshot(perf0);
#endif
  MMIO_MARK = 1;
  start_time_val = read_cycles();
}

void stop_time(void) {
  stop_time_val = read_cycles();
  MMIO_MARK = 2;
#ifdef TRAPS
  perf_snapshot(perf1);
#endif
}

CORE_TICKS get_time(void) { return (CORE_TICKS)(stop_time_val - start_time_val); }

secs_ret time_in_secs(CORE_TICKS ticks) { return (secs_ret)(ticks / CPU_HZ); }

// ---------------------------------------------------------------- console
static void put_uint(uint32_t v, unsigned base, int width, char pad) {
  char buf[12];
  int n = 0;
  do {
    unsigned d = v % base;
    buf[n++] = (char)(d < 10 ? '0' + d : 'a' + d - 10);
    v /= base;
  } while (v);
  while (n < width--) rt_putc(pad);
  while (n) rt_putc(buf[--n]);
}

// The conversions CoreMark uses: %d %u %x %s %c %%, with a '0' flag, a field
// width and the 'l' length modifier (long is 32 bits on ilp32)
int ee_printf(const char *fmt, ...) {
  va_list ap;
  va_start(ap, fmt);
  for (const char *p = fmt; *p; p++) {
    if (*p != '%') {
      rt_putc(*p);
      continue;
    }
    p++;
    char pad = ' ';
    int width = 0;
    if (*p == '0') {
      pad = '0';
      p++;
    }
    while (*p >= '0' && *p <= '9') width = width * 10 + (*p++ - '0');
    while (*p == 'l') p++;
    switch (*p) {
      case 'd': {
        int v = va_arg(ap, int);
        if (v < 0) {
          rt_putc('-');
          put_uint(0u - (uint32_t)v, 10, width ? width - 1 : 0, pad);
        } else
          put_uint((uint32_t)v, 10, width, pad);
        break;
      }
      case 'u': put_uint(va_arg(ap, unsigned), 10, width, pad); break;
      case 'x': put_uint(va_arg(ap, unsigned), 16, width, pad); break;
      case 's': rt_puts(va_arg(ap, const char *)); break;
      case 'c': rt_putc((char)va_arg(ap, int)); break;
      case '%': rt_putc('%'); break;
      default: rt_putc('?'); break;  // not used by CoreMark
    }
  }
  va_end(ap);
  return 0;
}

// ------------------------------------------------------------ init / fini
void portable_init(core_portable *p, int *argc, char *argv[]) {
  (void)argc;
  (void)argv;
  if (sizeof(ee_ptr_int) != sizeof(ee_u8 *)) ee_printf("ERROR! Please define ee_ptr_int to a type that holds a pointer!\n");
  if (sizeof(ee_u32) != 4) ee_printf("ERROR! Please define ee_u32 to a 32b unsigned type!\n");
  p->portable_id = 1;
}

void portable_fini(core_portable *p) {
  p->portable_id = 0;
  ee_printf("PORT cycles %u\n", (unsigned)get_time());
#ifdef TRAPS
  for (int i = 0; i < NPERF; i++) ee_printf("PERF %s %u\n", perf_name[i], (unsigned)(perf1[i] - perf0[i]));
#endif
}
