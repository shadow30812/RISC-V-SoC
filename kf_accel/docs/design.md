# kf_accel design: a fixed-point Kalman filter accelerator

Status: **design (before Phase 1)**. Nothing here is a measured result yet.
This document fixes the filter, the reference, the study protocol and the
architecture's degrees of freedom, with the reason for every choice, so that
the numerics study (Phase 1) only has to pick values for parameters, not invent
the design.

## 1. The filter

Discrete-time linear model, n ≤ 8 states, p ≤ 2 inputs, m ≤ 4 measurements:

    x[k+1] = A x[k] + B u[k] + w[k],   w ~ N(0, Q)
    z[k]   = H x[k] + v[k],            v ~ N(0, R),  R diagonal

One filter step is

    predict:   x ← A x + B u
               P ← A P Aᵀ + Q
    update, for each measurement i = 1..m (row hᵢ of H, variance rᵢ):
               s = hᵢ P hᵢᵀ + rᵢ                 (a scalar)
               k = P hᵢᵀ / s                     (n-vector: one reciprocal, n multiplies)
               x ← x + k (zᵢ − hᵢ x)
               P ← P − k (hᵢ P)                  standard form, or
               P ← (I − k hᵢ) P (I − k hᵢ)ᵀ + k rᵢ kᵀ   Joseph form

### 1.1 Why sequential scalar updates

The textbook update (and PyControls' `KalmanFilter.update`,
`PyControls/core/estimator.py`) forms S = H P Hᵀ + R and inverts the m × m
matrix. For **diagonal R** the measurements are independent given the state,
and processing them one at a time is exactly equivalent in exact arithmetic.
Each "inverse" is then a scalar reciprocal: no matrix inversion hardware, and a
data-independent schedule. *Alternative:* a small m × m inverse (Gauss–Jordan on
the MAC lanes). It is general (correlated R), but it adds a data-dependent pivot
and roughly m³ extra operations. Non-diagonal R is out of scope for v1.0.
Where it matters, a constant whitening transform (Cholesky of R, done once offline) restores the diagonal case.

### 1.2 Standard versus Joseph form

In exact arithmetic both forms give the same P. In finite precision the
standard form P − k h P can lose symmetry and positive definiteness, because it
subtracts two nearly equal quantities. The Joseph form is a sum of two
positive semi-definite terms, so it stays positive semi-definite under rounding.
The price is MACs:

| per step, n = 4, p = 1, m = 2 | MACs |
| --- | ---: |
| predict: A x + B u | 20 |
| predict: A P Aᵀ (two 4 × 4 × 4 products) | 128 |
| per measurement: P hᵀ 16, h P hᵀ 4, k 4, h x 4, x update 4 | 32 |
| per measurement, standard form: k (h P) | 16 |
| per measurement, Joseph form: I − k h 16, two 4 × 4 × 4 products 128, k r kᵀ 20 | 164 |
| **total, standard form** | **244** |
| **total, Joseph form** | **540** |

So the Joseph form costs 2.2× the MACs of the whole step at n = 4. The study
measures whether fixed point *needs* it (§3.3). That is the question, not a foregone
conclusion.

### 1.3 Symmetry: store the upper triangle, or symmetrize

P is symmetric. Two ways to keep it exactly symmetric in fixed point:

- **Symmetrize** after each update, P ← (P + Pᵀ)/2. This is an extra n² op, plus
  one rounding.
- **Compute and store only the upper triangle**, and read Pᵀ = P from the same
  storage. Symmetry is then exact by construction, and the products that write P
  compute only n(n+1)/2 of the n² outputs (10 of 16, 37.5 % fewer, at n = 4).

The second is better if the scratchpad addressing can serve "read element
(j, i) when j > i" without a copy. The scratchpad already needs a transpose mode
(§4.2), so this is the preferred design. The study's model implements both, and
the cost difference in sequencer complexity is decided in Phase 2.

## 2. Reference and benchmark systems

### 2.1 What PyControls provides (read-only, `tmp/PyControls`)

- `core/estimator.py` `KalmanFilter`: float64, the full-matrix update with
  `np.linalg.inv(S)` and the standard form P ← (I − K C) P. P₀ = 0.1 I unless
  given. This is the **accuracy reference**: the fixed-point filter is
  compared with it, and is never expected to match it bit for bit.
- `systems/pendulum.py`: the cart-pole linearised about upright
  (`_linear_pendulum_matrices`), parameters in `helpers/config.py`
  `PENDULUM_PARAMS` (M = 1.0 kg, m = 0.1 kg, l = 0.5 m, b = 0.05, g = 9.81),
  LQR weights `PENDULUM_LQR_PARAMS` (Q = diag(5, 1, 10, 1), R = 0.1), and the
  Kalman noise scales `PRESET_SIM_PARAMS` (process 1e-4, measurement 0.01).
