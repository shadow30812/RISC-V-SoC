// sdram_stream.c -- 16 FFT frames streamed with the samples and results in SDRAM, the controller in its
// reset (shipped) configuration (sdram_stream_body.h). Prints the same "stream frames F cycles C" line as
// Project 5's stream test, which runs on the same build as the data-RAM baseline, and the controller's
// counters (SDCTR) for that stream. scripts/sdram_bench.py reads both.
#define SDRAM_TEST "sdram_stream"
#include "soc.h"
#include "vec_stream_n256.h"
#include "sdram_stream_body.h"

#define FRAMES 16u

int main(void) {
  int r = stream_setup();
  if (r) return r;
  stream_load();
  uint32_t cyc;
  sdram_clear_counters();
  r = stream_run(FRAMES, 0, &cyc);
  if (r) return r;
  stream_counters("stream");
  if (TIMER_BUS_ERR & 0x1Fu) FAIL_AT(13, TIMER_BUS_ERR);
  if (faults) FAIL_AT(14, fault_addr);
  DMA_MODE = DMA_MODE_PIO;
  soc_puts(SDRAM_TEST ": stream frames ");
  soc_putdec((int32_t)FRAMES);
  soc_puts(" cycles ");
  soc_putdec((int32_t)cyc);
  soc_puts("\n" SDRAM_TEST ": PASS\n");
  return 0;
}
