// sdram_interf.c -- CPU path latency and interference per scheduler (plan section 6 "Interference" and
// section 7.2 "CPU path"; Project 7 Phase 10 benchmarks).
//
// 1. The CPU path, SDRAM otherwise idle: cycles of one lw / sw through the window (mcycle before and after
//    the access, so the two csrr instructions are included) to a row that is open (the previous access hit
//    the same row) and to a different row of the same bank (64 KB further: the same bank under all three
//    maps at both widths). Each case 16 times; the minimum and maximum are printed ("CPUPATH").
// 2. Interference, per scheduler (FCFS; FR-FCFS with POLICY.AGE_MAX 256, the reset value; FR-FCFS with 64,
//    the policy study's alternative): the 16-frame SDRAM stream of sdram_stream alone, then again while the
//    CPU makes one random access per poll of the DMA: a word chosen by an LCG in a 64 KB region (16,384
//    words, many rows and all banks) filled beforehand with a known pattern; reads are checked against it,
//    writes store the same pattern value, so every read stays checkable. Per scheduler: the stream's cycles
//    alone and with the CPU, and for the CPU's reads and writes the count, mean, maximum and the 99th
//    percentile (from a histogram of 16-cycle bins up to 1,024 cycles: the bin's upper edge, or the maximum
//    beyond) ("INTERF").
#define SDRAM_TEST "sdram_interf"
#define STREAM_WITH_CPU
#include "soc.h"
#include "vec_stream_n256.h"
#include "sdram_stream_body.h"

#define FRAMES    16u
#define CPU_OFF   0x00400000u
#define CPU_WORDS 16384u
#define ROW_STEP  0x00010000u      // 64 KB: another row of the same bank (x16 and x32, maps 0, 1 and 2)
#define NBIN      64u              // BIN-cycle bins; the last also holds everything longer
#define BIN       16u

static inline uint32_t pat(uint32_t i) { return 0xA5000000u ^ (i * 0x9E3779B9u); }

typedef struct {
  uint32_t n, sum, max, hist[NBIN];
} lat_t;
static lat_t lat_rd, lat_wr;
static uint32_t lcg = 12345u;

static void lat_add(lat_t *l, uint32_t c) {
  l->n++;
  l->sum += c;
  if (c > l->max) l->max = c;
  uint32_t b = c / BIN;
  l->hist[b < NBIN ? b : NBIN - 1u]++;
}

static uint32_t lat_p99(const lat_t *l) {
  uint32_t need = l->n - l->n / 100u, acc = 0;      // the smallest bin edge covering 99 % of the accesses
  for (uint32_t b = 0; b < NBIN; b++) {
    acc += l->hist[b];
    if (acc >= need) return b + 1u < NBIN ? BIN * (b + 1u) : l->max;
  }
  return l->max;
}

static int cpu_op(void) {
  lcg = lcg * 1664525u + 1013904223u;
  uint32_t i = (lcg >> 8) & (CPU_WORDS - 1u);
  volatile uint32_t *a = (volatile uint32_t *)(SDRAM_WIN_BASE + CPU_OFF + 4u * i);
  if (lcg & 0x80000000u) {
    uint32_t c0 = rd_mcycle();
    *a = pat(i);
    uint32_t c1 = rd_mcycle();
    lat_add(&lat_wr, c1 - c0);
  } else {
    uint32_t c0 = rd_mcycle();
    uint32_t v = *a;
    uint32_t c1 = rd_mcycle();
    lat_add(&lat_rd, c1 - c0);
    if (v != pat(i)) FAIL_AT(50, i);
  }
  return 0;
}

static void put_lat(const lat_t *l) {
  soc_putc(' ');
  soc_putdec((int32_t)l->n);
  soc_putc(' ');
  soc_putdec((int32_t)(l->n ? l->sum / l->n : 0u));
  soc_putc(' ');
  soc_putdec((int32_t)lat_p99(l));
  soc_putc(' ');
  soc_putdec((int32_t)l->max);
}

