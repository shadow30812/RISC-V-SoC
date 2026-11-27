// sdram_march.c -- March C- through the CPU window (plan section 6, memory test).
//
// March C- over REGION_WORDS 32-bit words: up (w0); up (r0, w1); up (r1, w0); down (r0, w1); down (r1, w0);
// either (r0). "0" and "1" are a data background and its complement; two backgrounds are run (all-zeros
// against all-ones, then 0x5555_5555 against 0xAAAA_AAAA), so every bit of every word is written and read
// in both states and every pair of neighbouring bits is seen equal and different. The region is 16 KB, so
// it spans several rows of every bank (16 rows of 1 KB on x16, 8 of 2 KB on x32): the test exercises the
// controller's row switching and its write-to-read ordering as well as the device. Each read is checked as
// it happens; a failure reports code 10 x pass + element (elements 2-6) and the word index. The other direction, data written by the DMA and
// checked by the CPU, is every result word of sdram_fft_s2r / s2s and the stream tests.
#define SDRAM_TEST "sdram_march"
#include "sdram_common.h"

#define REGION_OFF   0x00800000u
#define REGION_WORDS 4096u

static inline volatile uint32_t *w(uint32_t i) {
  return (volatile uint32_t *)(SDRAM_WIN_BASE + REGION_OFF + 4u * i);
}

// one March C- pass with background b; returns 0 or the FAIL_CODE
static int march(uint32_t b, uint32_t pass) {
  const uint32_t z = b, o = ~b;
  for (uint32_t i = 0; i < REGION_WORDS; i++) *w(i) = z;
  for (uint32_t i = 0; i < REGION_WORDS; i++) {
    if (*w(i) != z) FAIL_AT(10 * pass + 2, i);
    *w(i) = o;
  }
  for (uint32_t i = 0; i < REGION_WORDS; i++) {
    if (*w(i) != o) FAIL_AT(10 * pass + 3, i);
    *w(i) = z;
  }
  for (uint32_t i = REGION_WORDS; i-- > 0;) {
    if (*w(i) != z) FAIL_AT(10 * pass + 4, i);
    *w(i) = o;
  }
  for (uint32_t i = REGION_WORDS; i-- > 0;) {
    if (*w(i) != o) FAIL_AT(10 * pass + 5, i);
    *w(i) = z;
  }
  for (uint32_t i = 0; i < REGION_WORDS; i++)
    if (*w(i) != z) FAIL_AT(10 * pass + 6, i);
  return 0;
}

int main(void) {
  if (!sdram_wait_init(SDRAM_INIT_POLLS)) FAIL_AT(1, SDRAM_REG(STATUS));
  uint32_t t0 = TIMER_CYCLE_LO;
  int r = march(0x00000000u, 1);
  if (r) return r;
  r = march(0x55555555u, 2);
  if (r) return r;
  uint32_t cyc = TIMER_CYCLE_LO - t0;
  if (SDRAM_REG(STATUS) & SDRAM_ST_ERRORS) FAIL_AT(30, SDRAM_REG(STATUS));
  if (TIMER_BUS_ERR & 0x1Fu) FAIL_AT(31, TIMER_BUS_ERR);
  if (faults) FAIL_AT(32, fault_addr);
  // 10 accesses per word per pass (March C- is 10n)
  soc_puts(SDRAM_TEST ": words ");
  soc_putdec((int32_t)REGION_WORDS);
  soc_puts(" accesses ");
  soc_putdec((int32_t)(2u * 10u * REGION_WORDS));
  soc_puts(" cycles ");
  soc_putdec((int32_t)cyc);
  soc_puts("\n" SDRAM_TEST ": PASS\n");
  return 0;
}
