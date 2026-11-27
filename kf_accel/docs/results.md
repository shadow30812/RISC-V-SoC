# kf_accel v1.0 results

Every number below is produced by a script in this repository, and the table at the end says which.
This is the standalone accelerator (Phases 1–7). The system numbers (speedup against software on the RV32IM
core, closed-loop rate, DMA batch throughput) need the SoC and are Phases 8–10. They were left unmeasured here, not
estimated. They are now measured in `../rv_fft_soc/docs/kf_results.md` and summarized in §6.

## 1. The built configuration

| Choice | Value | Decided by |
| --- | --- | --- |
| Mantissa width W | 18 bits (W = 22 a verified build option) | numerics study, `docs/numerics.md` §5 |
| Scaling | block floating point: one exponent per matrix, set at every writeback | numerics.md §4.1 |
| Rounding | round half to even | numerics.md §4.2 |
| Update form | standard (P − k phᵀ); the Joseph form runs on the same hardware as other microcode | numerics.md §4.4 |
| Covariance storage | upper triangle, lower reads reflected | numerics.md §4.3 |
| MAC lanes | 4 | numerics.md §6, and the FPGA sweep (§4 below) |
| Scratchpad | 4 skewed banks × 3 copies × 256 words | architecture.md §4 |
| Clock | 125 MHz (the SoC's clk_cpu), met on xc7k325t-2 | `results/fpga.md` |

## 2. Numerics (Phase 1)

34 configurations × 12 systems × 100 seeds × 10,000 steps against float64 (`results/numerics.json`).

- No configuration meets the pre-registered rule, and neither does float64 itself: its own NEES test
  passes on 94.6–95.9 % of steps against a 95 % rule (findings N11). The rule was kept; "closest" was then
  defined as meeting it with float64's own NEES result as the floor.
- The closest configuration is the built one: ΔRMSE ≤ 0.038 % over float64 on every state of every system,
  0 divergences, and a NEES result within 9 steps of 9,900 of float64's (1 standard error is 22 steps).
- W = 22 matches float64's NEES result to within 0.05 points. Its measured cost is +17 % LUTs and the same
  DSPs (N19).
- The Joseph form is worse than the standard form on NEES at every W ≤ 20, never better on RMSE, and takes
  55 microcode words against 39 at n = 8 (numerics.md §4.5).

## 3. Latency

Cycles per filter step, counted by the RTL's CYCLES_LAST_STEP and equal to `kf_program.cost_rtl` on every
no-stall run (`results/cycles.md`):

| system shape (n, m, p) | 1 lane | 2 lanes | **4 lanes** | 8 lanes | µs at 125 MHz, 4 lanes |
| --- | ---: | ---: | ---: | ---: | ---: |
| 1, 1, 1 (pwm_dac) | 148 | 148 | 148 | 148 | 1.18 |
| 2, 1, 1 | 189 | 166 | 166 | 166 | 1.33 |
| 3, 1, 1 | 258 | 220 | 188 | 188 | 1.50 |
| **4, 2, 1 (cart-pole)** | 514 | 388 | **325** | 325 | **2.60** |
| 6, 3, 2 | 1,142 | 770 | 633 | 522 | 5.06 |
| 8, 4, 2 | 2,181 | 1,365 | 957 | 753 | 7.66 |

Standard form, W = 18. The Joseph form and W = 22 are in `results/cycles.md` (cart-pole: 497 and 333 cycles
at 4 lanes).

**Where the cart-pole step's 325 cycles go (4 lanes):**

| fetch | MAC issue | pipeline drain | writeback pass | reciprocal | input | output |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 23 | 73 | 112 | 44 | 54 | 3 | 16 |

The lanes issue MACs in 73 cycles, so they are busy 16 % of the time (208 MACs in 4 × 325 lane-cycles).
Each of the 16 GEMMs pays 7 cycles of pipeline drain before its writeback pass can start, and the two
reciprocals take 27 cycles each. More lanes cannot shorten that. At n = 4 the 8-lane build is no faster than
the 4-lane one. The next speedup would come from overlapping one GEMM's drain and writeback with the next
GEMM's issue, which needs a dependency check between consecutive operations. That is listed as future work,
not built: at 2.6 µs per step against a 10 ms sample period, the step time is not the bottleneck.

The plan's hypothesis was "roughly 150–250 cycles" for n = 4 at 4 lanes. The built step takes 325, because the
hypothesis counted MACs and ignored the per-operation overhead (N14).

## 4. Hardware

Out of context on xc7k325tffg900-2 at 8.0 ns, Vivado 2026.1 (`results/fpga.md`):

| point | WNS | LUT | FF | DSP48E1 | RAMB18 | power (total / dynamic) | cart-pole step |
| --- | ---: | ---: | ---: | ---: | ---: | --- | ---: |
| W 18, 1 lane | +0.628 | 6,080 | 5,439 | 1 | 3 | 0.220 / 0.063 W | 514 cycles |
| W 18, 2 lanes | +0.440 | 7,516 | 5,461 | 2 | 6 | 0.25 W | 388 |
| **W 18, 4 lanes** | **+0.082** | **9,911** | **5,837** | **4** | **12** | **0.302 / 0.145 W** | **325** |
| W 18, 8 lanes | −0.455 | 15,995 | 6,852 | 8 | 24 | 0.41 W | 325 |
| W 22, 4 lanes | +0.174 | 11,549 | 6,795 | 4 | 12 | 0.352 / 0.194 W | 333 |

- 8 lanes miss 125 MHz (about 118 MHz estimated from WNS). At that clock they are slower for the cart-pole
  (2.75 µs against 2.60 µs, the same 325 cycles) and faster at n = 8 (753 cycles = 6.4 µs against 7.7 µs). The
  SoC's loop is the cart-pole at the SoC's clock, so 4 lanes is the built point; an n = 8 product would weigh it
  differently.
- **Energy per cart-pole step (4 lanes):** 0.145 W dynamic × 2.6 µs = 0.38 µJ; 0.79 µJ including the device's
  static power. This is Vivado's vectorless estimate at "Medium" confidence (default toggle rates, no
  simulation activity file), so it is an estimate, not a measurement. The comparison with software is in Phase 10.

