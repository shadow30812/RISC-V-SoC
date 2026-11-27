#!/usr/bin/env python3
"""Output-scaler study (Phase 9).

Uses the bit-accurate model (which the RTL matches bit-for-bit in every
regression run) at the default design point (N = 256, W_INT = 22, TW = 16,
half-even).  For two signal classes -- a single complex tone (energy in one
bin) and white complex noise (energy spread over all bins) -- the input
amplitude is swept from full scale down to -110 dBFS.  For every amplitude
the SNR of the 16-bit port output (against the float FFT) is measured for:

  * every fixed OUT_SHIFT s = 0 .. S_MAX
  * the firmware auto-scaling rule: frame k uses the shift chosen from frame
    k-1's PEAK_EXP:  s = clamp(PEAK_EXP - (OUT_W - 1) + MARGIN, 0, S_MAX)
    (here frames are stationary, so the rule converges after one frame;
    the first frame uses S_MAX)
  * the baseline "fixed truncation": s = S_MAX always (never saturates)
  * the upper bound: the full W_INT-bit core output (no 16-bit port)

Dynamic range = span of input amplitudes (dB) over which SNR >= TARGET.
Outputs results/scaler_study.json and docs/img/scaler_*.png.
"""
from __future__ import annotations

import json
import math
import pathlib
import sys

import numpy as np

ROOT = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "python"))

from fft_reference import FFTConfig, fft_fixed_core, fft_float, output_scaler  # noqa: E402

TARGET_DB = (40.0, 60.0)
MARGIN = 0
FRAMES = 4


def make(kind, n, amp_db, rng):
    a = 10 ** (amp_db / 20.0)
    t = np.arange(n)
    if kind == "tone":
        z = a * np.exp(1j * (2 * np.pi * 37 * t / n + 0.3))
    else:
        z = a * (rng.uniform(-1, 1, n) + 1j * rng.uniform(-1, 1, n))
    re = np.clip(np.floor(z.real * 32768 + 0.5), -32768, 32767).astype(np.int64)
    im = np.clip(np.floor(z.imag * 32768 + 0.5), -32768, 32767).astype(np.int64)
    return re, im


def snr_db(y, X):
    e = y - X
    pe = float(np.sum(np.abs(e) ** 2)); ps = float(np.sum(np.abs(X) ** 2))
    if ps == 0:
        return float("nan")
    return 10 * math.log10(ps / pe) if pe > 0 else 200.0


def rule(peak, cfg):
    return int(min(max(peak - (cfg.out_width - 1) + MARGIN, 0), cfg.s_max))


def dyn_range(amps, snrs, target):
    ok = [a for a, s in zip(amps, snrs) if s >= target]
    return (max(ok) - min(ok)) if ok else 0.0


