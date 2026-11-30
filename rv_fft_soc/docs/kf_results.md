# Project 6 in the SoC: results (rv_fft_soc v2.1, Phases 8–10)

This is the results document of kf_accel's integration:

- `docs/kf_integration.md` is the specification, written before the RTL and annotated as built.
- `docs/kf_findings.md` records every bug and surprise (K1–K5).
- `results/core_v2m_kf/bench/kf_bench.md` is the generated table that the cycle, rate and energy numbers come from
  (`scripts/kf_bench.py`). `results/fpga_kf.md` (`scripts/fpga_kf.py`) has the FPGA numbers. Section 10 lists the commands.

## 0. The idea in three sentences

The accelerator (`deps/kf_accel`, v1.0) runs one Kalman filter step of the cart-pole in 325 cycles. On the
SoC, the RV32IM firmware hands it the measurements, takes back the state estimate, computes the control
force u = −K x̂, and drives a simulated cart-pole, closing the loop. The question is what that buys
over doing the same filter in software on the same core, and whether the loop really works: not
"approximately", but word for word as the Python model predicts.

## 1. Headline

All cycle counts are clk_cpu cycles at the implemented 125 MHz (`SOC_CORE=v2m_kf`, clock ratio `fpga_125_200`).

| Result | Value | Source |
| --- | --- | --- |
| One filter step, accelerator | 478 cycles polled (3.82 µs), 725 interrupt-driven; the engine itself 325 | `kf_open_loop` |
| One filter step, the same fixed-point filter in C | 69,630 cycles: **146×** the polled accelerator; 60× against the same C with a perfect I-cache | `kf_sw_fixed`, PERF |
| One filter step, soft-float double C | 216,602 cycles: 453× | `kf_sw_double` |
| Throughput, DMA batch | 329 cycles per step: **380,000 steps/s** | `kf_batch` |
| Closed loop, exactness | plant equal to PyControls in every double; 2,500 actuator words over 5 noise seeds, 0 different from the bit-exact model | `kf_check_loop.py` |
| Closed loop, control quality | J within 0.02 % of the float64 loop on every seed (ratios 0.99984–1.00019) | same |
| Closed loop, rate | 565 cycles per sample on average, 763 at worst unpaced; paced by the timer: **100 kHz with 0 of 500 deadlines missed**, 125 kHz misses 3 | `kf_loop*`, `kf_paced_p*` |
| The same loop with the filter in software | 72,096 cycles per sample: 1.7 kHz at most | `kf_loop_sw` |
| Energy per step | 2.24 µJ polled, 1.54 µJ batch, against 282 µJ in fixed-point C (vectorless power) | `kf_bench.md` |
| FPGA | timing met at 125 / 200 MHz (WNS +0.099 / +0.308 ns); +10,206 LUT, +5,928 FF, +12 RAMB18, +4 DSP over v2.0 | `results/fpga_kf.md` |
| Clock crossings | unchanged: kf_accel is all clk_cpu; `report_cdc` 0 unsafe, 14/14 pointer buses constrained | `results/core_v2m_kf/cdc.md` |
| Verification | soc_kf 14/14, soc_kf_metrics 10/10, faults_kf 7/7; v2.0 suites unchanged | §8 |

What the cart-pole needs: its sample period is dt = 0.01 s, so **100 Hz**, 1.25 M cycles per sample. Software meets that
with room to spare (72,096 cycles, 5.8 % of the CPU). The accelerator's value here is not that the loop becomes
possible. It is headroom: a whole loop sample takes 0.045 % of the CPU's 100 Hz budget instead of 5.8 %, the loop could run
1,000 times faster than this plant needs, and a larger filter stays cheap (n = 8: 957 engine cycles at 4 lanes,
`deps/kf_accel/results/cycles.md`). That is stated here because the speedup figure alone could suggest
the opposite.

## 2. One filter step: accelerator against software

`scripts/kf_bench.py` table (cart-pole, n = 4 states, m = 2 measurements):

