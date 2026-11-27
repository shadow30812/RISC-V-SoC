# kf_accel: fixed-point Kalman filter accelerator

Project 6 of the EE Core portfolio. It is a small matrix engine (parallel DSP48 multiply-accumulate
lanes run by a microcode sequencer) that executes a linear Kalman filter step in
fixed point, behind the same AMBA interfaces as the FFT accelerator
(`../fft_amba`). Its number formats are chosen by a numerics study against the
float64 filter of `../PyControls`. In the SoC (`../rv_fft_soc` v2.1) it closes a
cart-pole control loop with RV32IM firmware computing the LQR law.

**Status: done. v1.0 (the standalone accelerator, Phases 1–7) and Phases 8–10 (SoC integration and the closed loop, in `../rv_fft_soc` v2.1).** Results: `docs/results.md` (v1.0) and `../rv_fft_soc/docs/kf_results.md` (in the SoC). Postmortem: `docs/bug_postmortem.md`.

| Phase | State |
| --- | --- |
| 1, numerics study | done (`docs/numerics.md`). 34 configurations × 12 systems × 100 seeds × 10,000 steps against float64. No configuration meets the pre-registered rule, and neither does float64 itself (N11). The closest is **W = 18, block floating point, half-even, standard form, upper-stored P**: ΔRMSE ≤ 0.038 %, 0 divergences, NEES within 9 / 9,900 steps of float64. LANES = 4 (209 cycles per cart-pole step in the cost model). W = 22 is the documented runner-up |
| 2, microarchitecture | specified: `docs/architecture.md` (skewed scratchpad banks, upper-stored P with reflected reads, lane datapath, registers, streams) and `docs/microcode.md` (descriptors, instruction words, programs). §0 now holds the study's W, scaling, form and LANES |
| 3, arithmetic RTL | done: `rtl/kf_arith.sv` (leading-bit detector, writeback with half-even rounding and saturation, reciprocal divider), bit-exact against the model at W = 16/18/25/32 (`scripts/run_regression.py`, 4/4), rounding and saturation proved by SymbiYosys (`formal/`) |
| 4, scratchpad and sequencer | done: `rtl/kf_core.sv` (skewed 4-bank scratchpad with reflected reads, 4 MAC lanes, BFP staging and writeback pass, reciprocal, IN/OUT streams, microcode sequencer with a program check). Bit-exact with the model on all 12 systems at 1/2/4/8 lanes with stalling streams, cycle-exact with `kf_program.cost_rtl` (325 cycles per cart-pole step at 4 lanes), directed failure-path tests, 25/25 mutants (`scripts/mutation_check.py`), `verilator -Wall` clean at every parameter set (`scripts/lint.py`) |
| 5, top and interfaces | done: `rtl/kf_top.sv` (Project 2's AXI4-Lite slave, CONTROL/STATUS/counters, BATCH mode, irq). The block test's command files replayed through AXI4-Lite with random handshake delays under Project 2's protocol checkers (8/8), 12/12 top-level mutants (37/37 in all at the time; 45/45 after Phase 7) |
| 6, sweeps and FPGA | done: 125 MHz met on xc7k325t at W = 18, 4 lanes (WNS +0.082 ns; 9,911 LUT, 5,837 FF, 4 DSP48E1, 12 RAMB18) after the timing fixes of N18. LANES sweep 1/2/4/8 and W = 22 in `results/fpga.md`: 8 lanes miss 125 MHz; W = 22 costs +17 % LUTs, not a second DSP per MAC (N19), and is verified as a build option |
| 7, v1.0 | done. Every operation shape (all 4,608 GEMM combinations up to 8 × 8 × 8, RECIP, IN, OUT) at 4 lane counts and W = 22, bit-exact and cycle-exact (N20). 1,008,000 filter steps with the whole state hashed after every step, 0 mismatches (N23). 8 untested program-check conditions found and covered, with the assembler's missing rules 6 and 8 added (N22). 14 program mutants against the float reference (N22). The regression is 156/156 and RTL mutants 45/45 (33 in kf_core, 12 in kf_top). `docs/results.md`, `docs/bug_postmortem.md` |
| 8–10 | done in `../rv_fft_soc` v2.1 (`SOC_CORE=v2m_kf`): kf_top at 0x8008_0000 in clk_cpu, RV32IM firmware with an integer LQR law, a simulated nonlinear cart-pole. One step takes 478 cycles polled against 69,630 for the same filter in bit-exact C (146×; 60× against a perfect I-cache); DMA batch 329 cycles per step (380,000 steps/s). The closed loop matches PyControls and the bit-exact model word for word on 5 noise seeds, J within 0.02 % of float64, paced at 100 kHz with no missed deadline. `../rv_fft_soc/docs/kf_results.md`, findings K1–K5 in `../rv_fft_soc/docs/kf_findings.md` |

Every bug and surprise is in `docs/findings.md` (N1–N23), summarized in `docs/bug_postmortem.md`.

| Document | Content |
| --- | --- |
| `docs/design.md` | the filter (sequential scalar updates, standard vs Joseph form, symmetry), the PyControls reference, the benchmark systems, the numerics study protocol and its choice rule, the architecture decisions with their alternatives |
| `docs/findings.md` | every bug, surprise and plan change, with the evidence |
| `docs/numerics.md` | the Phase 1 result: W-versus-accuracy curve, why each alternative lost, the W = 18 / W = 22 decision, LANES |
| `docs/architecture.md`, `docs/microcode.md` | the Phase 2 specification, with as-built notes |
| `docs/results.md` | v1.0 numbers: numerics, cycles per step and where they go, FPGA, energy estimate, verification, and a summary of the SoC measurements |
| `docs/bug_postmortem.md` | the findings grouped: what went wrong, how it was found, what changed |

Development order (the plan's rule: **numerics first, no RTL before the study
has fixed the formats, the update form and the microcode**):

1. Phase 1, numerics study (Python): `python/kf_float.py`, `kf_fixed.py`,
   `numerics_study.py` → `results/numerics.json`, `docs/numerics.md`.
2. Phase 2, microarchitecture spec: scratchpad layout, op set, microcode
   format, register map (`docs/architecture.md`, `docs/microcode.md`).
3. Phases 3–7: arithmetic, scratchpad and sequencer, top and interfaces,
   sweeps and FPGA, v1.0.
4. Phases 8–10: SoC integration and the closed loop (needs Projects 4 and 5), in `../rv_fft_soc` v2.1: `../rv_fft_soc/docs/kf_results.md`.

Verification commands (each writes a JSON file under `results/`):

```bash
python3 scripts/run_regression.py --jobs 4     # 156 runs: arithmetic, block, top level
python3 scripts/run_long.py --jobs 4           # 1,008,000 filter steps
python3 scripts/mutation_check.py --jobs 4     # 45 RTL mutants
python3 scripts/program_mutation.py            # 14 program mutants
python3 python/kf_float.py                     # float reference against PyControls
python3 scripts/lint.py
```

**On a chip process (Sky130).** `kf_top` (W = 18, 4 lanes) was also taken through Yosys and a full OpenROAD
place-and-route flow on SkyWater 130 nm, typical corner (`../asic_flow`). The 12
scratchpad banks that are block RAM on the FPGA (12 × 256 × 18 = 55,296 bits) are cut out as SRAM macros, with no area
claimed for them; the four 18 × 18 multipliers, DSP48 blocks on the FPGA, are built from gates here.

| | Sky130 HD, post-route |
| --- | --- |
| Standard-cell area | 553,132 µm² (53,758 cells, 8,513 sequential) on a 1,154 × 1,154 µm die |
| Timing | 15.0 ns met: WNS +0.343 ns (to a scratchpad address output), register-to-register +0.837 ns = 70.6 MHz; hold +0.311 ns; clock skew 0.166 ns |
| Checks | 0 routing, slew, capacitance and antenna violations |

Earlier runs shaped the flow (`../asic_flow/README.md`): one (kept in `../asic_flow/runs/kf/pnr_v2/`) left a 1.82 ns
slew from 13 antenna diodes on one net, which added a repair after the antenna step; the next lost its route to a failing
report, which moved the checkpoint before the reports. The final run left 2 antenna violations, cleared by `antenna_fix.tcl` (231 diodes in 3
rounds), after which one diode-loaded net was over the slew limit and `eco_upsize.tcl` upsized its driver.

PyControls (`../PyControls`) is used read-only: the study imports it and never
writes into it.

