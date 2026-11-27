#!/usr/bin/env python3
"""Measured core SNR vs an analytical fixed-point noise model (Phase 9).

Model (white, independent errors; derivation in docs/fixed_point.md):
  * Stage s output LSB, expressed in X units (X = unnormalised DFT in input
    LSBs), is 2^c_s, where c_s = number of divide-by-2 stages up to s.
  * Each rounding point that drops k bits with half-even rounding adds an
    error of variance v_k per real component, v_k computed exactly for
    uniformly distributed dropped bits (k = 1: 1/8; large k: 1/12).
    Sums and n = 0 differences drop SCALE bits, the other differences drop
    TW-1+SCALE bits.
  * An error injected after stage s is propagated (linearly, no scaling in
    X units) through L-1-s butterfly stages, each doubling error energy.
  * Twiddle quantisation: a difference d multiplied by W+delta carries an
    error d*delta; E|d|^2 = 2 * P0 * 2^s for white input of power P0, and
    E|delta|^2 is the mean squared coefficient error of that stage's table.
  * Signal energy (Parseval): sum |X|^2 = N^2 * P0.
Measured: the bit-accurate model (identical to the RTL in every regression)
on uniform random full-scale complex frames.  Outputs
results/theory_vs_measured.json and docs/img/theory_vs_measured.png.
"""
from __future__ import annotations

import json
import math
import pathlib
import sys

import numpy as np

ROOT = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "python"))

from fft_reference import FFTConfig, fft_fixed_core, fft_float  # noqa: E402
from generate_twiddles import stage_twiddles  # noqa: E402


def v_round(k: int) -> float:
    """Exact variance (in output LSB^2) of half-even rounding that drops k
    uniformly distributed bits."""
    if k == 0:
        return 0.0
    d = 1 << k
    errs = []
    for kept_lsb in (0, 1):
        for r in range(d):
            f = r / d
            if f > 0.5 or (f == 0.5 and kept_lsb == 1):
                errs.append(1 - f)
            else:
                errs.append(-f)
    e = np.array(errs)
    return float(np.mean(e ** 2) - np.mean(e) ** 2 + np.mean(e) ** 2)


def predict(cfg: FFTConfig, p0: float) -> float:
    L, N = cfg.log2n, cfg.n
    scales = cfg.stage_scale()
    c = 0
    e_tot = 0.0
    for s in range(L):
        c += scales[s]
        D = N >> (s + 1)
        lsb2 = 4.0 ** c                       # (stage LSB in X units)^2
        gain = 2.0 ** (L - 1 - s)
        n_sum = N / 2
        n_d0 = N / 2 / D                       # differences with n = 0
        n_dw = N / 2 - n_d0
        v_sc = 2 * v_round(scales[s])          # two components
        v_tw = 2 * v_round(cfg.tw_width - 1 + scales[s])
        e_round = (n_sum + n_d0) * v_sc + n_dw * v_tw
        # twiddle coefficient error
        wr, wi = stage_twiddles(L - s, cfg.tw_width)
        n = np.arange(D)
        w = np.exp(-2j * np.pi * n / (2 * D))
        wq = (wr + 1j * wi) / float(1 << (cfg.tw_width - 1))
        dlt = float(np.mean(np.abs(wq[1:] - w[1:]) ** 2)) if D > 1 else 0.0
        e_coef = n_dw * 2 * p0 * (2.0 ** s) * dlt
        e_tot += (e_round * lsb2 + e_coef) * gain
    return 10 * math.log10(N * N * p0 / e_tot)


def measure(cfg: FFTConfig, rng, frames: int) -> float:
    sp = ep = 0.0
    for _ in range(frames):
        re = rng.integers(-32768, 32768, cfg.n); im = rng.integers(-32768, 32768, cfg.n)
        X = fft_float(re, im)
        yr, yi = fft_fixed_core(re, im, cfg)
        sp += float(np.sum(np.abs(X) ** 2))
        ep += float(np.sum(np.abs((yr + 1j * yi) * (1 << cfg.n_scaled) - X) ** 2))
    return 10 * math.log10(sp / ep)


def main() -> int:
    rng = np.random.default_rng(11)
    p0 = 2 * (65536.0 ** 2 - 1) / 12.0       # uniform integers in [-32768, 32767]
    rows = []
    for w_int in (17, 20, 22):
        for log2n in range(6, 11):
            cfg = FFTConfig(log2n=log2n, w_int=w_int)
            m = measure(cfg, rng, 16 if log2n <= 8 else 6)
            p = predict(cfg, p0)
            rows.append({"w_int": w_int, "n": cfg.n, "measured_snr_db": m,
                         "predicted_snr_db": p, "gap_db": m - p})
            print(f"W_INT={w_int} N={cfg.n}: measured {m:.2f} dB, predicted {p:.2f} dB")
    (ROOT / "results" / "theory_vs_measured.json").write_text(json.dumps(rows, indent=1) + "\n")
    import matplotlib
    matplotlib.use("Agg")
    import matplotlib.pyplot as plt
    fig, ax = plt.subplots(figsize=(6.5, 4))
    for w_int, c in zip((17, 20, 22), ("C0", "C1", "C2")):
        q = [r for r in rows if r["w_int"] == w_int]
        ax.plot([r["n"] for r in q], [r["measured_snr_db"] for r in q], "o-", color=c,
                label=f"measured, W_INT={w_int}")
        ax.plot([r["n"] for r in q], [r["predicted_snr_db"] for r in q], "x--", color=c,
                label=f"model, W_INT={w_int}")
    ax.set_xscale("log", base=2); ax.set_xlabel("N"); ax.set_ylabel("core SNR (dB)")
    ax.set_title("Random full-scale input: measured vs analytical noise model")
    ax.grid(alpha=.3); ax.legend(fontsize=7); fig.tight_layout()
    (ROOT / "docs" / "img").mkdir(parents=True, exist_ok=True)
    fig.savefig(ROOT / "docs" / "img" / "theory_vs_measured.png", dpi=120)
    return 0


if __name__ == "__main__":
    sys.exit(main())