## 5. Verification

| What | Scale | Result | Evidence |
| --- | --- | --- | --- |
| Arithmetic units against the model's primitives | 25,000 vectors (20,000 writebacks, 5,000 reciprocals) at each of W = 16, 18, 25, 32 | 4/4 bit-exact | `results/rtl/tb_kf_arith_W*.json` |
| Rounding and saturation against an independent specification | SymbiYosys, k-induction | proved | `formal/` |
| Filter programs, every step, every stored word | 12 systems × 4 lane counts × stalls on/off, W = 22, Joseph form, BATCH mode through AXI: 9,900 filter steps read back word by word | 0 mismatches | `results/rtl_summary.json` |
| Every operation shape | every GEMM (r, c, k ≤ 8, tb, addend, neg, sym: 4,608), RECIP, IN, OUT, at 4 lane counts and W = 22: 2,538 programs | 0 mismatches, every cycle count exact | `core_random_*` records, N20 |
| Long runs | 1,008,000 filter steps (12 systems × 10 seeds × 8,400), the whole state hashed after every step | 0 mismatches | `results/long_runs.json`, N23 |
| Failure paths | 16 malformed programs, early and missing TLAST, the 3 divergence causes, host-port edges, output saturation | all flagged, no hang | `core_directed` records |
| Cycle model | every no-stall run: 7,043 + 80 step counts | `cost_rtl` exact | N14 |
| AXI protocol | Project 2's AXI4-Lite and AXI4-Stream checkers on every port, 93,710 AXI4-Lite transactions with random delays | 0 assertion failures | `tb_kf_top` records |
| RTL mutants | 33 in kf_core, 12 in kf_top | 45/45 detected | `results/mutation.json`, N16, N22 |
| The random bench alone | the 25 original kf_core mutants | 20/25 (the 5 it cannot reach are failure paths) | `results/mutation_random.json` |
| Program mutants | 14 sign, transpose, missing-term and operand changes to both filter programs | 14/14 (13 by the float check, 1 by the assembler) | `results/program_mutation.json` |
| Float reference against PyControls | both programs, every system, 2,000 steps × 3 seeds | 2.5e-12 (standard vs PyControls), 3.3e-13 (Joseph vs long double) | `results/pycontrols_check.json` |
| Lint | `verilator -Wall` at every parameter set | 13/13 clean | `results/lint.json` |

The regression is 156 runs (`scripts/run_regression.py`); the long runs are separate (`scripts/run_long.py`).

## 6. Measured in the SoC (Phases 8–10)

These were left open in v1.0 and are measured in rv_fft_soc v2.1 (`SOC_CORE=v2m_kf`). The full account, with every
design choice, is `../rv_fft_soc/docs/kf_results.md`. Generated tables: `../rv_fft_soc/results/core_v2m_kf/bench/kf_bench.md`
and `../rv_fft_soc/results/fpga_kf.md`.

| Metric | Measured |
| --- | --- |
| Speedup against fixed-point C and soft-float C on the RV32IM core | 146× and 453× (478 cycles polled against 69,630 and 216,602); 60× against the fixed-point C with a perfect I-cache |
| Filter steps per second in batch mode | 380,000 (329 cycles per step through the DMA) |
| Maximum closed-loop rate, regulation cost against the float loop | 100 kHz paced with 0 of 500 deadlines missed; J within 0.02 % of the float64 loop on 5 noise seeds |
| Energy per step against software | 2.24 µJ polled, 1.54 µJ batch, against 282 µJ (vectorless power) |
| MMIO latency from the CPU | 8 cycles to kf_top's registers and both stream ports; 12 for accesses to kf_core's memories (descriptors, microcode, matrices) |

## 7. Reproducing

```bash
python3 python/numerics_study.py          # Phase 1 (hours; results/numerics.json)
python3 python/kf_float.py                # float reference against PyControls and long double
python3 scripts/run_regression.py --jobs 4
python3 scripts/run_long.py --jobs 4
python3 scripts/mutation_check.py --jobs 4
python3 scripts/program_mutation.py
python3 scripts/lint.py
python3 scripts/cycle_table.py
fpga/run_sweep.sh && python3 scripts/fpga_report.py
```