| implementation | cycles per step | µs | vs accelerator (polled) |
| --- | ---: | ---: | ---: |
| kf_accel engine (CYCLES_LAST_STEP) | 325 | 2.60 | 0.7x |
| kf_accel, polled, CPU pushes / pops | 478 | 3.82 | 1.0x |
| kf_accel, interrupt-driven | 725 | 5.80 | 1.5x |
| kf_accel, DMA batch (throughput) | 329 | 2.63 | 0.7x |
| fixed-point C, bit-exact (RV32IM) | 69,630 | 557.04 | 145.7x |
| fixed-point C, bit-exact (RV32IM), I-cache misses removed (lower bound) | 28,657 | 229.26 | 60.0x |
| soft-float double C (RV32IM) | 216,602 | 1732.82 | 453.1x |
| soft-float double C (RV32IM), I-cache misses removed (lower bound) | 57,931 | 463.45 | 121.2x |

- **Accelerator, polled (478):** 325 engine cycles plus 153 cycles of CPU work around them. The CPU stores u, z₀ and z₁
  into the TX FIFO (3 stores), writes CONTROL.STEP, polls STATUS until DONE, and pops the 4 words of x̂. Each MMIO
  access is 8 cycles (§6).
- **Interrupt-driven (725):** 247 cycles more than polling. The path adds the WFI wake-up, the trap entry and exit,
  the claim and complete at the interrupt controller and clearing DONE (not broken down further by counters). Worth it
  only when the CPU has other work.
- **DMA batch (329):** BATCH mode starts a step as soon as an input word arrives, and the DMA moves 3 words in and 4
  out per step through NEXT_ADDR / NEXT_LENGTH. 4 cycles per step above the engine: the stream transfers are almost
  fully hidden. 200 steps, because 10,000 would need 280 KB of inputs and outputs and the data RAM is 16 KB
  (`docs/kf_integration.md` §7).
- **Fixed-point C (69,630):** `sw/include/kf_sw.h` executes the accelerator's microcode program in C with the same
  arithmetic, so every output word, P and its exponent, SAT_COUNT and DIVERGED equal the accelerator's (checked
  on all 200 steps). It is the fair comparison: the same algorithm, the same numbers.
- **Soft-float double C (216,602):** the filter written as a straightforward port would be. RV32IM has no FPU,
  so every operation is a libgcc call. Checked against the float reference to 1e-9 relative on 50 steps.

**Where the software's cycles go.** The core's counters satisfy mcycle = minstret + the stall counters exactly,
and the firmware brackets each step with them (PERF). For the fixed-point C:

| Counter | per step | share |
| --- | ---: | ---: |
| instructions | 23,067 | 33.1 % |
| I-cache misses | 40,974 | 58.8 % |
| D-cache misses | 4,178 | 6.0 % |
| branch mispredicts | 564 | 0.8 % |
| divider | 442 | 0.6 % |
| interlocks | 411 | 0.6 % |
| mcycle | 69,631 | |

Most of it is instruction-cache misses. The v2m core's I-cache is 256 bytes, direct-mapped, one word per line
(`deps/rv32imc_zicsr/docs/icache_study.md`, Project 4). The interpreter's step loop, its GEMM and writeback routines and the 64-bit
helpers do not fit, so they evict each other on every operation. Removing the miss cycles gives the same C with a
perfect I-cache. That is a lower bound for software on this core, and the speedup against it is 60×.

The measured figure depends on code layout. An earlier build, identical except for where the counter reads sat around
the step call, measured 72,353 cycles per step for the same `kf_sw_step`: 3.9 % more, from where the hot routines
landed in the direct-mapped cache. Take the software figures as ±4 %. The lower bound does not have that problem.
(The counters are read one after another, so the sum of the stall counters differs from mcycle by a few cycles per
bracket: 930 over 200 steps here. `kf_bench.py` records it as `read_skew`.)