- `core/control_utils.py` `dlqr`: the discrete LQR gain for the closed loop
  (Phases 8–10).

The study imports these modules (the PyControls folder is added to the
Python path, never modified). Its own float64 sequential filter must agree
with PyControls' filter to rounding error (≈ 1e-12 relative) on every
benchmark. That check comes first, because it shows that the sequential form (§1.1) and
the reference describe the same filter.

### 2.2 Systems

1. **Cart-pole** (n = 4, p = 1, m = 2: cart position and pole angle),
   discretised by zero-order hold at the study's sample period.
2. **The PWM-DAC voltage source** (n = 1, m = 1): the Kalman filter + PI
   controller deployed on hardware in `PyControls/HIL_PWM_Firmware` (report:
   `HIL_PWM_Firmware/Project Report/PWM Project Report.md`). The plant there has
   negligible dynamics and is limited by PWM ripple and ADC noise, so the filter
   is tuned with very low process noise. That is a scaling stress case for fixed
   point (Q/R far below 1) tied to a real deployed filter.
3. **Seeded random stable systems**, n = 2…8, including stress cases:
   ill-conditioned P₀, Q/R ratios over 10⁻⁴…10⁴, a lightly damped pole
   near the unit circle.

## 3. Numerics study protocol (Phase 1), fixed before running

### 3.1 Degrees of freedom

| Parameter | Values | Why these |
| --- | --- | --- |
| word length W | 18, 24, 25, 32 | DSP48E1 is 25 × 18. W = 18 is one DSP per MAC, W = 24/25 two, W = 32 about four |
| accumulator W_ACC | W·2 + guard bits (log₂ n + 2) | a dot product of n terms cannot overflow |
| scaling | static Q-format per matrix group, or per-matrix block floating point | static is cheapest; block-FP is the FFT's PEAK_EXP idea applied to matrices |
| rounding | half-even (Project 2's block), truncation | truncation is the baseline that shows what rounding buys |
| update form | standard, Joseph; each with/without symmetry handling (§1.3) | §1.2 |

### 3.2 Metrics per configuration (S seeds × T steps, target 100 × 10,000)

- state RMSE against the true state, and its increase over the float64 filter (%);
- **NEES**, the normalised estimation error squared, against its 95 % χ² bounds.
  It shows whether P still describes the actual error. A filter can have a good RMSE
  and an inconsistent, overconfident P;
- divergences (P not positive definite, or a negative diagonal element);
- saturation events per step;
- steady-state gain error against the DARE solution.

### 3.3 The choice rule (stated now, so the result cannot be fitted to it)

Choose the **smallest W, and among equal W the cheapest scaling and update form**,
for which, on every system and every seed:

- the RMSE increase over float64 stays within **1 %**,
- NEES stays inside its 95 % bounds for at least 95 % of the steps,
- there are **0 divergences**.

The result is reported as a W-versus-accuracy curve with the knee marked, the
analogue of Project 2's precision study (92.40 dB at W_INT = 22 against 93.53 dB
at the best width). If no configuration satisfies the rule at W ≤ 32, the
report says so and gives the closest one. The rule is not relaxed after the fact.

### 3.4 Cost model, from the same study

For each update form, n and LANES: MACs, reciprocals and estimated cycles per
step (the MAC table of §1.2 generalised, plus pipeline fill per op). LANES is
chosen from this curve and the DSP budget, not from the RTL.

## 4. Architecture

### 4.1 Overview

```text
s_axil (control, matrices, microcode) --> regs / host port --+
s_axis (u, z per step)               --> input staging ------+
                                                             v
               +--------- microcode sequencer (program RAM, PC, loop counter)
               |                       | op, dims, addresses, transpose flags
               v                       v
     matrix scratchpad (LANES banks) ==> LANES x MAC lane (DSP48E1, W_ACC)
               ^                       |  writeback: shift, round half-even, saturate
               +-----------------------+  (block-FP: leading-bit detect, new exponent)
                                       |
                         reciprocal unit (normalise + divide)
                                       |
m_axis (x estimate) <-- output staging +--> STATUS / step_done interrupt
```

### 4.2 Decisions and their alternatives

