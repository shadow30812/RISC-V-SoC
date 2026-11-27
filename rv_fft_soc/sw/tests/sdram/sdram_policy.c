// sdram_policy.c -- the policy sweep in firmware (plan section 6): one build runs the 16-frame SDRAM stream
// (sdram_stream_body.h) under every scheduler x page policy x address map, rewriting CONTROL.SCHED,
// CONTROL.PAGE and ADDR_MAP between runs (ADDR_MAP only while STATUS.BUSY = 0, and the input frames are
// copied in again after each map change, since the map moves every word), and reads the counters after
// each. Every run is checked as in sdram_stream. One line per run:
//   "POLICY sched page map cycles" then "SDCTR policy <counters>" (scripts/sdram_bench.py)
// The reset configuration is restored at the end.
#define SDRAM_TEST "sdram_policy"
#include "soc.h"
#include "vec_stream_n256.h"
#include "sdram_stream_body.h"

#define FRAMES 16u
#define CTL_SCHED SDRAM_BIT(CONTROL, SCHED)
#define CTL_PAGE  SDRAM_BIT(CONTROL, PAGE)

int main(void) {
  int r = stream_setup();
  if (r) return r;
  const uint32_t ctl0 = SDRAM_REG(CONTROL), map0 = SDRAM_REG(ADDR_MAP);
  uint32_t runs = 0;
  for (uint32_t map = 0; map < 3; map++) {
    if (SDRAM_REG(STATUS) & SDRAM_BIT(STATUS, BUSY)) FAIL_AT(20, map);
    SDRAM_REG(ADDR_MAP) = map;
    if (SDRAM_REG(ADDR_MAP) != map) FAIL_AT(21, map);
    stream_load();
    for (uint32_t sched = 0; sched < 2; sched++)
      for (uint32_t page = 0; page < 3; page++) {
        uint32_t c = SDRAM_REG(CONTROL) & ~(CTL_SCHED | CTL_PAGE);
        c |= (sched << SDRAM_CTRL_REGS__CONTROL__SCHED_bp) | (page << SDRAM_CTRL_REGS__CONTROL__PAGE_bp);
        SDRAM_REG(CONTROL) = c;
        if ((SDRAM_REG(CONTROL) & (CTL_SCHED | CTL_PAGE)) != (c & (CTL_SCHED | CTL_PAGE))) FAIL_AT(22, runs);
        uint32_t cyc;
        sdram_clear_counters();
        r = stream_run(FRAMES, 0, &cyc);
        if (r) return r;
        soc_puts("POLICY ");
        soc_putdec((int32_t)sched);
        soc_putc(' ');
        soc_putdec((int32_t)page);
        soc_putc(' ');
        soc_putdec((int32_t)map);
        soc_putc(' ');
        soc_putdec((int32_t)cyc);
        soc_putc('\n');
        stream_counters("policy");
        runs++;
      }
  }
  SDRAM_REG(CONTROL) = ctl0;
  SDRAM_REG(ADDR_MAP) = map0;
  if (SDRAM_REG(ADDR_MAP) != map0) FAIL_AT(23, SDRAM_REG(ADDR_MAP));
  if (TIMER_BUS_ERR & 0x1Fu) FAIL_AT(13, TIMER_BUS_ERR);
  if (faults) FAIL_AT(14, fault_addr);
  DMA_MODE = DMA_MODE_PIO;
  soc_puts(SDRAM_TEST ": runs ");
  soc_putdec((int32_t)runs);
  soc_puts("\n" SDRAM_TEST ": PASS\n");
  return 0;
}
