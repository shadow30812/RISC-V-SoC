#!/usr/bin/env python3
"""Model-level precision sweep (Phase 9 / design-point selection).

Sweeps, with the bit-accurate Python model (no RTL):
  * word-length schedule: Option A "scale_all" (fixed width W_INT, divide
    by 2 every stage) vs grow-then-scale "grow_first" (Option B is
    grow_first with W_INT = W_IN + 1 + log2 N, i.e. no scaling at all)
  * internal width W_INT
  * twiddle width TW
  * rounding policy (trunc, half_up, half_even, half_away)
  * overflow policy for an Option-A variant WITHOUT the guard bit
    (wrap vs saturate), to show why the guard bit is needed
and reports the core-output SNR against numpy's float FFT for two signal
classes (uniform random full-scale complex input; random single tones),
plus an estimated hardware cost computed from the architecture (delay-line
+ reorder memory bits and multiplier operand widths).

Outputs results/precision_sweep.json and docs/img/precision_*.png.
The design point is chosen by an explicit rule printed with the result.
"""
from __future__ import annotations

import json
import math
import pathlib
import sys

import numpy as np

ROOT = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "python"))

from analyze_error import pooled_snr_db                      # noqa: E402
from fft_reference import FFTConfig, fft_fixed_core, fft_float  # noqa: E402
from fixed_point import ROUND_MODES, apply_overflow, round_shift  # noqa: E402
from generate_twiddles import stage_twiddles                 # noqa: E402

FRAMES = 24


def signals(n: int, kind: str, rng, frames: int):
    out = []
    t = np.arange(n)
    for _ in range(frames):
        if kind == "random":
            re = rng.integers(-32768, 32768, n); im = rng.integers(-32768, 32768, n)
        else:  # tone, amplitude 0.9, random bin and phase
            k0 = rng.integers(0, n); ph = rng.uniform(0, 2 * np.pi)
            z = 0.9 * np.exp(1j * (2 * np.pi * k0 * t / n + ph)) * 32768
            re = np.clip(np.floor(z.real + 0.5), -32768, 32767).astype(np.int64)
            im = np.clip(np.floor(z.imag + 0.5), -32768, 32767).astype(np.int64)
        out.append((re, im))
    return out


def snr(cfg: FFTConfig, sigs) -> float:
    sp = ep = 0.0
    for re, im in sigs:
        yr, yi = fft_fixed_core(re, im, cfg, order="bitrev")
        X = fft_float(re, im)
        from fft_reference import bitrev_perm
        X = X[bitrev_perm(cfg.log2n)]
        e = (yr + 1j * yi) * float(1 << cfg.n_scaled) - X
        sp += float(np.sum(np.abs(X) ** 2)); ep += float(np.sum(np.abs(e) ** 2))
    return pooled_snr_db(sp, ep)


def no_guard_snr(log2n: int, w: int, tw: int, overflow: str, sigs) -> float:
    """Option A without the guard bit: input kept at W_IN = w bits, every
    stage divides by 2, results forced into w bits by wrap or saturate."""
    n = 1 << log2n
    sp = ep = 0.0
    for re, im in sigs:
        a_re = re.copy(); a_im = im.copy()
        for s in range(log2n):
            D = n >> (s + 1)
            xr = a_re.reshape(-1, 2, D); xi = a_im.reshape(-1, 2, D)
            sr, si = xr[:, 0] + xr[:, 1], xi[:, 0] + xi[:, 1]
            dr, di = xr[:, 0] - xr[:, 1], xi[:, 0] - xi[:, 1]
            wr, wi = stage_twiddles(log2n - s, tw)
            pr = round_shift(dr * wr - di * wi, tw, "half_even")
            pi = round_shift(dr * wi + di * wr, tw, "half_even")
            pr[:, 0] = round_shift(dr[:, 0], 1, "half_even")
            pi[:, 0] = round_shift(di[:, 0], 1, "half_even")
            f = lambda v: apply_overflow(v, w, overflow)  # noqa: E731
            a_re = np.stack([f(round_shift(sr, 1, "half_even")), f(pr)], 1).reshape(n)
            a_im = np.stack([f(round_shift(si, 1, "half_even")), f(pi)], 1).reshape(n)
        from fft_reference import bitrev_perm
        X = fft_float(re, im)[bitrev_perm(log2n)]
        e = (a_re + 1j * a_im) * float(n) - X
        sp += float(np.sum(np.abs(X) ** 2)); ep += float(np.sum(np.abs(e) ** 2))
    return pooled_snr_db(sp, ep)


def cost(cfg: FFTConfig) -> dict:
    """Architecture-derived cost estimate (not a synthesis result)."""
    w = cfg.stage_widths()
    L = cfg.log2n
    mem = sum((cfg.n >> (s + 1)) * 2 * (w[s] + 1) for s in range(L))
    mem += cfg.n * 2 * cfg.w_int                        # reorder buffer
    mult_bits = sum(4 * (w[s] + 1) * cfg.tw_width for s in range(L - 1))  # stages with D >= 2
    return {"delay_and_reorder_bits": mem, "multiplier_operand_product_bits": mult_bits,
            "max_mult_operand": max(w[s] + 1 for s in range(L - 1))}