| Decision | Chosen | Alternatives | Why / cost |
| --- | --- | --- | --- |
| Engine | small matrix engine, LANES ∈ {1, 2, 4, 8} parallel MACs | a fully unrolled datapath for n = 4; a systolic array | The fixed-n datapath is fastest but serves one n. A systolic array needs n² PEs and wins only for large n. Lanes scale with the DSP budget and serve every n ≤ 8 |
| Lane mapping | lane j computes output row j; the other operand is broadcast | lanes split one dot product, then an adder tree | Row-per-lane needs no reduction tree, and every lane writes its own result. A matrix product takes ≈ n³ / LANES cycles |
| Scratchpad | row-interleaved across LANES LUT-RAM banks; transpose by addressing | one BRAM; copies for transposes | The banks give LANES rows per cycle, and there is no transpose copy (AᵀP, PAᵀ, the upper-triangle P of §1.3). The cost is address generation logic, specified in Phase 2 before RTL |
| Control | microcode (GEMM/GEMV with transpose flags, ADD, SUB, AXPY, SCALE, RECIP, SYMM, COPY, WAIT_INPUT, EMIT_OUTPUT, LOOP) | a hard-wired FSM per update form | The same RTL runs the standard, Joseph and steady-state filters, and later an ADMM MPC program. One assembler (`uasm.py`) emits the program for both the RTL and the Python model, so they cannot disagree on the schedule |
| Reciprocal | normalise s to [1, 2), then divide with the RV32IMC_Zicsr v2.0 iterative divider (`RV32IMC_Zicsr/src/muldiv.v` `div_unit`, verified by riscv-tests, random lockstep and mutants) | Newton–Raphson on the MAC lanes; a lookup table plus one iteration | Reuses verified arithmetic. ≈ 34 cycles per reciprocal, m per step, small against ≈ 150 MAC cycles. Newton–Raphson is costed in the Phase 1 model only |
| Number format | decided by the study (§3) | — | — |
| Clock domain in the SoC | clk_cpu, as a local slave at 0x8008_0000 | clk_dsp behind `axil_cdc` | A control loop is latency-bound: a local MMIO access is 8 cycles, a CDC'd one 12–69 (v1.0 measurement). This is argued with numbers in Phase 8 |
| Interfaces | AXI4-Lite registers + matrix/microcode windows; AXI4-Stream in/out (u, z → x̂) | AXI4-Lite only | The stream lets Project 5's DMA run a batch of logged measurements (throughput mode). In closed loop the CPU writes the same stream through MMIO |
| Failure handling | saturation counter, sticky divergence flag (s ≤ 0 or below a minimum magnitude; negative diagonal of P), no hang | silent wrap | A fixed-point filter that diverges must say so; the firmware can reset P |

### 4.3 Registers (draft, frozen in Phase 2)

CONTROL (start step, reset filter, mode: full / steady-state), STATUS (busy,
done, sticky saturation, divergence), CONFIG (n, m, p, format), VERSION,
STEP_COUNT, SAT_COUNT, CYCLES_LAST_STEP, then windows for A, B, H, Q, R, P₀, x₀ and
the microcode RAM. Project 2's `axi_lite_slave.sv` provides the AXI4-Lite side
(SLVERR on unknown offsets, as in every block of this portfolio).

## 5. In the SoC (Phases 8–10)

- Slave at **0x8008_0000** on the SoC interconnect (1 × 9 after Project 5's
  1 × 8), and interrupt source 4 of `axil_intc` (`step_done`).
- A simulation-only plant slave at 0x8009_0000 integrates the nonlinear
  cart-pole (RK4, SystemVerilog `real`) with seeded measurement noise. It never
  reaches synthesis, and is checked against the Python plant.
- Firmware loop per step: read sensors, push u and z, wait for x̂, compute
  u = −K x̂ on RV32IM with K from PyControls' `dlqr`, saturate, write the
  actuator.
- Baselines on the same core: the same fixed-point filter in C (bit-exact with
  the accelerator, the fair comparison) and a naive soft-float double port.

**Expected (a hypothesis to test):** the Joseph-form step at n = 4 is 540 MACs, about
135 cycles with 4 lanes plus fill and reciprocals, so roughly 150–250 cycles.
The fixed-point C version on RV32IM needs about 10 cycles per 64-bit-accumulate MAC,
several thousand cycles per step. So the speedup over fair software should be tens of times,
not hundreds. The stronger results are likely the numerics (float accuracy at W bits) and the
closed-loop rate, and the README will say so.

**Outcome.** The built filter uses the standard form (the numerics study's choice), and a cart-pole step takes
325 cycles at 4 lanes, not 150–250, because the estimate counted MACs and not the per-operation overhead
(`docs/findings.md` N14, `docs/results.md`). The bit-exact C version on the RV32IM core takes 69,630 cycles, so
the speedup is 146× (60× against the same C with a perfect I-cache), more than the "tens" expected
(`../rv_fft_soc/docs/kf_results.md`).

## 6. What Phase 1 must deliver before any RTL

1. `python/kf_float.py`: the sequential float64 filter, agreeing with
   PyControls' filter to rounding error on every benchmark (§2.1).
2. `python/kf_fixed.py`: the bit-exact fixed-point model, parameterised as in §3.1,
   with every primitive (MAC, round, saturate, reciprocal) a separate function
   the RTL unit tests will call.
3. `python/numerics_study.py`: the Monte Carlo study and the choice of §3.3,
   written to `results/numerics.json` and `docs/numerics.md`.
4. The cost model of §3.4 and the chosen LANES.
