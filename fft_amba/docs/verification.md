# Verification

Totals (runs, frames, samples, mismatches, assertion failures, seeds) are
generated into [results.md](results.md) from
`results/regression/*_summary.json`.

## 1. Strategy — every layer independently, then composed

| Layer | Bench / script | What is compared against |
| --- | --- | --- |
| mathematics | `python/tests/test_reference.py` | definitions (exact fractions), numpy FFT |
| Python fixed-point model | same | numpy FFT (SNR > 60 dB, every schedule × rounding × size), exact results for impulse/constant with full growth, overflow checks |
| fixed-point primitives | `tb/unit/tb_fxp.sv` | exhaustive: rounding (4 modes × 8 shifts × 256 values), saturation, narrowing, butterfly adder (65 536 operand sets) vs real-arithmetic reference |
| complex multiplier | `tb_complex_mult.sv` | 625 corner combinations + 19 k random, random clock enable, 64-bit reference, latency 3 |
| twiddle ROM | `tb_twiddle_rom.sv` | every address of every span (2D = 4 … 1024) vs tables written by the generator, TW 12 and 16 |
| one SDF stage | `tb_fft_stage.sv` | random samples inside the guard disk, random bubbles and stalls, flush; reference from the block definition with twiddles from $cos/$sin (independent of the package); latency D + 3; D = 1 … 512, both scales, four roundings |
| reorder buffer | `tb_reorder_buffer.sv` | natural-order permutation of tagged samples, random valid/ready, **zero stalls** in continuous flow, N = 16 … 1024 |
| output scaler | `tb_output_scaler.sv` | every shift, random magnitudes and full-scale extremes, per-frame SAT_COUNT / PEAK_EXP, W_INT 16 … 26, four roundings |
| skid buffer + FIFO | `tb_axis_register.sv` | order / loss / duplication under six valid/ready densities, 1 beat/cycle, soft-clear rules, FIFO vs queue model |
| AXI4-Lite slave | `tb_axi_lite_slave.sv` | register model with wait states, SLVERR, strobes, read side effects, concurrent read+write, protocol checker |
| SDF core | `tb_fft_core.sv` | Python model, full width, bit-reversed slot order, random bubbles/stalls, drain; latency N − 2 + 4·log2N; N = 16 … 1024, both schedules |
| full accelerator | `tb/tb_fft.sv` | Python model bit-exact at the port, per-frame statistics, registers, protocol and design assertions |

The Python model is the oracle for bit-exactness and is itself checked against
numpy's float FFT, so a conceptual error shared by RTL and model (e.g. a wrong
twiddle index) would still show up as a large float error.

## 2. Full-accelerator environment (`tb/`)

* `frame_generator.sv` loads a vector set written by `python/run_reference.py`
  (`stim.hex`, `shifts.hex`, `exp.hex`, `exp_stats.hex`).
