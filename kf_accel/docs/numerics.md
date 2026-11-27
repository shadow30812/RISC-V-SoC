# kf_accel numerics study (Phase 1 result)

Status: **done.** 11 systems plus 1 probe, 100 seeds × 10,000 steps each, 34 fixed-point configurations
against a float64 reference on the same noise. About 11.6 core-hours.

## 0. Result in one paragraph

**No configuration meets the pre-registered rule of design.md §3.3, and the float64 filter does not meet it
either.** float64 has the seed-averaged NEES inside its 95 % bounds for 94.6–95.9 % of the steps, below the
rule's 95 % on 8 of the 11 systems (finding N11). §3.3 then asks for the closest configuration. That is
**W = 18, block floating point, round half-even, standard update form, P stored as its upper triangle**
(`W18_bfp_even_standard_upper`). On every system and every seed it has 0 divergences and an RMSE increase
over float64 of at most 0.038 %. Its NEES test result is within 9 steps of 9,900 of float64's own on the
worst system. One standard error of that fraction is 22 steps. The engine is built with these parameters
and **LANES = 4** (§6).

The second-best choice is W = 22 with the same scaling and form, which matches float64's NEES fraction
exactly. This document first said that costs 2 DSP48E1 per MAC. The FPGA build showed 1 DSP plus LUTs, so
+17 % LUTs instead (findings N19). §5 explains why W = 18 is still the default and what the host gives up.

## 1. What was run

| Item | Value | Where |
| --- | --- | --- |
| Systems | 11 for the rule (table below) + `rand_n6_nonnormal` as a probe | `python/kf_systems.py` |
| Seeds × steps | 100 × 10,000; the first 100 steps (1 %) are excluded from RMSE and NEES | `python/numerics_study.py` |
| Reference | float64 sequential filter, same program, same noise | `python/kf_float.py`, checked against PyControls (`results/pycontrols_check.json`) |
| Fixed point | bit-exact model of the planned datapath | `python/kf_fixed.py` (the RTL primitives match it bit for bit, Phase 3) |
| Grid | W ∈ {16, 18, 20, 22, 24, 25, 32} × {static, BFP} × {standard, Joseph}, all half-even and upper; at W = 18 BFP also truncation, and symmetry "none" and "symmetrize" | `grid()` |
| Rule | design.md §3.3: ΔRMSE ≤ 1 % (every state), NEES inside its 95 % bounds on ≥ 95 % of steps, 0 divergences; on every system and seed | `passes()` |
| Divergence | the stored P has an eigenvalue ≤ 0, or a NaN, or the BFP exponent overflows | `Metrics.update` |

| System | n, m, p | What it tests |
| --- | --- | --- |
| cartpole | 4, 2, 1 | PyControls' cart-pole in LQR closed loop; one unstable open-loop pole |
| pwm_dac | 1, 1, 1 | PyControls' PWM-DAC / battery model |
| rand_n2/n3/n4/n6/n8_nominal | n, ⌈n/2⌉, 1–2 | random stable systems, every size the engine supports |
| rand_n4_q_small | 4, 2, 2 | process noise ≈ 4e-6: a tiny steady-state P |
| rand_n4_q_large | 4, 2, 2 | process noise ≈ 5, sensor noise ≈ 1e-3: P with condition number ≈ 5.6e4 |
| rand_n4_light | 4, 2, 2 | lightly damped poles |
| rand_n6_ill_p0 | 6, 3, 2 | a badly scaled initial covariance |
| rand_n6_nonnormal (probe) | 6, 3, 2 | strongly non-normal A (N3); reported, not part of the rule |

Run times per system: 17 minutes (n = 3) to 4.3 hours (n = 8). The grid was cut before any summary (N7). W = 32
needed exact two-limb accumulators to finish in reasonable time (N10).

## 2. The float64 baseline fails the NEES rule

