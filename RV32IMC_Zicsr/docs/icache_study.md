# I-cache study (RV32IMC_Zicsr v2.0, Phase E)

Every number here is in `tests/results/icache_study.json` / `.md`, written
by `tests/icache_study.py`. To reproduce (about 5 minutes, 2 parallel
Verilator simulations):

    python3 tests/icache_study.py --rtl-dir <rtl with the parameterised icache.v>

## 1. Question

CoreMark's CPI stack (`tests/results/coremark.md`) on the v2.0 core shows
where cycles go. For `zicsr_m -O2`:

| CPI 2.207 | base 1.0 | I-cache 0.846 | D-cache 0.171 | hazards 0.175 | mispredict 0.015 |
| --- | --- | --- | --- | --- | --- |

38 % of all cycles are fetch stalls on I-cache misses. The cache is 64
words (256 bytes), direct-mapped, **one word per line**: every miss fetches
one instruction, so straight-line code that is not in the cache misses on
*every* word (findings T1 and T2 are the same effect seen by tests). The
question: how much capacity and what line size remove that, and at what
storage cost?

## 2. The parameterised cache (`src/icache.v`)

Two parameters, passed from `rv32i_core` (`ICACHE_ADDR_BITS`,
`ICACHE_LINE_WORDS`; defaults from the macros `RV32I_ICACHE_ADDR_BITS` = 6
and `RV32I_ICACHE_LINE_WORDS` = 1, which are the v2.0 cache cycle for
cycle):

- `CACHE_ADDR_BITS`: capacity 2^n words. The word index is the same
  address bits as before; the tag and valid bit are kept per *line*.
- `LINE_WORDS`: words per line (a power of two). A miss refills the whole
  line.

**How a line is refilled, and why.** The instruction RAM port (`ram.v`
port A) is synchronous: a request in one cycle, the word in the next, and
it accepts a new request every cycle. The refill therefore *streams*: the
cache asks for one word per cycle, so an L-word line costs L + 1 cycles,
not 2L.

- *Critical word first*: the missed word is requested first and the
  others follow, wrapping round the line. The fetch stage needs that word
  now; the rest it needs later, if at all.
- *Early restart*: each word is usable from the cycle after it arrives
  (the `got` bitmap), so the pipeline restarts on the missed word while
  the rest of the line is still arriving, and sequential code hits on the
  following words as they land.
- *Invalidate on refill start* (only when L > 1): a redirect (trap, MRET)
  during a refill could otherwise hit the line's old tag while some of its
  words are already overwritten. With one word per line, the tag and the
  word are written in the same cycle, so the v2.0 cache never needed this
  (and keeping it out keeps the default cycle-identical).

Alternatives considered:

| Alternative | Why not (here) |
| --- | --- |
| Set-associative (2-way) | Needs a replacement policy and a way mux on the fetch path, which is the core's critical timing path. Direct-mapped with longer lines gets most of the gain (§3) at lower cost. |
| Next-line prefetcher on the 1-word cache | Overlaps one miss with execution but still pays one tag per word; longer lines give the same spatial benefit with fewer tags. |
| Wait for the whole line before restarting | Simpler (no `got` bitmap). It adds up to L − 1 cycles to every miss, which is most of what longer lines save. |
| Wider RAM port (fetch a line in one cycle) | Needs a 128- or 256-bit BRAM port. Possible on the FPGA, but it changes the SoC's memory map and the D-side port too. |

## 3. Results (CoreMark -O2, 10 iterations, both precise M configurations)

CoreMark/MHz, with the I-cache's share of the CPI in brackets:

**zicsr_m (rv32im_zicsr)**