// one access of the given kind at off, timed; the access before it (prev) sets up the row state
static uint32_t timed(int wr, uint32_t prev, uint32_t off) {
  volatile uint32_t *p = (volatile uint32_t *)(SDRAM_WIN_BASE + prev);
  volatile uint32_t *a = (volatile uint32_t *)(SDRAM_WIN_BASE + off);
  (void)*p;
  uint32_t c0, c1;
  if (wr) {
    c0 = rd_mcycle();
    *a = 0x5A5A0000u ^ off;
    c1 = rd_mcycle();
  } else {
    c0 = rd_mcycle();
    (void)*a;
    c1 = rd_mcycle();
  }
  return c1 - c0;
}

int main(void) {
  int r = stream_setup();
  if (r) return r;
  // 1. the CPU path, idle
  static const char *const cases[4] = {"lw_hit", "lw_miss", "sw_hit", "sw_miss"};
  for (uint32_t c = 0; c < 4; c++) {
    uint32_t mn = 0xFFFFFFFFu, mx = 0;
    for (uint32_t k = 0; k < 16; k++) {
      uint32_t base = 0x00600000u + 0x400u * k;      // a fresh word each time
      uint32_t t = timed(c >= 2, base, (c & 1u) ? base + ROW_STEP : base + 4u);
      if (t < mn) mn = t;
      if (t > mx) mx = t;
    }
    soc_puts("CPUPATH ");
    soc_puts(cases[c]);
    soc_putc(' ');
    soc_putdec((int32_t)mn);
    soc_putc(' ');
    soc_putdec((int32_t)mx);
    soc_putc('\n');
  }
  // 2. interference per scheduler
  stream_load();
  for (uint32_t i = 0; i < CPU_WORDS; i++) SDRAM_WORD(CPU_OFF + 4u * i) = pat(i);
  const uint32_t ctl0 = SDRAM_REG(CONTROL), pol0 = SDRAM_REG(POLICY);
  static const uint32_t sched[3] = {0u, 1u, 1u}, age[3] = {256u, 256u, 64u};
  for (uint32_t s = 0; s < 3; s++) {
    uint32_t c = (ctl0 & ~SDRAM_BIT(CONTROL, SCHED)) | (sched[s] << SDRAM_CTRL_REGS__CONTROL__SCHED_bp);
    SDRAM_REG(CONTROL) = c;
    SDRAM_REG(POLICY) = (pol0 & ~SDRAM_BIT(POLICY, AGE_MAX)) | (age[s] << SDRAM_CTRL_REGS__POLICY__AGE_MAX_bp);
    uint32_t alone, loaded;
    sdram_clear_counters();
    r = stream_run(FRAMES, 0, &alone);
    if (r) return r;
    stream_counters("alone");
    for (uint32_t b = 0; b < NBIN; b++) lat_rd.hist[b] = lat_wr.hist[b] = 0;
    lat_rd.n = lat_rd.sum = lat_rd.max = lat_wr.n = lat_wr.sum = lat_wr.max = 0;
    sdram_clear_counters();
    r = stream_run(FRAMES, 1, &loaded);
    if (r) return r;
    stream_counters("loaded");
    // the CPU really ran alongside: each access waits behind DMA bursts (hundreds of cycles under a stream of about
    // 30,000), so a few dozen accesses fit, split at random between reads and writes
    if (lat_rd.n + lat_wr.n < 16u || lat_rd.n < 4u || lat_wr.n < 4u) FAIL_AT(51, lat_rd.n);
    soc_puts("INTERF ");
    soc_putdec((int32_t)sched[s]);
    soc_putc(' ');
    soc_putdec((int32_t)age[s]);
    soc_putc(' ');
    soc_putdec((int32_t)alone);
    soc_putc(' ');
    soc_putdec((int32_t)loaded);
    put_lat(&lat_rd);
    put_lat(&lat_wr);
    soc_putc('\n');
  }
  SDRAM_REG(CONTROL) = ctl0;
  SDRAM_REG(POLICY) = pol0;
  // every pattern word is still intact (the CPU's writes stored the same values)
  for (uint32_t i = 0; i < CPU_WORDS; i++)
    if (SDRAM_WORD(CPU_OFF + 4u * i) != pat(i)) FAIL_AT(52, i);
  if (TIMER_BUS_ERR & 0x1Fu) FAIL_AT(13, TIMER_BUS_ERR);
  if (faults) FAIL_AT(14, fault_addr);
  DMA_MODE = DMA_MODE_PIO;
  soc_puts(SDRAM_TEST ": PASS\n");
  return 0;
}
