# kf_accel findings log

Every bug, surprise and design correction found while building kf_accel,
in the order found. Each entry: what happened, why, what changed, and where
the evidence is. It feeds `bug_postmortem.md` at v1.0.

## Phase 1 (numerics study)

### N1. The standard-form update diverges in float64 without symmetric storage

- **Seen:** the sequential float64 filter, standard form, P stored in full
  (symmetry "none"), on the cart-pole. P grew to 3e14 after about 1,000
  steps, while PyControls' batch filter stayed at 1.2e-2.
- **Why:** the program reuses (P hᵀ)ᵀ for h P (saving one n × n product per
  measurement). That is exact only for a symmetric P. Rounding makes P slightly
  asymmetric, the update does not damp the asymmetric part, and the prediction
  A P Aᵀ amplifies it with the cart-pole's unstable pole (|λ| = 1.037 per
  step).
- **Change:** the float baseline stores P as its upper triangle (symmetry
  "upper", the preferred hardware design of design.md §1.3). The study keeps
  "none" as a measured variant, to show that symmetric storage is required.
  It is not a free option.
- **Evidence:** `python/kf_float.py` docstring; the "none" rows of `results/numerics.json`.

### N2. PyControls' own filter was less accurate than the sequential one on non-normal systems

- **Seen:** the first PyControls check failed at a relative difference of 1.5e-8
  (tolerance 1e-9) on the random n = 6 systems.
- **Why:** a long-double batch Joseph-form filter showed that the sequential float64 filter
  was within ~1e-11, and PyControls' (I − K C) P update was the one off by ~1e-8. Those
  random systems had strongly non-normal A (see N3).
- **Change:** the check now has three legs (sequential vs PyControls,
  sequential vs long double, PyControls vs long double), with tolerances 1e-9
  against long double and 1e-6 against PyControls. With the corrected systems
  all differences are ≤ 2.5e-12.
- **Evidence:** `results/pycontrols_check.json`.

### N3. The first random-system generator made strongly non-normal A matrices

- **Seen:** in the smoke run, every configuration diverged on "rand_n6_ill_p0", even
  W = 18 block floating point. max |A| was 10.6 for eigenvalues ≤ 0.98, and the
  eigenvector matrix's condition number was 10³–10⁴.
- **Why:** eigenvector bases of random unit columns are badly conditioned for
  n ≥ 6. Quantizing such an A moves its eigenvalues by about cond × ulp, enough to
  push one past 1. That is coefficient sensitivity, a real fixed-point failure, but
  not one of the stress cases the design listed (ill-conditioned P₀, extreme Q/R,
  a lightly damped pole).
- **Change:** nominal random systems use an eigenvector basis with condition
  number ≤ 2. One strongly non-normal system (`rand_n6_nonnormal`, the
  generator that failed) is kept as a **probe**. The study reports it, but it
  is outside the choice rule because the rule's benchmark set was fixed in
  design.md §2.2. This change was made before the full study ran, after the
  smoke run only.
- **Evidence:** `python/kf_systems.py` (`random_system`, `PROBES`).

### N4. A block-floating-point exponent overflowed to infinity on a diverged run

- **Seen:** on diverged seeds the BFP exponent grew without bound, and the dequantized values
  became inf, which crashed the eigenvalue check (`LinAlgError`).
- **Why:** the model's exponents were unbounded Python integers, while hardware exponents
  are registers.
- **Change:** stored exponents are 8-bit signed (−128…127). A result above
  the range saturates and flags divergence. One below it loses low bits (underflow).
  The metrics now treat non-finite matrices as diverged.
- **Evidence:** `python/kf_fixed.py` (EXP_MIN/EXP_MAX), `python/numerics_study.py` (Metrics.update).

### N5. The reciprocal cannot reuse the RV32I 32/32 divider at full precision (design change)

- **Found while writing the model:** 1/s needs a power-of-two dividend of
  2^(2W) for a W-bit quotient after normalization. The RV32I `div_unit` takes a
  32-bit dividend. At W = 18 that gives a 15-bit quotient, less than the format holds.
- **Change:** the model specifies a dedicated restoring divider (W + 3
  quotient bits, sticky bit from the remainder, about W + 3 cycles). design.md §4.2
  "Reciprocal" is revised in Phase 2.
