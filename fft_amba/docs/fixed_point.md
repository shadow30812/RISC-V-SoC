# Fixed-point design

All measured figures referenced here are generated into [results.md](results.md)
by `scripts/generate_results.py` from the JSON files under `results/`.

## 1. Formats

| Quantity | Format |
| --- | --- |
| input component | signed W_IN = 16 bits, Q1.15 (−1 ≤ v < 1), −32768 legal |
| stage-0 input | W_IN + 1 bits: one guard bit (sign extension) |
| twiddle component | signed TW_W bits, Q1.(TW_W−1); +1.0 saturates to 1 − 2^−(TW_W−1); −1.0 exact |
| core output | W_INT bits, value X / 2^n_scaled, n_scaled = W_IN + 1 + L − W_INT |
| port output | OUT_W = 16 bits, value X / 2^(n_scaled + s) |

Every width is explicit in the RTL: `complex_add` grows by one bit,
`complex_mult` keeps the exact (A_W + B_W + 1)-bit sums, `fxp_round` keeps one
extra MSB for the rounding carry, `fxp_narrow`/`fxp_sat` remove MSBs explicitly.
No result depends on implicit SystemVerilog extension or truncation.

## 2. Why one guard bit makes the core overflow-free

Let B be half the representable range of a stage's input width w
(|component| < 2B). Q1.15 input parts lie in a *square*; its corner has
magnitude √2·(range/2). Extending the input by one bit puts every sample inside a
**disk** |z| < √2·B_in < 2·B_in = B_0 — the guard bit buys a factor √2 of margin.

* Unscaled stage: |A ± B| < 2·B_s and |(A − B)W| ≤ 2·B_s·|W_q|. The output width
  w + 1 doubles the range, so the disk bound is preserved: B_(s+1) = 2·B_s.
* Scaled stage: (A ± B)/2 keeps |·| < B_s at the same width.
* A rotation can move all the magnitude into one component, which is why a disk
  (not a square) bound is needed: |Re(zW)| ≤ |z|·|W| < B·(1 + ε).
* Twiddle magnitudes |W_q| ≤ 1 + ε (ε < 2^−15 at TW_W = 16, see
  `results/twiddle_report.json`) and rounding (≤ 1 LSB per stage) are absorbed by
  the √2 margin with room to spare.

Therefore no stage can overflow for **any** Q1.15 input; the RTL drops the extra
MSBs after rounding with `fxp_narrow`, whose overflow flag is asserted never to
fire (`fft_stage_sva`), and the `near_overflow` vectors (every sample a full-scale
corner aligned with W^(−nk0), so |X[k0]| approaches N·√2) exercise the bound at
every size and width.

Without the guard bit (fixed width 16, divide by 2 per stage) the same random
full-scale input overflows: the precision sweep measures the SNR collapse for
wrap-around and saturation (results.md, "no guard bit").

## 3. Rounding and saturation policies

Implemented in RTL (`fixed_point_pkg`, parameter ROUND_MODE) and in the Python
model (`python/fixed_point.py`, written from the definitions):

| Code | Policy | Definition |
| --- | --- | --- |
| 0 | truncate | floor(x / 2^s) |
| 1 | round half up | floor(x / 2^s + 1/2) |
| 2 | round half even (default) | nearest; ties to even |
| 3 | round half away | nearest; ties away from zero |

RTL form: floor((x + bias) / 2^s) with bias 0, 2^(s−1), 2^(s−1) − 1 + x[s], or
2^(s−1) − sign(x). `tb_fxp` compares all four exhaustively (8-bit input, every
shift) against a real-arithmetic reference.

Why half-even: dropping one bit (the divide-by-2 in scaled stages) produces an
exact tie half the time; half-up adds +¼ LSB bias per such step, which
accumulates in bin 0 and costs SNR. The sweep quantifies the difference at every
width (results.md and `docs/img/precision_rounding.png`).

Overflow policy: internal — none needed (section 2); port — saturation, never
wrap-around. The model also supports wrap/saturate for internal values (used only
for the no-guard-bit study).

## 4. Word-length schedule: Option A vs Option B vs grow-then-scale