def main() -> int:
    rng = np.random.default_rng(2026)
    res = {"frames_per_point": FRAMES, "points": []}
    for log2n in (6, 8, 10):
        n = 1 << log2n
        sig = {k: signals(n, k, rng, FRAMES if log2n < 10 else 8) for k in ("random", "tone")}
        for sched in ("grow_first", "scale_all"):
            for w_int in range(17, 17 + log2n + 1):
                for tw in (12, 14, 16, 18):
                    for rm in (ROUND_MODES if (tw == 16 and log2n == 8) else ("half_even",)):
                        if sched == "scale_all" and w_int == 17 + log2n:
                            continue
                        cfg = FFTConfig(log2n=log2n, w_int=w_int, tw_width=tw, round_mode=rm,
                                        schedule=sched)
                        pt = {"log2n": log2n, "schedule": sched, "w_int": w_int, "tw_width": tw,
                              "round_mode": rm, "snr_random_db": snr(cfg, sig["random"]),
                              "snr_tone_db": snr(cfg, sig["tone"])}
                        pt.update(cost(cfg))
                        res["points"].append(pt)
        for ov in ("wrap", "sat"):
            res.setdefault("no_guard_bit", []).append(
                {"log2n": log2n, "overflow": ov,
                 "snr_random_db": no_guard_snr(log2n, 16, 16, ov, sig["random"]),
                 "snr_tone_db": no_guard_snr(log2n, 16, 16, ov, sig["tone"])})
        print(f"N={n} done", flush=True)

    # ---- design-point rule (N = 256, TW = 16, half_even, grow_first) ----
    pts = [p for p in res["points"] if p["log2n"] == 8 and p["tw_width"] == 16
           and p["round_mode"] == "half_even" and p["schedule"] == "grow_first"]
    best = max(p["snr_random_db"] for p in pts)
    # smallest W_INT within 3 dB of the best achievable random-input SNR at TW = 16
    chosen = min((p for p in pts if p["snr_random_db"] >= best - 3.0), key=lambda p: p["w_int"])
    res["rule"] = ("N=256, TW=16, half_even, grow_first: smallest W_INT whose random-input "
                   "core SNR is within 3 dB of the best W_INT (pure bit growth)")
    res["chosen"] = {"w_int": chosen["w_int"], "snr_random_db": chosen["snr_random_db"],
                     "best_snr_random_db": best}
    out = ROOT / "results" / "precision_sweep.json"
    out.write_text(json.dumps(res, indent=1) + "\n")
    print(json.dumps(res["chosen"]))

    # ---- plots ----
    import matplotlib
    matplotlib.use("Agg")
    import matplotlib.pyplot as plt
    img = ROOT / "docs" / "img"; img.mkdir(parents=True, exist_ok=True)
    fig, axs = plt.subplots(1, 3, figsize=(13, 4), sharey=True)
    for ax, log2n in zip(axs, (6, 8, 10)):
        for sched, mk in (("grow_first", "o-"), ("scale_all", "s--")):
            for tw in (12, 16, 18):
                q = sorted((p for p in res["points"] if p["log2n"] == log2n and p["schedule"] == sched
                            and p["tw_width"] == tw and p["round_mode"] == "half_even"),
                           key=lambda p: p["w_int"])
                ax.plot([p["w_int"] for p in q], [p["snr_random_db"] for p in q], mk,
                        label=f"{sched}, TW={tw}", ms=3)
        ax.set_title(f"N = {1 << log2n}"); ax.set_xlabel("W_INT (bits)"); ax.grid(alpha=.3)
    axs[0].set_ylabel("core SNR vs float FFT, random input (dB)")
    axs[2].legend(fontsize=7)
    fig.tight_layout(); fig.savefig(img / "precision_snr_vs_wint.png", dpi=120)
    fig, ax = plt.subplots(figsize=(6, 4))
    q = [p for p in res["points"] if p["log2n"] == 8 and p["tw_width"] == 16]
    for rm in ROUND_MODES:
        for sched, mk in (("grow_first", "o-"), ("scale_all", "s--")):
            qq = sorted((p for p in q if p["round_mode"] == rm and p["schedule"] == sched),
                        key=lambda p: p["w_int"])
            ax.plot([p["w_int"] for p in qq], [p["snr_random_db"] for p in qq], mk, ms=3,
                    label=f"{rm}, {sched}")
    ax.set_xlabel("W_INT (bits)"); ax.set_ylabel("core SNR (dB)"); ax.set_title("N=256, TW=16")
    ax.grid(alpha=.3); ax.legend(fontsize=6); fig.tight_layout()
    fig.savefig(img / "precision_rounding.png", dpi=120)
    return 0


if __name__ == "__main__":
    sys.exit(main())
