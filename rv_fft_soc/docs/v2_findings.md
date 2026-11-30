# rv_fft_soc v2.0 findings log (Project 5: DMA)

Bugs, surprises and design corrections found while building the DMA, in the
order found. Core-side entries (RV32IMC_Zicsr v2.1) are in `../RV32IMC_Zicsr/docs/v2_1_findings.md`.
At v2.0 this log feeds the postmortem section of `bug_postmortem.md`.

## Phase 0 / 2 (DMA port bench, AXI4 checker)

### P1. Verilator 5.030 does not reset an automatic task's local queue between calls (tool)

- **Seen:** the second DMA write burst of the race profile carried two W beats, the
  previous burst's data plus its own. The AXI4 checker reported "BVALID without a write
  whose AW and last W were accepted", because the slave ended the burst on AWLEN while
  the W stream had one beat more.
- **Why:** `logic [31:0] data[$];` declared in an `automatic` task kept its contents from
  the previous call. In SystemVerilog every call of an automatic task gets fresh variables.
- **Change:** every local queue in the bench is cleared explicitly (`.delete()`) before use.
  A side lesson: a `// Verilator ...` comment is parsed as a Verilator directive. The first
  version of the explanatory comment broke the build.
- **Caught by:** the AXI4 protocol checker on its first real run. That counts as a
  checker success: the scoreboard alone would have reported a confusing data mismatch.

### P2. Verilator 5.030 crashes on nested fork / join inside tasks (tool)

- **Seen:** segmentation fault inside `VlCoroutineHandle::resume()` (gdb backtrace:
  `..._Vfork_9__1____Vfork_14__1`) in the rand and mix profiles. It happened after a few
  bursts, always inside a task that forked its AW / W or AR / R processes and was itself
  called from a fork branch.
- **Change:** the bench has one persistent driver process per AXI request channel and a
  persistent CPU-traffic process, fed by queues. Tasks only queue requests and collect
  responses. A write is split into `dma_write_issue` and `dma_write_complete`, so a test
  can overlap a write with reads without any fork. No profile nests forks now.
- **Cost:** none to coverage. The drivers also randomise channel timing in one place.

### P3. My first bound on outstanding reads was wrong (spec of the bench, not the RTL)

- **Seen:** 2 of 10 mix seeds reported "4 reads outstanding (max 3)".
- **Why:** I had counted current + next slot + one draining burst. With short bursts,
  each of the 2 FIFO entries and the RAM pipeline register can hold the last beat of a
  different burst. So up to 5 bursts are open: accepted, with the last beat not yet taken.
- **Change:** the checker bound on this link is 5. The bound is documented in the
  `axi4_ram_port.v` header.

### P4. The D-cache snoop now also covers a fill in progress (design improvement)

- **Before:** the snoop cleared a valid line, and blocked a fill completing in the same cycle.
  A DMA write in the cycle in which a fill *reads* the RAM (a same-cycle collision, which the
  firmware rule forbids) would still have left a stale line.
- **Change:** a DMA write to the word being fetched, in any cycle of the fill, sets a
  1-bit `fill_poison`. The load still gets its data, but the line is not validated. The
  race profile moves a load miss across ±4 cycles of a DMA write of the same word:
  0 stale reads in 900 races, with 188 deliberate same-cycle collisions reported by
  `ram.v`. Without the snoop (SNOOP = 0) the same runs give 62 stale reads.
- **Cost:** one flip-flop and an AND gate.
- **Evidence:** `results/unit/tb_dma_ram_port_race_s*.json`, `..._SNOOP0_race_s*.json`.

### Results of the first full DMA-port run (`scripts/run_unit.py --only tb_dma_ram_port`)

43/43 runs as expected:

- Random and mixed traffic: 20 seeds, 607,026 DMA beats checked, with CPU traffic alongside.
- Snoop: 5 seeds, 0 stale reads, including alias addresses.
- Race: 5 seeds.
- Throughput: one beat per cycle. A 256-beat write took 256 cycles, and 4 chained
  64-beat reads took 256 cycles.
- Negative tests, all detected: 2 with the snoop off, which read stale data;
  1 same-cycle collision, flagged by the assertion; 7 checker self-tests.

## Phase 3 (DMA engine, `rtl/axi4_dma.sv`, bench `tb/unit/tb_axi4_dma.sv`)

### P5. START with a new BURST_LOG2 in the same CONTROL write used the old value (RTL bug)

- **Seen:** the slave model reported "read burst of 16 beats, BURST_LOG2 1" on the first mm2s run.
- **Why:** the CONTROL write updates `blog2` and starts the channel in the same cycle. The
  start copied `blog2` before its nonblocking update, so it took the previous value.
- **Fix:** the start takes `bl_eff`, which is the value being written when the start comes
  from a CONTROL write. Firmware writes burst length and START together, so this is the
  normal case, not a corner.