**Against the plan's hypothesis.** The plan expected "tens of times" against fair software, from about 550 MACs at
about 10 cycles each. Against the lower bound the measurement is 60×. The C interpreter does more than the MACs:
block-floating-point exponent handling, rounding with a sticky bit, saturation and the operation dispatch, all of
which the hardware does in parallel. Against the actual core it is 146×, because the instruction cache, not the
multiplier, limits the software. Both numbers are reported; the second is not inflated, but it is a property of
this small cache as much as of the accelerator.

## 3. Throughput

329 cycles per step in BATCH mode through the DMA: 125 MHz / 329 = **380,000 filter steps/s** for the cart-pole.
Polled, one step at a time, 125 MHz / 478 = 262,000 steps/s. The engine's limit is 125 MHz / 325 = 385,000.

## 4. The closed loop

Firmware `kf_loop` per sample: read the two sensor words from `plant_io`, push u, z₀, z₁, step (polled), pop x̂,
compute u = −K x̂ in 64-bit integer arithmetic (`kf_lqr`), write the actuator, tell the plant to advance one
period. 500 samples (5 s of plant time) per run.

### 4.1 Exactness

`scripts/kf_check_loop.py` re-runs the whole loop in Python from the plant log:

| Check | Result on each of the 5 seeds (7, 11, 13, 17, 19) |
| --- | --- |
| Plant against PyControls' `rk4_fixed_step(pendulum_dynamics)` | 0 of 2,000 state doubles different; 0 of 1,000 sensor words different |
| Firmware against `kf_fixed.py` + the integer LQR | 0 of 500 actuator words different |
| Pole stays up (\|θ\| < 0.5 rad) | yes |
| Actuator saturated | 0 samples |

That holds because the simulator is compiled without fused multiply-adds (K1). A one-LSB change to a single actuator
word in a copied log fails the check, and running the check with another seed's noise file fails it by thousands of
words (K3). The check detects small and large errors; it does not pass on a tolerance.

### 4.2 Control quality against the float64 loop