| System | NEES inside (float64) | NEES mean (expect n) |
| --- | ---: | ---: |
| cartpole | 0.9594 | 3.993 |
| pwm_dac | 0.9470 | 0.996 |
| rand_n2_nominal | 0.9474 | 1.997 |
| rand_n3_nominal | 0.9499 | 2.996 |
| rand_n4_nominal | 0.9493 | 3.994 |
| rand_n6_nominal | 0.9531 | 5.994 |
| rand_n8_nominal | 0.9508 | 7.988 |
| rand_n4_q_small | 0.9497 | 4.013 |
| rand_n4_q_large | 0.9475 | 4.000 |
| rand_n4_light | 0.9458 | 4.002 |
| rand_n6_ill_p0 | 0.9490 | 6.004 |

The NEES means equal n to within 0.3 %, so float64 is a consistent filter. The fractions average 0.9498, which
is what a consistent filter gives: the expected fraction inside 95 % bounds is 95 %, so a rule of "at least 95 %"
fails a correct filter on about half the systems. N6 predicted this from the smoke run, and the rule was kept unchanged
(design.md §3.3: "not relaxed after the fact"). `results/numerics.json` therefore reports `"chosen": null`.

**What "closest" means here** (defined after the result, N11): the same rule, but on each system the NEES floor is
float64's own fraction when that is below 95 %, minus one binomial standard error, √(0.95 · 0.05 / 9,900) = 0.22 points.
In words: as accurate as float64 within 1 %, never diverging, and failing the NEES test no more often than float64
does, within the test's own noise.

## 3. Accuracy against W

![W-versus-accuracy curve](img/numerics_w.png)

*Figure 1 (`python/numerics_plot.py`). Top: the worst RMSE increase over float64 across the 11 systems. Bottom: the
worst NEES deficit against the floor of §2, in steps per 10,000. A configuration with any divergence is drawn at the
top edge. The green band is the built configuration.*

| W | scaling | form | worst ΔRMSE (%) | divergences (runs of 1,100) | worst NEES deficit (steps / 9,900) |
| ---: | --- | --- | ---: | ---: | ---: |
| 16 | BFP | standard / Joseph | – | 100 / 100 | – |
| 16 | static | standard / Joseph | – | 300 / 300 | – |
| **18** | **BFP** | **standard** | **0.0382** | **0** | **9** |
| 18 | BFP | Joseph | 0.0377 | 0 | 44 |
| 18 | static | standard / Joseph | – | 100 / 100 | – |
| 20 | BFP | standard / Joseph | 0.0116 / 0.0115 | 0 | 40 / 254 |
| 20 | static | standard / Joseph | – | 100 / 100 | – |
| 22 | BFP | standard / Joseph | 0.0011 | 0 | 0 / 0 |
| 22 | static | standard / Joseph | 0.234 | 0 | 893 / 893 |
| 24 | BFP | standard / Joseph | 0.0003 | 0 | 2 / 2 |
| 24 | static | standard / Joseph | 0.0098 / 0.0103 | 0 | 386 / 386 |
| 25 | BFP | standard / Joseph | 0.0001 | 0 | 0 / 0 |
| 25 | static | standard / Joseph | 0.0008 / 0.0002 | 0 | 95 / 1 |
| 32 | both | both | 0.0000 | 0 | 0–3 |

The knee is at W = 18 for BFP and W = 22–25 for static scaling. Below it, BFP diverges on one system (W = 16, §4.2)
and static on one to three. Above it, the RMSE falls by about 4× per two bits, as rounding noise should.

## 4. Why each alternative lost

### 4.1 Static formats fail on a small-noise system until W = 22, and on NEES until W = 25

Every static divergence at W ≤ 20 is on `rand_n4_q_small`. A static format is fixed per matrix from the float run's
largest value (`kf_fixed.profile`). P starts at P₀ = I, so its format must hold 1.0. At W = 18 that puts the LSB at
2⁻¹⁵ = 3.1e-5. The process noise Q is about 3.7e-6, a tenth of an LSB, so it rounds to zero. Without Q, P shrinks
until it is no longer positive definite. All 100 seeds diverge, the first at step 11. W = 22 makes Q about 2 LSB, which is
enough for RMSE, but P's resolution still costs 893 NEES steps. BFP avoids the problem by moving P's exponent down
as P shrinks. *Cost of BFP:* a staging buffer and a second writeback pass per operation (architecture.md §3.3),
15 % more cycles at 4 lanes for the cart-pole (209 against 181) and 21 % for n = 8 (768 against 636), in the cost model.