- **Caught by:** the bench's per-burst length check against the configuration under test.

### P6. TLAST could change under a beat waiting for TREADY when ABORT arrived (RTL bug)

- **Seen:** abort profile, `axis_protocol_sva`: "payload changed while TVALID && !TREADY".
- **Why:** TLAST after a stop is decided by "this is the last outstanding burst", which uses
  `mi_stop`. An abort that arrived while a beat was held changed TLAST on that held beat.
- **Fix:** the stream side sees the stop through `ms_stop_vis`, which updates only when no
  beat is held. The cost is the corner case documented in the header: if an abort comes
  after the last outstanding beat is already presented, the frame stays open.

### P7. An error beat and the next AR in the same cycle let one extra beat through (RTL bug)

- **Seen:** err profile, 1 case in 30: 55 beats on the stream where 54 were expected, with TLAST on the 55th.
- **Why:** with MAX_OUTSTANDING ≥ 2, the issue side loaded the next AR on the same edge
  where the failing beat was taken. `mi_stop` only becomes visible after that edge. The
  drain decision looks at outstanding bursts and a pending AR, and both looked empty in that cycle.
  So the new burst's beat was emitted.
- **Fix:** no AR is loaded in the cycle an error beat (or an abort) arrives.
- **Caught by:** the bench predicts the cut point from the RTL's own burst-split rule.

### P8. Bench bugs found on the way (not RTL)

- The stream source left TLAST high while idle, which the portfolio's AXIS checker flags.
  The DMA's own TLAST is now also gated by TVALID.
- The slave model inserted an idle cycle between read bursts: MM2S perf measured 271
  cycles instead of 256. The model was at fault, not the DMA.
- The abort test's drain transfer did not update the burst-length expectation.
- A queued S2MM buffer could overlap the first one, so one seed in 10 overwrote a guard word legitimately.
- The first S2MM abort check could almost never fail. It now requires a written prefix ending
  on a burst boundary, with untouched original data after it.

### P9. iverilog warnings are errors in the RV32I flow: the new ports had to be tied off everywhere

`tests/run_tests.py` fails a compile on any iverilog output. Every instantiation of
`rv32i_core` left the new DMA-port inputs dangling, so all 21 compiled suites failed
in 0 s. The tb_core, system.v, formal wrapper, SoC top and tb_cpu_bus instantiations
now tie them off explicitly.

## Phases 4–7 (integration, firmware, regression)

### P10. The plan's deadlock pair cannot separate PIO from DMA with this FFT (plan premise refuted)

- **Plan:** with RX depth 16 and N = 1024, a PIO frame must end in a watchdog SLVERR, and the DMA must pass.
- **Measured:** PIO completed the frame at all three clock ratios (`pair_pio_rx16_n1024@*`, first run).
- **Why:** v1.0 already measured that the FFT holds about 2N beats with its output
  blocked (`C_fft`, `upstream_notes.md` N6), so a single frame always fits TX + FFT + RX.
  The plan's expectation repeats the v1.0 plan's, and v1.0 had already refuted it.
- **Replaced by a pair that does separate them**, at RX depth 16 and N = 256:
  - programmed I/O pushing frames without popping (`neg_push_no_pop`) must stall on the
    watchdog after about TX + 2N + RX beats;
  - the DMA streams 16 frames back to back through the same 16-deep FIFO and must pass.

  The single-frame N = 1024 runs are kept: PIO's outcome is recorded, the DMA must pass,
  and the DMA armed in the wrong order (MM2S 3,000 cycles before S2MM) must stall, lose
  nothing and recover. That last run passed at all three ratios.

### P11. The bench's stream scoreboard tapped the PIO ports (bench)

- **Seen:** the first DMA frames passed in firmware, but `tb_soc` reported "TX FIFO delivered … with nothing written".
- **Why:** the scoreboard recorded beats at the PIO TX port and predicted the FIFO's output from them.
- **Fix:** it taps the FIFOs' clk_cpu ports (`tf_*`, `rf_*`). Without EN_DMA those are the
  same wires as before, so the v1.0 check is unchanged, and with the DMA it covers every
  DMA beat too.

### P12. Coherency: what each build does (measured, `soc_dma_coh`)

- **Snoop (default):** 4/4 pass.
- **Software (`fence i,r` after each S2MM):** 4/4 pass, 21 more cycles over 3 frames
  (the misses after each flush).
- **Neither (`v2m_dma_nocoh`):** the firmware's bit-exact check fails at frame 0, word 0, in
  all 4 runs. The realistic cause: `crt0.S` zeroes `.bss`, the write-allocate D-cache keeps
  the zeroed result buffer, and the CPU then reads those zeros after the DMA wrote the results.