* `axis_driver.sv` (queue-driven, random TVALID density, frame gating so the
  SCALE write for frame f completes before f's first beat), `axis_monitor.sv`
  (random TREADY), `axi_lite_driver.sv` (random AW/W order and gaps, random
  BREADY/RREADY delay), `scoreboard.sv` (`axis_scoreboard`: bit-exact compare,
  TLAST position, unexpected and missing beats).
* SCALE for frame f + 1 is written at a random point *during* frame f — the
  "mid-frame write affects only the next frame" rule is exercised in every run
  with changing shifts.
* Hierarchical statistics checker: every frame's SAT_COUNT/PEAK_EXP pulse is
  compared with the model.
* End-of-run checks: BUSY clear, DONE set, sticky error bits = expected (from the
  Python framing model), each sticky bit cleared individually by W1C, FRAME_COUNT,
  SAT_COUNT, PEAK_EXP, VERSION.
* Reset injection: soft or hard reset after B beats of frame K; the stream resumes
  at frame K + 1; the beat surviving a soft reset (presented on m_axis) is
  identified and excluded.
* Deterministic randomness: xorshift64* generators seeded from `+seed` (no
  simulator RNG), so a seed reproduces a run on any simulator.
* Timing discipline: the DUT acts on posedge, every testbench process drives and
  samples at negedge (+1 time unit) — no testbench/DUT races.
* Python re-checks every dumped RTL output independently
  (`numerical.python_bitexact` in each run's JSON) and adds error statistics
  against the float FFT.

## 3. Assertions (`tb/assertions/`, bound with `fft_binds.sv`; RTL contains no simulation code)

| Checker | Properties |
| --- | --- |
| `axis_protocol_sva` (×2: s_axis, m_axis) | stability while stalled, no TVALID withdrawal, TLAST only with TVALID, no X on TVALID |
| `axil_protocol_sva` (s_axil) | five-channel stability, response accounting, bounds |
| `fft_stage_sva` (every stage) | SDF invariants, no internal overflow, token conservation (output ≤ input, held ≤ 2D + 4) |
| `fft_top_sva` | output beats ≤ N × frames started, TLAST exactly every N-th beat, per-frame FIFO never over/underflows |

Every failure increments `sva_pkg::fail_count`, which is reported in the run's
JSON; a non-zero count fails the run. Pipeline latency is asserted by the stage
and core benches (exact values above).

## 4. Regression

`scripts/run_regression.py` (also `make -C sim unit|smoke|full`):

* `unit` — 34 runs (the table above, several parameter sets each).
* `full` — 175 runs: every size N = 64 … 1024 with all eleven directed signal
  types (zero, impulse, constant, tone, two tones, real sinusoid, complex
  sinusoid with leakage, random, maximum amplitude, near-overflow, alternating),
  random mixes under four valid/ready patterns, framing errors, single-frame
  drain and long continuous streams; at N = 256 the register test, each framing
  error, TLAST_IGNORE, ENABLE toggling, eight soft/hard reset placements, every
  OUT_SHIFT, saturation; and 17 architecture/arithmetic variants (W_INT 17–25,
  scale-all schedule, bit-reversed output, every rounding mode, TW 12/18,
  N = 4 and 8, N = 1024 at full growth), each with random, error and near-overflow
  vectors; plus extra random seeds.
* Every run writes one JSON (`rtl-regression-v1`), the suite a summary with totals,
  seeds, configurations and tool versions.

## 5. Verifying the verification — mutation test

`scripts/mutation_test.py` injects ten plausible RTL bugs one at a time (wrong
reorder map, off-by-one ready, missing twiddle multiply, wrong reset of a stage
pointer, scaler ignoring backpressure, missing zero padding, rounding bias, W1C
clearing the wrong bit, OUT_SHIFT latched at the wrong point, core-FIFO credit
check removed) and requires the full-accelerator bench to fail on each. Outcome in
`results/mutation_test.json` (results.md). One mutant tried during development —
raising the FIFO credit threshold from CF_DEPTH − 2 to CF_DEPTH − 1 — survived and
turned out to be *equivalent* (adv lags the count by exactly one cycle, so it still
cannot overflow); it is documented in architecture.md §4 and replaced by a
mutant that removes the check.

The first mutation run also exposed a real verification hole: the end-of-run
W1C check cleared all sticky bits with one write, so a register bank clearing the
wrong bit passed. The bench now clears each bit separately and checks the others
(see bug_postmortem.md).

## 6. Coverage of the plan's checklist

Sample count, frame boundaries, output ordering, numerical correctness (bit-exact),
dropped / duplicated / unexpected samples, backpressure, control registers,
every OUT_SHIFT, mid-frame SCALE, SAT_COUNT and PEAK_EXP per frame, saturation
never wraps (scaler unit test + saturation runs), every framing-error case, reset
during an active frame (soft and hard), single-frame drain.

## 7. Tools and reproducibility

Verilator 5.051 (`--binary --timing --assert`), Python 3.11 + numpy, Yosys 0.68 +
yosys-slang, Vivado 2026.1 (versions recorded in each suite summary). Verilator's
generated makefiles reject directories containing spaces; the scripts pass
`-MAKEFLAGS CURDIR=obj` (CURDIR is only used by that check). Icarus Verilog is not
used: the benches rely on concurrent SVA and SystemVerilog queues/structs.