### 4.2 BFP at W = 16 diverges on the high-Q system

On `rand_n4_q_large`, P's eigenvalues span 2.2e-4 to 12 (condition number ≈ 2¹⁶). One shared exponent sized for
the largest element puts the LSB at 4.9e-4 at W = 16, above the smallest eigenvalue. At step 3 the stored P has an
eigenvalue of −4.7e-5, and the study counts that as a divergence on all 100 seeds (N12). The same width gives
`rand_n4_q_small` a 2.9 % RMSE increase.

### 4.3 Truncation costs 11 % RMSE

At W = 18 BFP, truncating instead of rounding half-even gives an 11.3 % RMSE increase on `rand_n4_q_small` and a
2,137-step NEES deficit. Truncation always rounds toward −∞, so the error has a mean, and the filter integrates it.
Half-even costs one adder and a sticky bit per lane (already built and proved in Phase 3, `rtl/kf_arith.sv`).

### 4.4 Symmetry: upper storage is free and as good as symmetrizing

| W = 18 BFP half-even | standard | Joseph |
| --- | --- | --- |
| none (P stored in full) | 100 divergences (cart-pole, from step 207) | NEES deficit 114 |
| symmetrize every update | ΔRMSE 0.0385 %, deficit 9 | deficit 80 |
| upper triangle, reflected reads | ΔRMSE 0.0382 %, deficit 9 | deficit 44 |

The standard form needs a symmetric P (N1: the program reuses (P hᵀ)ᵀ for h P). Upper storage enforces symmetry
by construction, has the same accuracy as symmetrizing, and costs nothing: no extra pass, and in the skewed
scratchpad the reflected read hits a different bank anyway (architecture.md §4.4).

### 4.5 The Joseph form adds rounding and no accuracy

The Joseph update (I − k h) P (I − k h)ᵀ + k r kᵀ keeps P positive definite under a *wrong* gain. Here the gain is
right to 1e-6, and the form's three rounded products add error along P's thinnest direction (N12). It is worse than the standard
form on NEES at every W ≤ 20, never better on RMSE, and costs 12 operations per measurement instead of 8 (55
instead of 39 microcode words for n = 8, m = 4). It also saturates `L = I − k h` on almost every step when k h is
tiny, a 1-LSB effect explained in N13.

## 5. W = 18 or W = 22?

`closest_by_tolerance` in `results/numerics.json` shows how the answer depends on the NEES tolerance:

| Tolerance (points of fraction) | 0 | 0.05 | 0.1 | 0.22 (1 SE) | 0.44 | 0.5 | 1.0 |
| --- | --- | --- | --- | --- | --- | --- | --- |
| Closest | W22 BFP std | W22 BFP std | W18 BFP std | W18 BFP std | W18 BFP std | W18 BFP std | W18 BFP std |

So the whole decision rests on 9 steps of 9,900 on `rand_n4_q_large`. Those 9 steps are a real effect, not chance:
`python/numerics_pcheck.py` measures the fixed-point P against float64's, whitened so that an exact P gives 1.0.

| rand_n4_q_large | W = 18 | W = 20 | W = 22 |
| --- | --- | --- | --- |
| standard | 0.953 … 1.039 | 0.949 … 1.005 | 0.991 … 1.003 |
| Joseph | 0.872 … 1.149 | 0.867 … 1.028 | 0.993 … 1.006 |

At W = 18 the built engine's P is right to about ±5 % along its thinnest direction on this system and much better on the
others. The state estimate and the gain are unaffected (ΔRMSE 0.0000 %, gain error 2e-6). The non-monotonic NEES
between W = 18 and W = 20 is a cancellation of the over- and under-estimated directions, not better accuracy at 18.

**Decision: W = 18.**
- *Reason:* the state estimate is what a controller uses, and it matches float64 to 0.04 % everywhere. The
  covariance error is bounded, measured, and confined to an extreme system. W = 18 fits one DSP48E1 multiplier
  (25 × 18) per MAC.