The reference is the same loop in float64: PyControls' filter (`kf_float.py`), the float LQR clipped at the same
±15.9998 N, the same plant and the same noise, with unquantized sensors. J = Σ (xᵀ Q x + R u²), Q = diag(5, 1, 10, 1),
R = 0.1 (PyControls' LQR weights).

| Seed | J, accelerator loop | J, float64 loop | ratio | peak \|θ\| (rad), accelerator / float |
| ---: | ---: | ---: | ---: | --- |
| 7 | 1261.4388 | 1261.6406 | 0.99984 | 0.28491 / 0.28491 |
| 11 | 437.6955 | 437.6336 | 1.00014 | 0.14651 / 0.14653 |
| 13 | 527.9490 | 527.9761 | 0.99995 | 0.17007 / 0.17006 |
| 17 | 1301.0642 | 1301.1464 | 0.99994 | 0.27249 / 0.27248 |
| 19 | 385.1359 | 385.0639 | 1.00019 | 0.12505 / 0.12505 |

The 18-bit loop is as good as the float64 loop on every seed, within ±0.02 %, sometimes slightly better. Better is
noise, not skill: the differences are the sensor quantization and the 18-bit arithmetic, and they go both ways.

### 4.3 Cycles per sample

Unpaced (`kf_loop`, sensor read to plant advance): mean 565–566 cycles, worst 747–763 over the 5 seeds. The
counters over the 500 samples of seed 7 (599 cycles per sample, including the loop's own timing reads):

| Counter | per sample | share |
| --- | ---: | ---: |
| instructions | 196.4 | 32.8 % |
| MMIO stalls | 301.0 | 50.3 % |
| interlocks | 58.4 | 9.8 % |
| I-cache misses | 39.3 | 6.6 % |
| branch mispredicts | 3.7 | 0.6 % |
| D-cache misses | 0.1 | 0.0 % |

Half the sample is MMIO stalls: about 43 bus accesses per sample at 8 cycles each, 28 of them STATUS polls while the
engine runs (the `MMIOLAT` histograms: kf_top 28 reads and 2 writes, TX port 3, RX port 4, plant_io 4, timer 2). The
engine's 325 cycles are inside that half.

With the filter in software (`kf_loop_sw`, the same loop calling `kf_sw_step`): mean 72,096, worst 74,709 cycles
per sample, the same actuator words (it computes the same numbers) and so the same J.

## 5. Paced by the timer: the sustainable rate

`kf_paced_p<period>`: the CLINT timer interrupts every period; the handler re-arms it; the loop sleeps in WFI until
its tick, then runs the sample. Sample k answers tick k + 1, and missing means the actuator is written more than one
period after the tick (K2 fixed this definition).

| Period (cycles) | Rate | Missed of 500 | Worst tick-to-actuator latency | Note |
| ---: | ---: | ---: | ---: | --- |
| 625 | 200 kHz | 500 | 191,191 | falls behind and keeps falling: the backlog grows every sample |
| 800 | 156 kHz | 500 | 1,356 | at capacity: 803 cycles per period over the run, a constant lag |
| 1,000 | 125 kHz | 3 | 1,324 | |
| 1,250 | **100 kHz** | **0** | 1,070 | |

The sustainable rate is **100 kHz**, not the 167 kHz that the unpaced worst sample (747 cycles) suggests. The counters
say why: K4. Pacing costs about 320 I-cache miss cycles per sample (356 per sample at 1,250 against 39 unpaced).
Each timer interrupt runs the trap entry and the 112-byte handler, and the 256-byte direct-mapped I-cache then
reloads the loop body. The rest is about the same as unpaced (MMIO stalls 308 against 301 per sample, interlocks
56 against 58).

## 6. Placement: why kf_accel is in clk_cpu

The specification argued clk_cpu before the RTL (`docs/kf_integration.md` §2). Measured:

- **Bus latency.** In the closed loop, every access to kf_top, its stream ports and plant_io takes 8 cycles
  (`MMIOLAT` histograms of `kf_loop`). The exception is accesses to kf_core's memories (the 174 setup writes, and
  `kf_open_loop`'s 17 reads of P and its exponent), which take 12: they go through kf_core's host port, which answers
  two cycles after the request. The loop itself never touches them. The v1.0 FFT control path through
  `axil_cdc` takes 12–15 cycles at the clock ratios around the implemented one, and up to 69 at others
  (`results/bench/mmio_latency.md`). A sample makes 9 accesses to the accelerator besides the polls.
- **Clock.** kf_accel closes at 125 MHz with 0.082 ns to spare standalone (`deps/kf_accel/results/fpga.md`): about
  126 MHz is its limit at 4 lanes. clk_dsp's 200 MHz is not available to it without pipelining the path from the
  sequencer's counters to the scratchpad bank addresses, the critical path in both builds. So the clk_dsp placement would have paid the crossings and gained
  no clock.
- **Verification.** No new clock crossing, so `report_cdc` and the CDC inventory are unchanged (§7).

## 7. FPGA: cost, timing, crossings, energy

`results/fpga_kf.md` (post-route, xc7k325tffg900-2, clk_cpu 125 MHz, clk_dsp 200 MHz):

| Build | clk_cpu WNS | clk_dsp WNS | LUT | FF | RAMB36 | RAMB18 | DSP | P total |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| v2.0 (`v2m_dma`) | +0.397 ns | +0.340 ns | 9,992 | 6,940 | 9 | 5 | 32 | 0.525 W |
| v2.1 (`v2m_kf`) | +0.099 ns | +0.308 ns | 20,198 | 12,868 | 9 | 17 | 36 | 0.586 W |
| difference | | | +10,206 | +5,928 | 0 | +12 | +4 | +0.061 W |

- **Where it goes:** kf_subsys is 10,075 LUT and 5,963 FF. Of that, kf_top is 9,924 LUT and 5,839 FF, within 13 LUT of
  the standalone build (9,911 LUT, 5,837 FF), so the accelerator maps the same inside the SoC. The two stream FIFOs
  and the routers are the remaining 151 LUT and 124 FF: the FIFOs went into distributed RAM, not the ~1,100 flip-flops
  the specification estimated. The interconnect grew by 50 LUT for its four new slaves, the DMA by 14 for the TARGET
  switch.
- **Timing:** met in both domains. clk_cpu's slack dropped from +0.397 to +0.099 ns, because the critical path is now
  inside kf_core: a sequencer counter to a scratchpad bank address (`cc_reg` here; `kk_reg` in the standalone build,
  at +0.082 ns). The SoC's clock margin is the accelerator's.
- **Crossings:** `report_cdc` as in v2.0: 0 unsafe, 0 unknown, every crossing with its Max Delay exception, 14 of 14
  Gray-pointer buses constrained (`results/core_v2m_kf/cdc.md`).
- **LUT counting:** "LUT" is report_utilization's Slice LUTs. The `lut` line of Vivado's `summary.txt` counts LUT cells
  (22,000 here), and two small LUT cells can share one physical LUT6.
- **Energy per step:** E = P × t, with t at 125 MHz and P from report_power (vectorless, confidence Medium; the
  accelerator's toggle rates are Vivado's defaults, not the cart-pole's). Accelerator runs: P_total = 0.586 W.
  Software runs: P_total minus kf_subsys's dynamic power (0.079 W), 0.507 W, since the accelerator idles.

  | Implementation | Energy per step | against the polled accelerator |
  | --- | ---: | ---: |
  | accelerator, polled | 2.24 µJ | 1× |
  | accelerator, DMA batch | 1.54 µJ | 0.69× |
  | fixed-point C | 282 µJ | 126× |
  | soft-float double C | 879 µJ | 392× |

  The ratio is almost the time ratio, since the power differs by 16 %. A vectorless estimate is a coarse number, and
  a software-only chip would not carry the accelerator's static power; the v2.0 build's 0.525 W total is the
  comparison for that, and it changes the software figures by 4 %.

## 8. Verification summary

| Suite | Result | What it covers |
| --- | --- | --- |
| soc_kf | 14/14 | `kf_regs`, `kf_open_loop`, `kf_loop` (with the loop check) and `kf_batch` at 3 clock ratios; both software baselines |
| soc_kf_metrics | 10/10 | the loop on 5 noise seeds (each with the loop check), 4 paced periods, the software loop (with the loop check) |
| faults_kf | 7/7 | 7 injected defects, each caught by firmware, an assertion or the loop check: TLAST not gated by the FIFO (the AXI4-Stream checker), the interrupt not routed (the firmware never wakes), the TX or RX level select inverted (`kf_regs`), the TARGET bit not stored (`kf_batch` reads MODE back), a wrong RK4 weight in the plant and a truncating sensor (the loop check). One more candidate, removing the level override under DMA, is an equivalent mutant and is not counted (K5) |
| Protocol checkers | 0 failures | Project 2's AXI4-Lite checker on kf_top, both stream ports and plant_io; Project 1's AXI4-Stream checker on the 4 kf streams; in every run above |
| v2.0 non-regression | soc_dma 112/112 on `v2m_kf`, and all 112 records identical to the v2.0 SoC's (`v2m_dma`) in counts, result and timing; v1.0 soc 63/63; `v2m` soc_irq 7/7; unit 299/299 with faults 20/20 | with kf_accel present, every FFT DMA run takes the same cycles as in v2.0: the TARGET switch and the four new slaves change nothing for the FFT |
| Lint | clean | `kf_subsys`, `soc_top` with EN_KF (`scripts/lint.py`) |
| kf_accel itself | v1.0: 156/156 regression runs, 45/45 mutants, 1,008,000 steps hashed | `deps/kf_accel/docs/results.md` |

## 9. Design decisions: alternatives, reasons, measured costs

| # | Decision | Chosen | Alternatives | Why | Cost, measured |
| --- | --- | --- | --- | --- | --- |
| 1 | Clock domain | clk_cpu, local slave | clk_dsp behind `axil_cdc` | 8-cycle accesses instead of 12–69; kf_accel cannot reach 200 MHz anyway (§6); no new crossing | runs at 125 MHz |
| 2 | Stream access | the SoC's PIO ports with a 16-word FIFO each way | ports straight onto kf_top; data registers in kf_top; DMA only | the ports block: without FIFOs a store of z₀ would hold the bus ~150 cycles until the engine reaches its IN; registers would change a verified, tagged block; DMA for 3 words costs more than 3 stores | 151 LUT, 124 FF, 2 interconnect slaves |
| 3 | Batch mode | DMA MODE.TARGET routes MM2S / S2MM to kf_accel; one transfer per step via NEXT registers | a second DMA; scatter-gather | reuses Project 5's engine and its chaining; one bit, changeable only when idle | 14 LUT in the DMA; 4 cycles per step above the engine |
| 4 | Interrupt | kf_top's level irq on intc source 4 | the CLINT; a pulse | the source was reserved in v2.0; a level cannot be lost | 247 cycles per step more than polling (§2), so polling is the default |
| 5 | Control law | integer LQR, 18-bit K, 64-bit accumulate, half-even | soft-float LQR | four products need no floating point; an integer law can be predicted exactly by Python | K quantized to 17 bits of magnitude; J within 0.02 % of float |
| 6 | Plant | RK4 in SystemVerilog `real`, noise from a Python file | `$dist_normal`; a Python co-simulation | the same noise on both sides makes the loop exactly predictable; no co-simulation link to maintain | `-ffp-contract=off` for exact doubles (K1) |
| 7 | Plant pacing | advances on the firmware's write | real time (1.25 M cycles per sample) | real time would simulate idle cycles; the paced runs measure the rate separately | the unpaced loop overstates the rate: §5 |
| 8 | Software baseline | an interpreter of the same microcode, bit-exact | hand-written fixed-point C | bit-exact means the comparison is the same work and the same answer, checked on every word | its dispatch cost is part of the software figure (§2) |
| 9 | Plant in the build | `` `ifdef SOC_PLANT_IO `` slave 11, simulation only | an external port parameter | nothing of the plant can reach synthesis | none |

## 10. Commands

All from `rv_fft_soc/`, after `. ../tools_env.sh`. On a laptop keep `--jobs` at the core count you can spare.

```bash
SOC_CORE=v2m_kf python3 sw/build_fw.py                                     # firmware, including tests/kf
SOC_CORE=v2m_kf python3 scripts/run_system.py --suite soc_kf --jobs 4      # the software baselines take longest
SOC_CORE=v2m_kf python3 scripts/run_system.py --suite soc_kf_metrics --jobs 4
SOC_CORE=v2m_kf python3 scripts/run_system.py --suite faults_kf --jobs 4
SOC_CORE=v2m_kf python3 scripts/kf_bench.py                                # results/core_v2m_kf/bench/kf_bench.md
python3 scripts/kf_check_loop.py results/core_v2m_kf/system/kf_loop_s11@fpga_125_200.plant.log \
        --noise sw/vectors/kf_plant_noise_s11.txt                          # one loop check by hand
bash fpga/run_cores.sh v2m_kf                                              # Vivado: 450 s here
python3 scripts/fpga_kf.py                                                 # results/fpga_kf.md
SOC_CORE=v2m_kf python3 scripts/cdc_report_parse.py d_125_200_v2m_kf       # results/core_v2m_kf/cdc.md
```

## 11. Limits, stated plainly

- No board: the plant is a simulation, and the power is Vivado's vectorless estimate.
- One plant (the cart-pole, n = 4). The accelerator's other 11 systems are verified standalone (kf_accel v1.0), not
  in a loop.
- The batch run is 200 steps, bounded by the 16 KB data RAM.
- The paced rate is a property of this core's 256-byte I-cache as much as of the accelerator (K4); the I-cache study's
  longer lines would change it, and are not built in this SoC.