- **Evidence:** `python/kf_fixed.py` `_recip`, `python/test_primitives.py`.

### N6. The NEES criterion is close to its own noise floor

- **Seen (smoke run, S = 20, T = 600):** the float64 filter itself had
  the seed-averaged NEES inside its 95 % bounds for 94.3–96.5 % of the steps.
- **Why:** for a consistent filter, the expected fraction inside 95 % bounds is
  95 %. So the rule "≥ 95 % of steps" passes or fails a correct filter by chance.
- **Status:** the rule is not changed. design.md §3.3 says it is not relaxed after the fact.
  The full study reports the float64 baseline's own fraction next to every
  configuration, and numerics.md states what the criterion can and cannot
  decide.

### N7. The study's grid was cut for runtime before any result was summarized

- **Seen:** the first full run (44 configurations × 12 systems, 100 seeds × 10,000 steps)
  was on course for about 12 hours at 2 cores. The fixed-point model spent most of its time in
  numpy call overhead (`shift_round`, `blen`, `np.clip`).
- **Change:**
  - The model's hot paths were rewritten: zero shifts are skipped, saturation is checked
    by direct comparison, and the leading-bit detector runs only when needed. The rewrite
    gives **bit-identical** integers to the previous version: mantissas, exponents,
    saturation counts and divergence flags were compared on 6 systems × 4 widths × 2
    scalings × 4 form/rounding/symmetry variants × 150 steps, with 0 differences. It is 1.65× faster.
  - The grid lost W = 28 (between 25 and 32, no new information) and the side studies
    at W = 24 (they stay at W = 18): 34 configurations.
  - The first run was aborted, and none of its results were summarized or used. Its log is
    kept: `results/logs/numerics_run_grid44_aborted.log`.

## Phase 3 (arithmetic RTL)

### N8. A left shift of zero saturated: the formal check found a bug in the model and the RTL

- **Seen:** the SymbiYosys proof of `kf_writeback` (`formal/round_sat.sby`, exhaustive at W = 6
  against a specification written differently) failed on acc = 0, sh = −11, where the result was
  saturated to +31. The 100,000 random vectors at W = 16/18/25/32 had passed. They come from
  the Python model, and the model had the same bug.
- **Why:** the left-shift rule "saturate if blen(acc) + l > W − 1" treats a zero like any
  other value, but 0 << l is 0. blen(0) = 0, so any shift l ≥ W "saturated" a zero.
- **Fix:** `sat = (acc != 0) && ...` in `rtl/kf_arith.sv` and in `python/kf_fixed.py`. The
  vector generator now includes zeros with every shift. The proof passes (k-induction), and the
  RTL regression passes 4/4 at four widths.
- **Effect on the numerics study** (which was running when this was found): none. Static
  formats never left-shift a writeback: the most negative static writeback shift over all
  12 systems × 7 widths × 2 forms is 0 at W = 16 and +4 otherwise. Block floating point never
  left-shifts by W or more by construction (sh ≥ 2 − W). The only case left is an
  exponent-register overflow, which is already flagged as divergence.
- **Lesson:** vectors generated from a model can only show that the RTL equals the model. An
  independent specification (the formal check) is what tests the model.

### N9. The divider takes W + G + 2 cycles from start to done, not W + G + 1

One cycle loads the normalized divisor, then W + G + 1 quotient steps follow. The first
bench expectation was off by that load cycle; the arithmetic was right. A hand check at
W = 4 (64 / 5) caught a wrong starting remainder, 2^(W−2) instead of 2^(W−3), before the first run.

### N10. The W = 32 configs ran 30× slower than the rest; the study was restarted with exact two-limb accumulators

- **Seen:** at W ≤ 25 a configuration took 45–170 s per system (100 seeds × 10,000 steps).
  At W = 32 it took 250–6,250 s. After four hours, 90 of the 408 runs were done, and most of
  that time had gone into the 4 W = 32 configs of each system. The projection was about 16 more
  hours.
- **Why:** W_ACC = 2W + 4 = 68 bits does not fit int64. The model then switched every matrix to
  NumPy `object` arrays of Python integers. Those are exact, but every operation is a Python
  call per element.