- *Alternative:* W = 22. This section first claimed it needs 2 DSP48E1 per MAC. The Phase 6 build (findings N19)
  shows Vivado uses one DSP48E1 per MAC plus LUTs for the rest of the 22 × 22 product. At 4 lanes the cost is 11,549
  against 9,911 LUTs (+17 %), 6,795 against 5,837 FFs (+16 %) and 0.35 against 0.30 W, with the same 4 DSPs and
  12 RAMB18. It meets 125 MHz too (+0.174 ns), and a cart-pole step is 333 cycles instead of 325.
- *Why W = 18 stays the default after that correction:* the corrected cost is small, but the gain is confined to
  P's thinnest directions on one extreme system. W = 22 passes the same block test at every system
  (`run_regression.py`, 24 runs), so it is a verified build option, not a hypothetical one.
- *What the host gives up:* P's smallest eigenvalue is held to about 2^(W−1) / cond(P) LSB, which is 2.4 LSB on
  `rand_n4_q_large` at W = 18. A host that gates measurements on P should allow ±5 % in P's thinnest directions on
  such systems, or use a W = 22 build.
  The RTL keeps W as a parameter, and Phase 6 builds W = 22 for the FPGA comparison.

## 6. LANES

The cost model (`kf_program.cost`, W = 18, BFP, standard, reciprocal W + 4 cycles), from `results/numerics.json` "lanes":

| n, m, p | LANES = 1 | 2 | 4 | 8 |
| --- | ---: | ---: | ---: | ---: |
| 4, 2, 1 (cart-pole) | 416 | 278 | **209** | 201 |
| 2, 1, 1 | 121 | 96 | **93** | 93 |
| 8, 4, 2 | 2,112 | 1,216 | **768** | 544 |
| MAC utilization at n = 4 | 50 % | 37 % | 25 % | 13 % |

**Decision: LANES = 4** (4 DSP48E1 at W = 18).
- *Reason:* for the n = 4 systems the engine is aimed at, 4 lanes halve the step time and 8 lanes add only 4 %:
  a row block of 4 already covers the whole matrix, so the extra lanes are masked. The fixed costs per operation
  (pipeline fill, writeback pass, reciprocal) dominate beyond that.
- *Alternative:* LANES = 8, which is 29 % faster at n = 8 for twice the DSPs, rotator width and staging.
  The RTL keeps LANES as a parameter and Phase 6 sweeps it.
- *Cost:* the scratchpad needs 170 words per bank for the largest program (uasm.py), i.e. LUT RAM.
- *As built (Phase 4, findings N14):* the RTL takes 514 / 388 / 325 / 325 cycles per cart-pole step at
  1 / 2 / 4 / 8 lanes, and 957 against 753 at n = 8 with 4 or 8 lanes (findings N14, N18). The estimate above left out
  per-operation fetch, drain and stream cycles. The choice is unchanged.

## 7. Probe system and side observations

- `rand_n6_nonnormal` (not in the rule): BFP passes from W = 16 (ΔRMSE 0.094 %). Static diverges up to W = 18; from W = 20 it
  stops diverging but loses NEES (0.9165 at W = 20). The built configuration gives ΔRMSE 0.018 % and a NEES fraction of 0.9485, against float64's 0.9488.
- Saturations at the built configuration: at most 2.6e-5 per step and seed, with no effect on any metric.
- Gain error against the steady-state Riccati gain: at most 3.8e-4 (cart-pole) at the built configuration,
  against ≤ 2e-14 in float64.

## 8. Reproduce

```bash
cd kf_accel/python
python3 numerics_study.py run --jobs 2        # about 6 hours on 2 cores; resumes if interrupted
python3 numerics_study.py summarize           # results/numerics.json: chosen, closest, table, lanes
python3 numerics_plot.py                      # docs/img/numerics_w.png
python3 numerics_pcheck.py                    # results/numerics_pcheck.json (about 5 minutes)
```

With more cores, `--jobs` up to the number of systems helps; each system is single-threaded.
