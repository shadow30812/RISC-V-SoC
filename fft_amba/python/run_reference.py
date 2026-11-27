#!/usr/bin/env python3
"""Generate stimulus and expected-output vector sets for the RTL testbench.

A vector set is a directory containing

  stim.hex       one input beat per line: {sof[33], tlast[32], im[31:16], re[15:0]}
                 (sof marks the first beat of a frame as the DUT will frame it;
                 the testbench uses it to schedule SCALE writes)
  shifts.hex     OUT_SHIFT for each DUT frame (one hex value per line)
  exp.hex        expected output beats {tlast[32], im[31:16], re[15:0]}
  exp_stats.hex  per output frame {peak_exp[31:24], sat_count[23:0]}
  exp_core.hex   full-width core outputs in BIT-REVERSED slot order,
                 {im, re} with W_INT bits each (core unit test)
  meta.json      configuration, counts, expected sticky error flags, seed
  ref.npz        float reference and full-width model output (for analysis)

The same hex files are what Project 3 turns into firmware constant arrays.

Usage
  python run_reference.py --out DIR --test tone --frames 4 --seed 1 \
         --log2n 8 --w-int 20 --shift sweep
  python run_reference.py --list
"""
from __future__ import annotations

import argparse
import json
import pathlib
import sys

import numpy as np

from fft_reference import (FFTConfig, fft_fixed_core, fft_float, frame_stream,
                           output_scaler, total_output_scale)
from fixed_point import ROUND_FROM_CODE, to_unsigned

FULL = (1 << 15) - 1  # Q1.15 full scale used by the signal generators


# ---------------------------------------------------------------------------
# Signal generators (return float arrays in [-1, 1) units, then quantised)
# ---------------------------------------------------------------------------
def q15(v: np.ndarray, w_in: int) -> np.ndarray:
    hi = (1 << (w_in - 1)) - 1
    lo = -(1 << (w_in - 1))
    return np.clip(np.floor(v * (1 << (w_in - 1)) + 0.5), lo, hi).astype(np.int64)