- The test runs at N = 64 because a 64-word result buffer fits the 64-line D-cache. With
  N = 256 the buffer evicts itself on every pass, and even the broken build would read
  fresh data. A coherency test must be built so that a stale line can survive.

### P13. A queued-transfer completion counter was needed (design addition)

The streaming firmware double-buffers with NEXT registers. Two transfers can
complete before firmware reads the single DONE bit, so it cannot count frames
reliably by polling DONE. Each channel has a COMPLETED register (+0x24) that
counts DONE events since reset. Cost: one 32-bit counter per channel.

## Phase 8 (benchmarks)

### P14. Where the measured frame differs from the Phase 1 model (`scripts/dma_bench.py`, `+dma_trace`)

N = 256, clk_dsp = 2 × clk_cpu, polling, 16-beat bursts. Measured 830 cycles, model 720 (+15.3 %).

| Phase | Measured | Model |
| --- | ---: | ---: |
| input (256 beats into the TX FIFO) | 256 | 256 |
| FFT, from the last input to the bulk of the output | 130 | 131.5 |
| output (256 beats out of the RX FIFO) | 256 | 256 |
| S2MM write tail after the last beat | **65** | 0 |
| arming both channels inside the DMA, and outside it (MMIO set-up, polling, TIMER reads) | 31 + 89 | 48 + 24 |

- **The FFT, input and output terms were right.** The FFT emits its first result early, then
  pauses about 100 cycles (natural-order output), then streams.
- **The model missed the S2MM write tail.** S2MM writes a burst only after all its beats are
  buffered, and each write burst costs about 4 cycles of RAM-port overhead (B response,
  IDLE, AW). So the write side ends about N / 4 cycles after the last beat.
- The model's error is largest where fixed costs dominate (+34 % at N = 64) and
  smallest where the FFT does (+0.2 % at N = 1024, clk_dsp 10× slower).
- **Interrupt mode** costs 263 cycles more per frame than polling. Almost none of that is
  interrupt latency (6 cycles from the line to the trap). It is the handler: 16 registers
  saved and restored, 3 MMIO accesses, `mret`, and the WFI loop's exit.

### P15. Mutation testing found three gaps in the DMA bench (bench, fixed)

The first mutation run (`scripts/mutation_check.py --only tb_axi4_dma,...`) left 3 of 13 mutants alive:

- **ERR_ADDR per burst instead of per beat.** Both error regions began on a 4 KB boundary,
  where every burst starts, so a burst-granular ERR_ADDR was indistinguishable. The regions
  now start off 4 KB boundaries.
- **An ignored MM2S ABORT.** The abort test accepted "the transfer finished before the abort
  arrived". Transfers are now long enough that this is impossible (≥ 600 beats, abort within
  200 cycles), and ABORTED without DONE is required, for both channels.
- **TLAST changing under a held beat (the P6 bug re-created).** It was missed in 2 × 20
  iterations: the event needs an abort while a beat waits for TREADY. Half the abort
  iterations now throttle the stream (TREADY 25 %), and the mutant runs 40 iterations.

A mutant that did not compile (`dma_mode_unguarded` left a dangling `else`) also stopped the
harness, because `soclib.build` exits on a failed build. The mutant's text was fixed.

## Phase 9 (FPGA)

### P16. report_cdc: the RX FIFO's read data reached LUT-RAM write enables in the DMA (CDC-13, fixed)

- **Seen:** the first implementation of the DMA SoC met timing, but `report_cdc` listed
  351 clk_dsp → clk_cpu endpoints, 124 of them unsafe. v1.0 had 90 endpoints and 0 unsafe.
  All 124 were CDC-13 ("1-bit CDC path on a non-FD primitive"), for example
  `u_rx_fifo/.../mem_reg/CLK → g_dma.u_dma/en_len_reg/RAMA/WE`.
- **Why:** the async FIFO's memory is written in clk_dsp and read combinationally (first-word
  fall-through) in clk_cpu. The data is safe to use, because the read pointer protects it
  (Project 1 interface §5) and the max-delay exception bounds the path. On the PIO path it
  lands in flip-flops, and v1.0's sign-off relies on that pattern. Fed straight into
  the DMA, its TLAST and data drove LUT-RAM write enables and data inputs (the S2MM record and
  data FIFOs), which `report_cdc` cannot classify as a synchronized structure.
- **Fix:** `axis_route_rx` has a one-entry register slice on its DMA side, so the FIFO's read
  data again lands only in flip-flops. Cost: about 34 flip-flops and one cycle of latency.
  Throughput is unchanged (16 streamed frames take 9,612 cycles instead of 9,606).
  The PIO side is untouched.
- **Lesson:** "no new clock crossing" is not enough. A new *consumer* of an existing
  crossing's data changes the crossing's endpoints, and those must stay in the signed-off
  pattern.
