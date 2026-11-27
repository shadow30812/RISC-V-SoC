#!/usr/bin/env python3
"""Vectors for the arithmetic RTL (rtl/kf_arith.sv), from python/kf_fixed.py.

    python3 python/gen_arith_vectors.py [--w 16,18,25,32] [--n 20000]

build/vectors/wb_W<w>.txt   acc sh trunc sticky -> v sat     (kf_writeback)
build/vectors/rc_W<w>.txt   s -> q sticky c bad              (kf_recip)
Every expected value comes from the model's own functions (shift_round,
blen, the saturation rule of FixedFilter._writeback, and _recip's
arithmetic), so the RTL is checked against exactly what the study ran.
"""

import argparse
import pathlib
import random

import numpy as np

import kf_fixed as X

ROOT = pathlib.Path(__file__).resolve().parents[1]


def hexs(v, bits):
    return format(v & ((1 << bits) - 1), "x")


class Rand:
    """integers of any width (numpy's are int64), seeded"""

    def __init__(self, seed):
        self.r = random.Random(seed)

    def integers(self, lo, hi):
        return self.r.randrange(lo, hi)


def writeback_vectors(w, n, rng):
    wacc = X.acc_bits(w)
    lim = 1 << (w - 1)
    rows = []
    for i in range(n):
        k = i % 10
        if k < 5:      # anything in the accumulator
            acc = int(rng.integers(-(1 << (wacc - 2)), 1 << (wacc - 2))) * int(rng.integers(1, 3))
            acc = max(min(acc, (1 << (wacc - 1)) - 1), -(1 << (wacc - 1)))
        elif k < 8:    # near the W-bit range after a typical shift
            acc = int(rng.integers(-lim, lim)) << int(rng.integers(0, w + 4))
            acc += int(rng.integers(-3, 4))
            acc = max(min(acc, (1 << (wacc - 1)) - 1), -(1 << (wacc - 1)))
        elif k == 8 and i % 20 == 8:   # zero, with any shift (a left shift of 0 must not saturate)
            acc = 0
        else:          # exact ties
            sh = int(rng.integers(1, w))
            acc = (int(rng.integers(-lim, lim)) << sh) + (1 << (sh - 1))
            acc = max(min(acc, (1 << (wacc - 1)) - 1), -(1 << (wacc - 1)))
        sh = int(rng.integers(-(w + 2), wacc + 6)) if k != 9 else int(rng.integers(1, w))
        trunc = int(rng.integers(0, 2))
        sticky = int(rng.integers(0, 2)) if not trunc else 0
        a = np.array([acc], dtype=object)
        s = np.array([sh], dtype=object)
        v = X.shift_round(a, s, "trunc" if trunc else "even", np.array([bool(sticky)]) if sticky else None)
        v = int(v[0])
        bl = int(X.blen(np.array([acc], dtype=object))[0])
        sat = ((bl - sh) > (w - 1) and acc != 0) if sh <= 0 else (v > lim - 1 or v < -lim)
        if sat:
            v = -lim if acc < 0 else lim - 1
        rows.append(f"{hexs(acc, wacc)} {hexs(sh, 8)} {trunc} {sticky} {hexs(v, w)} {int(sat)}")
    return rows


def recip_vectors(w, n, rng):
    g = X.GUARD_RECIP
    rows = []
    for i in range(n):
        k = i % 8
        if k == 0:
            s = int(rng.integers(-(1 << (w - 1)), 1))           # s <= 0: divergence
        elif k == 1:
            s = 1 << int(rng.integers(0, w - 1))                # powers of two
        else:
            s = int(rng.integers(1, 1 << (w - 1)))
        bad = s <= 0
        sp = 1 if bad else s
        c = (w - 1) - sp.bit_length()
        q, rem = divmod(1 << (2 * w - 2 + g), sp << c)
        rows.append(f"{hexs(s, w)} {hexs(q, w + g + 1)} {int(rem != 0)} {c} {int(bad)}")
    return rows


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--w", default="16,18,25,32")
    ap.add_argument("--n", type=int, default=20000)
    a = ap.parse_args()
    out = ROOT / "build" / "vectors"
    out.mkdir(parents=True, exist_ok=True)
    for w in (int(x) for x in a.w.split(",")):
        rng = Rand(w)
        (out / f"wb_W{w}.txt").write_text("\n".join(writeback_vectors(w, a.n, rng)) + "\n")
        (out / f"rc_W{w}.txt").write_text("\n".join(recip_vectors(w, a.n // 4, rng)) + "\n")
        print(f"W = {w}: {a.n} writeback, {a.n // 4} reciprocal vectors")


if __name__ == "__main__":
    main()