- **Fix:** a wide accumulator is now two int64 limbs, value = H·2^16 + L with 0 ≤ L < 2^16
  (`wd_*` in `python/kf_fixed.py`). Only the accumulator is wide. Mantissas (≤ 32 bits) stay
  int64. A product sum is split as A = A_h·2^16 + A_l, which keeps every partial sum below 2^51.
  Only the reciprocal's dividend, 2^64, still uses Python integers, and that is one scalar
  per seed. The Python-integer path is kept as `Format(..., pyint=True)`, the reference.
- **Check:**
  - Exact integers on 6,000 random values up to 68 bits: the shift with rounding (both modes,
    shifts 0–80, with sticky) and leading-bit detection, plus negation, addition, left shift
    and an 8×8 matmul.
  - Whole filter runs: every matrix at every step identical to the Python-integer path. That
    covers 14 configurations on two systems, and the three run by `test_primitives.py`.
  - About 4× faster at 100 seeds; a W = 32 config now costs roughly what a W = 25 one does.
- **Effect:** none on any result. The two systems already finished at W = 32
  (`rand_n6_nominal`, `rand_n8_nominal`) used the Python-integer path, which is identical. The
  two systems in progress were rerun from the start.
- **Cost:** about one hour of lost compute, against roughly 12 hours saved.

### N11. The float64 filter itself fails the NEES rule on 8 of 11 systems, so no configuration passes

- **Seen:** the full study (100 seeds × 10,000 steps, 11 systems, 34 configurations) ended with
  `"chosen": null`. Every configuration failed on 7–9 systems, and float64 did too:
  its NEES-inside fractions are 0.9458–0.9594, below 0.95 on 8 systems (0.9458 on
  `rand_n4_light` to 0.9499 on `rand_n3_nominal`). Their mean over the 11 systems is 0.9498.
- **Why:** this is what N6 predicted. For a consistent filter the expected fraction is 95 %,
  so a "≥ 95 %" threshold fails a correct filter about half the time. One binomial standard
  error of the fraction over 9,900 steps is 0.22 percentage points, or 22 steps.
- **What design.md §3.3 says:** "If no configuration satisfies the rule at W ≤ 32, the report says so
  and gives the closest one. The rule is not relaxed after the fact." The rule is not relaxed:
  `results/numerics.json` keeps `"chosen": null`, and docs/numerics.md says so first.
- **"Closest", defined here after seeing the result (and marked as such):** the same rule, with the NEES floor
  on each system lowered to float64's own fraction where that is below 95 %, minus one standard
  error. That is: RMSE within 1 %, 0 divergences, and the NEES test as good as float64's to within its noise. The
  answer is **W18_bfp_even_standard_upper**. Its worst deficit is 9 steps of 9,900 (`rand_n4_q_large`), 0.09 points.
- **Sensitivity (`closest_by_tolerance`):** a tolerance of 0.1 points or more gives W = 18. A tolerance of
  0 or 0.05 points gives W22_bfp_even_standard_upper. So the choice between W = 18 and W = 22 rests on
  whether 9 steps of 9,900 on one system is a real loss. N12 shows that the effect is real but small, and where
  it comes from. The cost of W = 22 was given here as 2 DSP48E1 per MAC instead of 1. N19 corrects that: one DSP plus LUTs.
- **Without the NEES criterion at all** (`cheapest_without_nees_rule`), the answer is the same W = 18 configuration.

### N12. Block floating point resolves P's smallest eigenvalue to a few LSB on a high-Q system

- **Seen:** on `rand_n4_q_large` the NEES deficit was not monotonic in W. The standard form was 9 steps short of float64 at
  W = 18, 40 at W = 20 and 0 at W = 22. Joseph was 44 at W = 18 and 254 at W = 20. The RMSE matched float64 to
  0.0001 % at every W.
- **Why (measured, scratchpad diagnostic, 100 seeds × 2,000 steps):** float64's P on this system has eigenvalues
  from 2.2e-4 to 12, a condition number of 5.6e4 ≈ 2^16. All of P shares one exponent, so the smallest
  eigenvalue is about 2 LSB at W = 18 (P exponent −13) and 7 LSB at W = 20. Whitened by float64's P, the fixed-point P
  has eigenvalues:

  | | W = 18 | W = 20 | W = 22 |
  | --- | --- | --- | --- |
  | standard | 0.953 … 1.039 | 0.949 … 1.005 | 0.991 … 1.003 |
  | Joseph | 0.872 … 1.149 | 0.867 … 1.028 | 0.993 … 1.006 |

  NEES depends on P⁻¹, so a 5–13 % error along P's thinnest direction matters even though the gain
  (which uses P hᵀ, dominated by the large directions) is right to 2e-6. At W = 18 the over- and
  under-estimated directions roughly cancel in the NEES average. At W = 20 they cancel less. So the
  non-monotonic curve is a cancellation, and W = 18 is not more accurate than W = 20.