def main() -> int:
    cfg = FFTConfig(log2n=8, w_int=22)
    rng = np.random.default_rng(7)
    amps = list(np.arange(0.0, -112.0, -2.0))
    out = {"config": {"n": cfg.n, "w_int": cfg.w_int, "tw": cfg.tw_width, "s_max": cfg.s_max,
                      "round": cfg.round_mode, "margin": MARGIN}, "classes": {}}
    for kind in ("tone", "noise"):
        rows = []
        for adb in amps:
            sig_p = {s: [0.0, 0.0] for s in range(cfg.s_max + 1)}
            auto = [0.0, 0.0]; full = [0.0, 0.0]; sats = {s: 0 for s in range(cfg.s_max + 1)}
            auto_shift = []
            s_prev = cfg.s_max
            for f in range(FRAMES):
                re, im = make(kind, cfg.n, adb, rng)
                X = fft_float(re, im)
                cr, ci = fft_fixed_core(re, im, cfg)
                full[0] += float(np.sum(np.abs(X) ** 2))
                full[1] += float(np.sum(np.abs((cr + 1j * ci) * (1 << cfg.n_scaled) - X) ** 2))
                peak = None
                for s in range(cfg.s_max + 1):
                    r = output_scaler(cr, ci, s, cfg)
                    y = (r.re + 1j * r.im) * float(1 << (cfg.n_scaled + s))
                    sig_p[s][0] += float(np.sum(np.abs(X) ** 2))
                    sig_p[s][1] += float(np.sum(np.abs(y - X) ** 2))
                    sats[s] += r.sat_count
                    peak = r.peak_exp
                # auto rule: this frame used s_prev (chosen from the previous frame)
                r = output_scaler(cr, ci, s_prev, cfg)
                y = (r.re + 1j * r.im) * float(1 << (cfg.n_scaled + s_prev))
                if f > 0:                       # frame 0 is the bootstrap frame
                    auto[0] += float(np.sum(np.abs(X) ** 2))
                    auto[1] += float(np.sum(np.abs(y - X) ** 2))
                auto_shift.append(s_prev)
                s_prev = rule(peak, cfg)
            def db(p):
                if p[0] == 0:
                    return float("nan")
                return 10 * math.log10(p[0] / p[1]) if p[1] > 0 else 200.0
            rows.append({"amp_dbfs": float(adb),
                         "snr_fixed": {s: db(sig_p[s]) for s in range(cfg.s_max + 1)},
                         "sat_rate_fixed": {s: sats[s] / (2.0 * cfg.n * FRAMES) for s in range(cfg.s_max + 1)},
                         "snr_auto": db(auto), "auto_shift": auto_shift[-1],
                         "snr_full_width": db(full)})
        a = [r["amp_dbfs"] for r in rows]
        summ = {}
        for tgt in TARGET_DB:
            summ[f"dr_{int(tgt)}db"] = {
                "auto": dyn_range(a, [r["snr_auto"] for r in rows], tgt),
                "best_fixed": max(dyn_range(a, [r["snr_fixed"][s] for r in rows], tgt)
                                  for s in range(cfg.s_max + 1)),
                "best_fixed_shift": max(range(cfg.s_max + 1), key=lambda s: dyn_range(
                    a, [r["snr_fixed"][s] for r in rows], tgt)),
                "baseline_s_max": dyn_range(a, [r["snr_fixed"][cfg.s_max] for r in rows], tgt),
                "full_width": dyn_range(a, [r["snr_full_width"] for r in rows], tgt)}
        out["classes"][kind] = {"rows": rows, "summary": summ}
        print(kind, json.dumps(summ))
    (ROOT / "results" / "scaler_study.json").write_text(json.dumps(out, indent=1) + "\n")

    import matplotlib
    matplotlib.use("Agg")
    import matplotlib.pyplot as plt
    img = ROOT / "docs" / "img"; img.mkdir(parents=True, exist_ok=True)
    fig, axs = plt.subplots(1, 2, figsize=(12, 4.2), sharey=True)
    for ax, kind in zip(axs, ("tone", "noise")):
        rows = out["classes"][kind]["rows"]
        a = [r["amp_dbfs"] for r in rows]
        for s in range(cfg.s_max + 1):
            ax.plot(a, [r["snr_fixed"][s] for r in rows], lw=1, label=f"fixed s={s}")
        ax.plot(a, [r["snr_auto"] for r in rows], "k-", lw=2.2, label="auto (PEAK_EXP rule)")
        ax.plot(a, [r["snr_full_width"] for r in rows], "k:", lw=1.5, label=f"{cfg.w_int}-bit core (bound)")
        for tgt in TARGET_DB:
            ax.axhline(tgt, color="grey", lw=.6, ls="--")
        ax.set_title(f"{kind}: port SNR vs input amplitude (N={cfg.n})")
        ax.set_xlabel("input amplitude (dBFS)"); ax.grid(alpha=.3); ax.set_ylim(-10, 110)
    axs[0].set_ylabel("SNR vs float FFT (dB)"); axs[1].legend(fontsize=7)
    fig.tight_layout(); fig.savefig(img / "scaler_snr.png", dpi=120)
    return 0


if __name__ == "__main__":
    sys.exit(main())