| | Option A — fixed width | Option B — bit growth | Grow-then-scale (implemented) |
| --- | --- | --- | --- |
| RTL | SCHEDULE = 1, W_INT = W_IN + 1 … | SCHEDULE = 0, W_INT = W_IN + 1 + L | SCHEDULE = 0, any W_INT |
| per stage | input << F, every stage ÷2 | every stage +1 bit | +1 bit until W_INT, then ÷2 |
| output | X / 2^(L−F) | X | X / 2^n_scaled |

The two RTL schedules give the **same output scaling** for the same W_INT, so
everything downstream is shared and the comparison is fair. Results
(`scripts/precision_sweep.py`, N = 64, 256, 1024; TW_W 12–18; all four
roundings; random full-scale and single-tone inputs; core SNR against numpy's
FFT) are in results.md and `docs/img/precision_snr_vs_wint.png`.

**Design-point rule** (fixed before looking at the RTL): at N = 256, TW_W = 16,
half-even, grow-first, take the smallest W_INT whose random-input core SNR is
within 3 dB of pure bit growth. The sweep selects **W_INT = 22**. Consequences:
S_MAX = 6; the largest multiplier operand is 23 bits, so every real product is one
DSP48E1 (25 × 18); Option A at the same width is marginally better numerically but
costs more memory and LUTs (all early stages at full width — results.md).

## 5. Twiddle factors

`python/generate_twiddles.py` computes W_1024^k = cos(2πk/1024) − j·sin(2πk/1024),
k < 512, quantises with round-half-up and saturation of +1.0, and emits
`rtl/fft_twiddle_pkg.sv` (one case-statement ROM function per supported width,
8 … 20 bits). A stage with span 2D reads W_1024^(n·1024/2D); `twiddle_rom.sv`
registers the word (synchronous read, BRAM-mappable). The generator checks that
no value lies within 10^−6 LSB of a rounding tie (so float64 rounding is
unambiguous) and writes quantisation statistics to `results/twiddle_report.json`.
`make -C sim twiddles` verifies the committed package is current.

Storage: the per-stage tables hold N/2 + N/4 + … + 2 = N − 2 words (the last stage
has none). A quarter-wave table with index folding would cut the largest table
by about 4×; it is not used because the delay lines dominate memory (results.md).

## 6. Output scaler

```latex
y = \mathrm{sat}_{16}\big(\mathrm{round}(x \gg s)\big), \qquad 0 \le s \le S_{max} = W_{INT} - 16
```

`OUT_SHIFT` is per frame (sampled with the first beat). PEAK_EXP gives the
largest magnitude-bit count b of the frame before shifting (b bits fit a signed
(b+1)-bit word), so `s = clamp(PEAK_EXP − 15, 0, S_MAX)` avoids saturation of the
next frame of similar level. `scripts/scaler_study.py` sweeps input amplitude for
every fixed s, for this auto rule, for the always-safe baseline s = S_MAX, and for
the full-width core output (upper bound), for a tone and for white noise, and
reports the dynamic range at 40 and 60 dB SNR targets (results.md,
`docs/img/scaler_snr.png`).

## 7. Analytical noise model vs measurement

`scripts/theory_vs_measured.py` predicts core SNR for white input from first
principles (exact rounding-error variance for k dropped bits under half-even,
error-energy gain 2 per remaining stage, twiddle-coefficient error proportional to
the difference energy) and compares with the bit-accurate model at
N = 64 … 1024 and W_INT = 17, 20, 22. Option A (W_INT = 17) loses about 3 dB per
doubling of N, as the textbook fixed-point FFT analysis predicts for per-stage
scaling; the gap between model and measurement is reported in results.md.

## 8. Error metrics used everywhere

`python/analyze_error.py`: e = y·2^(n_scaled+s) − X (input-LSB units); maximum,
mean and RMS |e|; SNR = Σ|X|² / Σ|e|²; maximum relative error over bins with
|X| ≥ 1 LSB; for coherent tones SFDR, SINAD and ENOB = (SINAD − 1.76)/6.02 on the
output spectrum, plus processor-only SINAD against the float FFT of the same
quantised input. Bit-exact equality is required between RTL and the fixed-point
model (the numerical architecture is identical); against the float FFT the error
is characterised, not bounded by a pass/fail tolerance, except the Python
self-test (> 60 dB SNR on random input for every configuration).