- **W = 16 on the same system** has 100 divergences, all at step 3. With P exponent −11 the LSB is 4.9e-4,
  larger than the smallest eigenvalue, and the stored P has a negative eigenvalue (−4.7e-5) at step 3. The
  study counts that as a divergence. The filter recovers by step 4.
- **Why Joseph is worse here:** Joseph's (I − k h) P (I − k h)ᵀ + k r kᵀ is three rounded products
  against the standard form's one, so it adds more rounding to the thin direction. Its usual advantage, keeping P positive
  definite under a wrong gain, does not apply when the gain is right to 1e-6.
- **Consequence for the hardware:**
  - The built engine (W = 18, BFP, standard) reports a P that is right to within about 5 % along its
    thinnest direction on the worst system, and much better on the others. A host that uses P for gating or
    confidence should know this; docs/numerics.md §5 says so.
  - The divergence check in hardware (CHKDIAG, architecture.md §7) looks at the diagonal only. The study's check uses
    eigenvalues. A P with a positive diagonal and a slightly negative eigenvalue, the W = 16 case,
    is not flagged by the hardware. At W = 18 the study saw no such step on any system.
- **Evidence:** `results/numerics.json` (`per_system`); `python/numerics_pcheck.py` reruns the whitening
  M = Lf⁻¹ P Lf⁻ᵀ (Lf the Cholesky factor of float64's P at the same step and seed) and writes
  `results/numerics_pcheck.json`.

### N13. In the Joseph form, L = I − k h saturates on almost every step, by at most 1 LSB

- **Seen:** at W = 18 BFP the Joseph configurations report about 0.99 saturations per step and seed on
  `rand_n4_q_small` (`saturations_per_step`), at every W. The standard form reports at most 2.6e-5.
- **Why (counted per destination, 10 seeds × 200 steps):** all 1,000 saturations were in L = I − k h. With k h
  tiny, the diagonal of L is 1 − ε. The leading-bit detector measures the accumulator before rounding, so the
  exponent is chosen to hold 1 − ε in W − 1 bits. Rounding then carries to 2^(W−1), one past the largest mantissa,
  and the writeback saturates to 2^(W−1) − 1. The error is 1 LSB, which is the rounding error anyway.
- **Change:** none. The standard form is built, and it almost never meets this case. The RTL does the same as the
  model (`kf_writeback` is bit-exact with it).
- **Consequence:** SAT_COUNT counts these 1-LSB carries as saturations, so a nonzero SAT_COUNT does not by itself
  mean overflow. architecture.md §7 uses SAT_COUNT as a diagnostic, not a divergence signal, and says this.
  *Alternative:* renormalize after rounding (a second detector, or shift once more on a carry). That would cost
  one comparison and a mux per lane to remove a 1-LSB effect, so it is not done.

## Phase 4 (scratchpad, lanes, sequencer: `rtl/kf_core.sv`)

### N14. The cost model was 31 % optimistic; the RTL now has an exact cycle model

- **Seen:** the first kf_core passed the block test bit for bit, but a cart-pole step took 378 cycles
  at 4 lanes, against 209 in `kf_program.cost` (the model behind the LANES choice, numerics.md §6).
- **Why:** the cost model counted only the GEMM issue cycles, a fill of 4, the BFP pass and the
  divider. The RTL also spends cycles on things the model left out:
  - per operation: a fetch cycle and a separate setup cycle;
  - per GEMM: a 7-cycle drain (scratchpad read, A/B, M, P, two combine stages, staging) instead of
    4, and a wait for the last write of the pass;
  - IN and OUT: one cycle per input word and three per output word;
  - the reciprocal's read, start and pass.
- **Change:**
  - Fetch and setup merged into one cycle.
  - The wait after the pass removed: the pass's last write lands during the next fetch, before any
    read of the next operation, because operations stay serial.
  - The drain goes straight into the pass.
  - Result: 303 cycles for the cart-pole, 917 at n = 8.
  - `kf_program.cost_rtl` now models the RTL exactly. Every step of the block test with
    non-stalling streams checks CYCLES_LAST_STEP against it: 36 runs × 75 steps, 12 systems, 1 / 4 / 8 lanes,
    and the directed file. All are equal.
- **Measured (cycles per step, streams never stalling):**

  | System | 1 lane | 2 | 4 | 8 | old estimate at 4 |
  | --- | ---: | ---: | ---: | ---: | ---: |
  | cart-pole (4, 2, 1) | 492 | 366 | **303** | 303 | 209 |
  | pwm_dac (1, 1, 1) | 136 | 136 | 136 | 136 | 82 |
  | rand_n4 (4, 2, 2) | 497 | 370 | 305 | 305 | 210 |
  | rand_n8 (8, 4, 2) | 2,141 | 1,326 | 917 | 713 | 768 |

- **Effect on decisions:** LANES = 4 still holds, and the case for it is stronger: 8 lanes gain nothing for
  n ≤ 4 and 22 % at n = 8. At 100 MHz a cart-pole step takes 3.0 µs, against a 10 ms sample period.
- **Later:** N18 added one cycle per writeback pass and per output word for timing. The as-built counts are
  514 / 388 / 325 / 325 (cart-pole) and 2,181 / 1,365 / 957 / 753 (n = 8) at 1 / 2 / 4 / 8 lanes, still
  checked against `cost_rtl` on every step.
- **Not done (kept for Phase 6 if timing allows):** overlapping one operation's pass with the next one's issue.
  That would save about 8 cycles per GEMM but needs hazard checks between operations. The serial design was
  chosen to avoid them (architecture.md §8).

### N15. The directed test found a bug in the model's new OUT function

- **Seen:** in the exponent-overflow case of the directed test, the RTL's output words were saturated
  and the model's were not: +max where the RTL had −max, and 0 where the RTL had +max.
- **Why:** `FixedFilter.output` (added in Phase 4 to define the OUT op) used `shift_round`, which caps
  a left shift at 62 bits. With x's exponent at 127 and OUT_EXP at −15 the shift is 142 bits, so the
  int64 value wrapped. Saturation was then decided from the wrapped value. `_writeback` was not
  affected: it already decides saturation from the bit count of the unshifted value (N8).
- **Fix:** `output` now does the same, and takes the saturation direction from the mantissa's sign. The RTL
  (`kf_writeback`) was right.
- **Lesson:** the directed cases corrupt the model and the RTL the same way and compare. That also tests
  the model's corner cases, which the study never reaches.

### N16. The first mutation run left 7 of 25 kf_core mutants alive, all of them test gaps

- **Seen:** `scripts/mutation_check.py` (25 single-line changes to `rtl/kf_core.sv`, each run on the cart-pole,
  n = 8 and directed files) detected 18 of 25 at first.
- **Why each survived, and what was added to `python/gen_core_directed.py` or the benches:**

  | Mutant | Gap | Added |
  | --- | --- | --- |
  | product_truncated | no program has an addend 2^21 above its products, so the combine stage's product rounding never ran. A first case with a large *nonzero* addend still missed it, because the products were then 21 bits below the result's precision | a zero addend with an exponent 18 above the alignment cap: the products' rounding is the result's LSB |
  | bmax_unmasked | masked lanes read never-written scratchpad words, which Verilator started at 0 | `--x-initial unique` and `+verilator+rand+reset+2` in every build and run |
  | exp_overflow_bound | the overflow case went far past 127 | an exponent of exactly 128 |
  | recip_bad_not_saturated | the second measurement's normal 1/s overwrote the saturated one before the check | s ≤ 0 on both measurements |
  | ucode_write_keeps_checked | every bad-program case also rewrote the descriptors, which forced the check anyway | a microcode-only change |
  | check_inner_dim | the dimension case also broke the outer dimension | an inner-only mismatch (tx = ph · x) |
  | div_cause_overwritten | each case had one kind of event | a negative diagonal followed by s ≤ 0 in the same step |

- **Result:** 25/25 detected (`results/mutation.json`). 11 mutants are caught only by the directed file.
- **RTL changes:** none. Every survivor was a test gap.

## Phase 5 (top level and interfaces: `rtl/kf_top.sv`)

### N17. Two testbench bugs and one protocol rule, found while connecting the AXI ports

- **TLAST without TVALID.** Project 2's AXI4-Stream checker requires TLAST to be low whenever TVALID
  is low. kf_core left m_tlast high after the last output beat, and the block bench's driver did the
  same on s_axis. Neither mattered to the data, but both broke a rule the SoC's checkers enforce. Both
  now clear TLAST with TVALID. Found by reading the checker before binding it, not by a failure.
- **The bench's AXI4-Lite master could send a write twice.** With random delays, the master raised AWVALID,
  waited a random gap, and only then started sampling the handshake. If the slave accepted AW during the
  gap, AWVALID stayed high, and the slave took it as a second write. The simulation then hung waiting for
  a response. The master now samples both handshakes every cycle from the moment each VALID rises. The
  RTL was right. The hang showed up only with stalls on, and the same file without stalls had passed.
- **Three checks the bench did not make**, found while choosing kf_top's mutants: STATUS.DONE was never
  read after the interrupt, the interrupt was never checked with IRQ_EN off, and the W1C bits were only ever
  cleared all together. Each is now checked: K clears one bit at a time and reads STATUS back after each.
  All 12 kf_top mutants are detected (`results/mutation.json`, 37/37 with kf_core's 25).

## Phase 6 (FPGA)

### N18. The first build reached 95 MHz; three changes closed 125 MHz

- **Seen:** kf_top out of context on xc7k325tffg900-2 at 8.0 ns (the SoC's clk_cpu, 125 MHz). WNS was
  −2.749 ns, so about 93 MHz. It used 15 DSP48E1 where 4 lanes need 4, and 10,495 LUTs. The worst path
  ran from the OUT operation's matrix id through the exponent register file, a subtraction and
  `kf_writeback` into the pass's output registers: 40 logic levels, 23 of them CARRY4
  (`fpga/out/first_w18_l4/`).
- **Changes (each re-verified):**
  1. **The writeback units read registers.** The pass now loads a staging entry into registers in one cycle
     (S_WB) and writes the rounded results the next. OUT loads its value and its precomputed shift the
     same way. Cost: one cycle per writeback pass and one per output word. `kf_program.cost_rtl` was updated,
     and the cart-pole step went from 303 to 325 cycles.
  2. **Address products as shifts and adds.** ⌊row / LANES⌋ · cols (a 3-bit × 4-bit product) was mapped onto
     DSP48s, 11 of them. `mul_small` writes it as three conditional adds: DSPs 15 → 4. The descriptor-fit
     check that uses it is now registered.
  3. **Rounding without comparators.** `kf_writeback` decided "round up" by comparing the dropped bits with
     one half, which needs two WACC-bit comparators. It now uses the round bit and the OR of the bits below it,
     which is the same function. Saturation after a right shift is now "bits W − 1 … WACC are not all
     equal" instead of two signed comparisons. The SymbiYosys proof against the independent specification
     passes again (k-induction), as do the 100,000 arithmetic vectors and the full regression.
- **Result:** WNS +0.082 ns at 8.0 ns. 9,911 LUTs, 5,837 FFs, 4 DSP48E1, 12 RAMB18 (the scratchpad's
  3 copies × 4 banks). After change 1 alone, WNS was −0.205 ns, and every remaining failing path went through
  the comparators of change 3.
- **Cost in time:** a cart-pole step is 325 cycles = 2.6 µs at 125 MHz, against a 10 ms sample period.

### N19. W = 22 does not need two DSP48E1 per MAC; the W decision's cost argument was overstated

- **Seen:** the Phase 6 sweep (`results/fpga.md`):

  | point | WNS at 8 ns | LUT | FF | DSP | RAMB18 | power | cart-pole step |
  | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
  | W = 18, 1 lane | +0.628 | 6,080 | 5,439 | 1 | 3 | 0.22 W | 514 cycles |
  | W = 18, 2 lanes | +0.440 | 7,516 | 5,461 | 2 | 6 | 0.25 W | 388 |
  | **W = 18, 4 lanes (built)** | **+0.082** | **9,911** | **5,837** | **4** | **12** | **0.30 W** | **325** |
  | W = 18, 8 lanes | −0.455 | 15,995 | 6,852 | 8 | 24 | 0.41 W | 325 |
  | W = 22, 4 lanes | +0.174 | 11,549 | 6,795 | 4 | 12 | 0.35 W | 333 |

- **Why:** design.md §3.1 and numerics.md §5 said W = 19–25 needs two 25 × 18 DSP48E1 per product. Vivado instead
  put the 22 × 18 part in one DSP48E1 and the rest (22 × 4) in LUTs. That is cheaper than a second DSP at this
  size.
- **Change:**
  - numerics.md §5 and architecture.md §0 now give the measured cost: +17 % LUTs, +16 % FFs, +0.05 W,
    the same DSPs, and 125 MHz met.
  - W = 18 remains the default (the reasoning is in numerics.md §5).
  - W = 22 is now a verified build option: the block test runs at W = 22 on all 12 systems, with and without
    stalls (24 runs), bit-exact and cycle-exact (`cost_rtl` counts W + G + 2 divider cycles).
- **Also seen:** 8 lanes miss 125 MHz (wider rotators and a 24-RAMB18 scratchpad) and, at 118 MHz, take longer
  per cart-pole step than 4 lanes. That supports LANES = 4 on a second axis.
- **Note:** Fmax in `results/fpga.md` is 1 / (period − WNS) from a run constrained at 8 ns, an estimate, not a
  separate run per clock.

## Phase 7 (v1.0 verification)

### N20. Every operation shape passed the first time; the random bench detects 20 of 25 mutants on its own

- **Why the bench was added:** the filter programs use only the shapes n × n, n × 1, 1 × n and 1 × 1 for one n
  per system, so most (rows, cols, inner) combinations of the GEMM never ran. Two of them matter for the
  hardware: a result with more rows than lanes and a column count that is not a multiple of anything, and a
  transposed operand that is also UPPER-stored (two index swaps on one read).
- **What it is:** `python/gen_core_random.py` packs every GEMM combination (r, c, k in 1..8, tb, addend or not,
  neg or not: 4,096; plus the 512 sym ones) into about 500 programs per lane count, with RECIP, IN and OUT between
  them. Operands are reused, so an operation often reads what the previous one wrote. The expected values come from
  the model's own `_gemm`, `_recip` and `output` on the decoded program. Two small changes made that possible:
  `uasm.encode_op` (the assembler's encoder, now shared; the 56 microcode images are byte-identical) and
  `kf_fixed.FixedFilter.chkdiag` (the diagonal check follows the CHKDIAG bit, not the name P).
- **Seen:** all 10 runs (4 lane counts × stalls on/off, and W = 22) passed at once: 3.1 M register reads,
  118,000 output words and 2,538 cycle counts (the no-stall runs), all exact. The programs reached every divergence cause (about 170
  with s ≤ 0, 150 with a negative diagonal, 15–20 with exponent overflow per lane count) and output saturation.
- **Checking the bench itself**, since a bench that has never failed proves little:
  1. One read in the file was changed: the bench failed at that read.
  2. `scripts/mutation_check.py --runs core_random_l4,core_random_l4:+stall=0 --label random`: the 25 kf_core
     mutants against this bench alone, after the unmutated control passes. It detects 20 of 25
     (`results/mutation_random.json`). The 5 it misses are all failure paths it never takes, since it generates only
     legal programs with complete inputs: early TLAST, starved inputs, a descriptor write while busy, a
     microcode-only rewrite and an inner-dimension mismatch. Those 5 are detected by the directed file (N16).
- **RTL changes:** none.

### N21. A missing vector file made the block tests report PASS

- **Seen:** a smoke run of the long-run bench was given a wrong file name (the system runs at 1 lane, not 4). The
  bench printed `[FAIL] cannot open`, then `RESULT: PASS` with 0 steps.
- **Why:** both benches called `$finish` after the message. Under Verilator's `--timing`, the `initial` block went on
  to the summary anyway, and the empty command list had no errors.
- **Consequence so far:** none. `run_regression.py` also rejects any log containing `[FAIL]`, and every
  regression record shows a nonzero step count. A script that only looked for `RESULT: PASS` would have been fooled.
- **Change:** both benches count the open failure as an error and skip the command loop, so they print `RESULT: FAIL`
  (checked with a missing file). The scripts no longer trust the verdict alone: `run_regression.py` fails any
  command-file run with 0 steps, and `run_long.py` requires exactly seeds × steps steps and as many state hashes.

### N22. Eight conditions of the program check were never tested, and the assembler skipped two of its own rules

- **Seen:** while looking for the plan's "Joseph-form sign" mutant, `scripts/program_mutation.py` (below) found one
  mutant of the filter program that the float check cannot see: the standard-form update with its sym bit
  cleared. In float64 it stays within 3e-13 of the long-double filter even over 3,000 steps, because the predict
  step still mirrors P every step. N1's divergence needed full storage everywhere. In hardware the change is
  illegal (rule 6: an UPPER matrix is written by sym operations only), and kf_core's `word_ok` does reject it.
- **But:**
  1. `uasm.assemble` did not check rule 6, and checked rule 8 (the bank depth) only by reporting the size, though
     microcode.md §4 says the assembler checks every rule.
  2. The directed file had no case for rule 6. Reading `word_ok` line by line turned up seven more untested
     conditions: ta = 1, an invalid operand-a descriptor, an addend of the wrong shape, dst = b (only dst = a was
     tested), RECIP of a non-scalar, IN into an UPPER matrix, and OUT of an unused id. No mutant removed any of them.
- **Changes:**
  - `uasm.assemble` raises on rule 6, and on rule 8 when given the build's depth. All 16 programs fit all 4 builds,
    and the 56 images are unchanged.
  - The directed file has the 8 cases (16 bad programs in all).
  - `scripts/mutation_check.py` has 8 more kf_core mutants, one per condition: 33 + 12 = 45.
  - The first version of the operand-validity case invalidated A, and its mutant survived. A is also operand b of
    A P Aᵀ, so the b-validity check rejected the program anyway. The case now invalidates B, which is only ever
    operand a.
- **The program mutants:** `scripts/program_mutation.py` makes 14 one-operation changes to the standard and Joseph
  programs: signs (innovation, standard update, L = I − k h, + k r kᵀ), transposes (A P Aᵀ, T Lᵀ), dropped terms
  (Q, B u, r, k r kᵀ, the old x), wrong operands (k = ph · s, kr = k · s) and the dropped mirror. It runs each in
  float64 against the long-double filter on every system and also assembles it. 13 are detected by the float check
  (worst relative difference 8e-4 to 3.6, against a 1e-9 bound), and the mirror mutant by the assembler.
  `kf_float.py`'s PyControls check now also runs the Joseph program against the long-double filter: within 3.3e-13.
- **Why it matters:** the block tests compare the RTL with the model running the *same* microcode, so they cannot
  catch a wrong program. A wrong program is caught by the float check, and an illegal one by the assembler and the RTL.
  Each of those layers now has its own mutants.

### N23. 1,008,000 filter steps, the whole state compared after every one, with no mismatches

- **What:** `scripts/run_long.py`. 12 systems × 10 seeds × 8,400 steps, each system at one of the 4 lane counts in
  turn, random stream stalls. After every step the bench compares the output words, SAT_COUNT and DIVERGED, and an
  FNV-1a hash of every stored word: each valid descriptor's exponent and elements, read through the host port. Each
  seed ends with a word-by-word read-back and a STEP_COUNT check.
- **Result:** 12/12 files pass. 1,008,000 steps, 1,008,000 state hashes and 4.37 M output words matched, and no seed
  diverged (`results/long_runs.json`). Generating the files took 53 s; simulating them took about 5 minutes on
  12 cores (315 s for the slowest file, n = 8 at 4 lanes).
- **Checking the check:** one hash in a file was changed. The bench failed at that step.
- **Why a hash and not reads:** the normal files read every word after every step, hundreds of command lines per step.
  That would have made about 200 M lines here; the hash makes it 5 lines per step plus the inputs and outputs. A
  difference in one word always changes the hash: each word-wise FNV-1a step, h → (h ⊕ w) · prime mod 2^32, is a
  bijection in w and in h, since the prime is odd. Several differing words collide with probability about 2^-32. A
  wrong state word also changes every later step, so a missed mismatch would need a collision at every step that
  followed.