| capacity | 1 word/line | 2 words/line | 4 words/line | 8 words/line |
| --- | --- | --- | --- | --- |
| 256 B | **1.572** (0.846) | 1.887 (0.470) | 2.074 (0.303) | 2.083 (0.294) |
| 512 B | 1.864 (0.487) | 2.097 (0.277) | 2.222 (0.187) | 2.241 (0.173) |
| 1024 B | 2.268 (0.151) | 2.368 (0.085) | **2.413** (0.058) | 2.412 (0.058) |
| 2048 B | 2.346 (0.099) | 2.419 (0.054) | 2.453 (0.034) | 2.471 (0.024) |
| 4096 B | 2.389 (0.072) | 2.443 (0.040) | 2.470 (0.024) | 2.483 (0.017) |

**zicsr_mc (rv32imc_zicsr)**

| capacity | 1 word/line | 2 words/line | 4 words/line | 8 words/line |
| --- | --- | --- | --- | --- |
| 256 B | **1.810** (0.554) | 2.059 (0.321) | 2.168 (0.233) | 2.190 (0.218) |
| 512 B | 2.098 (0.286) | 2.249 (0.174) | 2.315 (0.128) | 2.344 (0.110) |
| 1024 B | 2.350 (0.105) | 2.394 (0.078) | **2.412** (0.067) | 2.421 (0.061) |
| 2048 B | 2.396 (0.076) | 2.422 (0.061) | 2.432 (0.055) | 2.437 (0.052) |
| 4096 B | 2.439 (0.051) | 2.444 (0.048) | 2.446 (0.046) | 2.448 (0.046) |

Bold: the v2.0 cache, and the recommended point.

Correctness at every point: CoreMark's own CRC validation passed, and
cycles = instructions + Σ stall causes held exactly. The default point
reproduced the published CoreMark cycle counts of both configurations
exactly (same RTL, same cycles).

## 4. What the numbers say

1. **The I-cache was the core's bottleneck.** With 1 KB and 4-word lines,
   CoreMark/MHz rises 53 % on `zicsr_m` (1.572 → 2.413) and 33 % on
   `zicsr_mc`. Past 1 KB, the curve is nearly flat: at 4 KB the I-cache
   costs 0.02 to 0.05 CPI, and D-cache misses and hazards (about 0.35 CPI
   together) dominate what is left.
2. **Longer lines are nearly free in storage.** Storage bits (data + tag +
   valid) at 256 B: 3,648 with 1-word lines, 2,448 with 4-word lines
   (three quarters of the tags disappear), and 32 % faster. Lines of 4
   words are the knee: 8 words gains under 1 % more at 1 KB.
3. **The C extension's speed benefit is a small-cache effect.** At 256 B,
   compressed code is 15 % faster (it fits twice as many instructions into
   the cache). At 4 KB it is 1.4 % *slower* than `zicsr_m`, because
   compressed code still pays the fetch unit's fill cycle for every 32-bit
   instruction that straddles two words, and there are no misses left to
   save. Its 30 % smaller code remains (8,622 vs 12,248 bytes of `.text`).
4. **For an out-of-order or superscalar design**, this is the argument for
   fixing the front end first: at the v2.0 cache, 0.85 of 2.2 CPI is fetch
   stalls, which no back-end technique can hide.

## 5. Decision and cost

The v2.0 default stays at 256 B, 1 word per line, so every published v1.1 /
v2.0 number (halt-mode reproduction, CoreMark, the SoC baselines) keeps its
meaning. The study's recommended configuration, **1 KB with 4-word lines**
(9,664 storage bits, about 2.6× the v2.0 cache), is a parameter setting.
Its FPGA cost (LUTs as distributed RAM, and whether the fetch path still
closes at 150 MHz) is measured in Phase H, next to the other per-extension
costs.

Verification of the new cache: the default geometry is the old design cycle
for cycle (identical CoreMark cycle counts); non-default geometries are run
through the full regression (`tests/regress_all.sh` with `RTL_DIR` set to a
copy whose macro defaults are changed). Both 1 KB / 4-word and 256 B /
8-word pass every suite in every configuration; the runs found one bug, in
the testbench, not the cache (`docs/v2_findings.md` T6: a halt loop fetched
early from a multi-word line ended a run before a trap squashed it).