def make_frame(kind: str, n: int, rng: np.random.Generator, w_in: int,
               amp: float | None = None) -> tuple[np.ndarray, np.ndarray, dict]:
    t = np.arange(n)
    info: dict = {"kind": kind}
    a = float(amp) if amp is not None else float(rng.uniform(0.05, 0.99))
    info["amp"] = a
    if kind == "zero":
        re = im = np.zeros(n)
    elif kind == "impulse":
        p = int(rng.integers(0, n)) if rng.random() < 0.5 else 0
        re = np.zeros(n); im = np.zeros(n)
        re[p] = a; im[p] = a * float(rng.uniform(-1, 1))
        info["pos"] = p
    elif kind == "impulse0":         # deterministic: x[0] = amp, others 0
        re = np.zeros(n); im = np.zeros(n)
        re[0] = a
        info["pos"] = 0
    elif kind == "constant":
        re = np.full(n, a); im = np.full(n, -a * 0.5)
    elif kind == "tone":
        k0 = int(rng.integers(0, n)); ph = float(rng.uniform(0, 2 * np.pi))
        z = a * np.exp(1j * (2 * np.pi * k0 * t / n + ph))
        re, im = z.real, z.imag
        info.update(k0=k0, phase=ph)
    elif kind == "two_tone":
        k0, k1 = (int(v) for v in rng.choice(n, 2, replace=False))
        z = 0.5 * a * (np.exp(2j * np.pi * k0 * t / n)
                       + np.exp(1j * (2 * np.pi * k1 * t / n + rng.uniform(0, 6.28))))
        re, im = z.real, z.imag
        info.update(k0=k0, k1=k1)
    elif kind == "real_sine":
        k0 = int(rng.integers(1, n // 2)); ph = float(rng.uniform(0, 2 * np.pi))
        re = a * np.cos(2 * np.pi * k0 * t / n + ph); im = np.zeros(n)
        info.update(k0=k0)
    elif kind == "complex_sine":     # non-integer bin: spectral leakage
        f = float(rng.uniform(0, n)); ph = float(rng.uniform(0, 2 * np.pi))
        z = a * np.exp(1j * (2 * np.pi * f * t / n + ph))
        re, im = z.real, z.imag
        info.update(freq=f)
    elif kind == "random":
        re = rng.uniform(-a, a, n); im = rng.uniform(-a, a, n)
    elif kind == "max_amp":
        re = rng.choice([-1.0, 1.0], n); im = rng.choice([-1.0, 1.0], n)
        info["amp"] = 1.0
    elif kind == "near_overflow":
        # Every sample is a full-scale corner aligned with W^(-n*k0): all N
        # terms of X[k0] add in phase -> |X[k0]| close to N * sqrt(2).
        k0 = int(rng.integers(0, n))
        ang = 2 * np.pi * k0 * t / n + np.pi / 4
        re = np.sign(np.cos(ang) + 1e-12); im = np.sign(np.sin(ang) + 1e-12)
        info.update(k0=k0, amp=1.0)
    elif kind == "alternating":
        re = a * (-1.0) ** t; im = -a * (-1.0) ** (t // 2)
    else:
        raise ValueError(f"unknown signal kind {kind}")
    return q15(np.asarray(re, float), w_in), q15(np.asarray(im, float), w_in), info


DIRECTED = ["zero", "impulse", "constant", "tone", "two_tone", "real_sine",
            "complex_sine", "random", "max_amp", "near_overflow", "alternating"]


# ---------------------------------------------------------------------------
# Vector-set builder
# ---------------------------------------------------------------------------
def choose_shifts(policy: str, nframes: int, cfg: FFTConfig, rng) -> list[int]:
    if policy.startswith("fixed"):
        s = int(policy.split(":")[1]) if ":" in policy else cfg.s_max
        return [min(max(s, 0), cfg.s_max)] * nframes
    if policy == "sweep":
        return [i % (cfg.s_max + 1) for i in range(nframes)]
    if policy == "random":
        return [int(rng.integers(0, cfg.s_max + 1)) for _ in range(nframes)]
    raise ValueError(f"unknown shift policy {policy}")


def build(cfg: FFTConfig, test: str, nframes: int, seed: int, shift_policy: str,
          amp: float | None = None, error_mode: str = "none",
          tlast_ignore: bool = False) -> dict:
    """Return a dict with every array needed to write a vector set."""
    rng = np.random.default_rng(seed)
    n = cfg.n
    beats_re: list[int] = []
    beats_im: list[int] = []
    beats_last: list[int] = []
    frame_infos = []
    for f in range(nframes):
        kind = test if (test in DIRECTED or test == "impulse0") else str(rng.choice(DIRECTED))
        re, im, info = make_frame(kind, n, rng, cfg.w_in, amp)
        frame_infos.append(info)
        last = np.zeros(n, dtype=np.int64)
        last[-1] = 1
        mode = error_mode
        if mode == "mixed":
            mode = str(rng.choice(["none", "early", "missing", "extra"]))
        if mode == "early":            # premature TLAST: truncate the frame
            k = int(rng.integers(1, n))  # keep k samples, k in [1, n-1]
            re, im, last = re[:k], im[:k], last[:k]
            last[-1] = 1
            info["early_tlast_at"] = k
        elif mode == "missing":
            last[-1] = 0
            info["missing_tlast"] = True
        elif mode == "extra":          # N + e samples, TLAST only on the last
            e = int(rng.integers(1, max(2, n // 4)))
            xr, xi, _ = make_frame("random", e, rng, cfg.w_in)
            re = np.concatenate([re, xr]); im = np.concatenate([im, xi])
            last = np.zeros(n + e, dtype=np.int64); last[-1] = 1
            info["extra_samples"] = e
        beats_re += list(re); beats_im += list(im); beats_last += list(last)

    if tlast_ignore and len(beats_re) % n:
        # frames are formed by count only: complete the final frame
        pad = n - len(beats_re) % n
        beats_re += [0] * pad; beats_im += [0] * pad
        beats_last += [0] * (pad - 1) + [1]
    framed = frame_stream(beats_re, beats_im, beats_last, n, tlast_ignore)
    # first-beat (sof) markers, recomputed with the same rules
    sof = np.zeros(len(beats_re), dtype=np.int64)
    cnt = 0
    for i, t in enumerate(beats_last):
        if cnt == 0:
            sof[i] = 1
        cnt += 1
        if cnt == n or (t and not tlast_ignore):
            cnt = 0
    if cnt != 0:
        raise ValueError("stimulus ends with an unterminated partial frame")

    frames = framed.frames
    shifts = choose_shifts(shift_policy, len(frames), cfg, rng)
    exp_re, exp_im, exp_last, stats = [], [], [], []
    ref_float, core_out, core_bitrev = [], [], []
    for (fr, fi), s in zip(frames, shifts):
        br, bi = fft_fixed_core(fr, fi, cfg, order="bitrev")
        core_bitrev.append((br, bi))
        cr, ci = fft_fixed_core(fr, fi, cfg)
        sc = output_scaler(cr, ci, s, cfg)
        exp_re += list(sc.re); exp_im += list(sc.im)
        exp_last += [0] * (n - 1) + [1]
        stats.append((sc.peak_exp, sc.sat_count))
        X = fft_float(fr, fi)
        if not cfg.natural_order:
            from fft_reference import bitrev_perm
            X = X[bitrev_perm(cfg.log2n)]
        ref_float.append(X)
        core_out.append(cr + 1j * ci)
    return {
        "cfg": cfg, "test": test, "seed": seed, "shift_policy": shift_policy,
        "error_mode": error_mode, "tlast_ignore": tlast_ignore,
        "stim": (np.array(beats_re), np.array(beats_im), np.array(beats_last), sof),
        "shifts": shifts, "exp": (np.array(exp_re), np.array(exp_im), np.array(exp_last)),
        "stats": stats, "frame_infos": frame_infos,
        "early": framed.early_tlast, "missing": framed.missing_tlast,
        "ref_float": np.array(ref_float), "core_out": np.array(core_out),
        "core_bitrev": core_bitrev,
        "frames_in": [np.array(f[0]) + 1j * np.array(f[1]) for f in frames],
    }


def write_set(outdir: pathlib.Path, v: dict) -> dict:
    outdir.mkdir(parents=True, exist_ok=True)
    cfg: FFTConfig = v["cfg"]
    w = cfg.w_in
    re, im, last, sof = v["stim"]
    with open(outdir / "stim.hex", "w") as f:
        for r, i, t, s in zip(re, im, last, sof):
            word = (int(s) << 33) | (int(t) << 32) | (int(to_unsigned(i, w)) << 16) | int(to_unsigned(r, w))
            f.write(f"{word:09x}\n")
    with open(outdir / "shifts.hex", "w") as f:
        for s in v["shifts"]:
            f.write(f"{s:x}\n")
    er, ei, el = v["exp"]
    ow = cfg.out_width
    with open(outdir / "exp.hex", "w") as f:
        for r, i, t in zip(er, ei, el):
            word = (int(t) << 32) | (int(to_unsigned(i, ow)) << 16) | int(to_unsigned(r, ow))
            f.write(f"{word:09x}\n")
    wi = cfg.w_int
    nd = (2 * wi + 3) // 4
    with open(outdir / "exp_core.hex", "w") as f:
        for br, bi in v["core_bitrev"]:
            for r, i in zip(br, bi):
                word = (int(to_unsigned(i, wi)) << wi) | int(to_unsigned(r, wi))
                f.write(f"{word:0{nd}x}\n")
    with open(outdir / "exp_stats.hex", "w") as f:
        for peak, sat in v["stats"]:
            f.write(f"{(peak << 24) | sat:08x}\n")
    meta = {
        "test": v["test"], "seed": v["seed"], "shift_policy": v["shift_policy"],
        "error_mode": v["error_mode"], "tlast_ignore": v["tlast_ignore"],
        "log2n": cfg.log2n, "n": cfg.n, "w_in": cfg.w_in, "w_int": cfg.w_int,
        "tw_width": cfg.tw_width, "out_width": cfg.out_width,
        "round_mode": cfg.round_mode, "schedule": cfg.schedule,
        "natural_order": cfg.natural_order, "s_max": cfg.s_max,
        "n_scaled": cfg.n_scaled,
        "n_stim": int(len(re)), "n_frames": len(v["shifts"]), "n_exp": int(len(er)),
        "exp_early_tlast": v["early"], "exp_missing_tlast": v["missing"],
        "exp_sat_total": int(sum(s for _, s in v["stats"])),
        "shifts": v["shifts"], "frame_infos": v["frame_infos"],
    }
    (outdir / "meta.json").write_text(json.dumps(meta, indent=1) + "\n")
    np.savez_compressed(outdir / "ref.npz", ref_float=v["ref_float"],
                        core_out=v["core_out"], shifts=np.array(v["shifts"]),
                        frames_in=np.array(v["frames_in"]))
    return meta


def cfg_from_args(a) -> FFTConfig:
    rm = a.round_mode
    if rm.isdigit():
        rm = ROUND_FROM_CODE[int(rm)]
    return FFTConfig(log2n=a.log2n, w_in=a.w_in, w_int=a.w_int, tw_width=a.tw_width,
                     out_width=a.out_width, round_mode=rm, schedule=a.schedule,
                     natural_order=bool(a.natural_order))


def add_cfg_args(ap: argparse.ArgumentParser) -> None:
    ap.add_argument("--log2n", type=int, default=8)
    ap.add_argument("--w-in", type=int, default=16)
    ap.add_argument("--w-int", type=int, default=22)
    ap.add_argument("--tw-width", type=int, default=16)
    ap.add_argument("--out-width", type=int, default=16)
    ap.add_argument("--round-mode", default="half_even")
    ap.add_argument("--schedule", default="grow_first")
    ap.add_argument("--natural-order", type=int, default=1)


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--out", type=pathlib.Path)
    ap.add_argument("--test", default="random_mix",
                    help="signal kind (see --list) or random_mix")
    ap.add_argument("--frames", type=int, default=4)
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--shift", default="sweep", help="fixed:S | sweep | random")
    ap.add_argument("--amp", type=float, default=None)
    ap.add_argument("--errors", default="none",
                    choices=["none", "early", "missing", "extra", "mixed"])
    ap.add_argument("--tlast-ignore", type=int, default=0)
    ap.add_argument("--list", action="store_true")
    add_cfg_args(ap)
    a = ap.parse_args(argv)
    if a.list:
        print("\n".join(DIRECTED + ["random_mix"]))
        return 0
    if a.out is None:
        ap.error("--out is required")
    cfg = cfg_from_args(a)
    v = build(cfg, a.test, a.frames, a.seed, a.shift, a.amp, a.errors, bool(a.tlast_ignore))
    meta = write_set(a.out, v)
    print(json.dumps({k: meta[k] for k in ("test", "n", "n_stim", "n_frames", "n_exp")}))
    return 0


if __name__ == "__main__":
    sys.exit(main())
