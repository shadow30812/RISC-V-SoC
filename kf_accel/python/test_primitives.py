"""Self-check of kf_fixed's primitives against exact rational arithmetic.

    python3 test_primitives.py

The RTL unit tests (Phase 3) will compare the hardware against these same
functions, so they are checked first against Python's exact integers and
fractions: rounding (half-even with and without a sticky bit, truncation),
saturation, the leading-bit detector, the int64 and the Python-integer
(W > 29) paths, the two-limb wide accumulator, and the reciprocal (both W = 32 paths).
"""

import sys
from fractions import Fraction

import numpy as np

import kf_fixed as X


def ref_round(a, sh, mode, sticky=False):
    if sh <= 0:
        return a << -sh
    if mode == "trunc":
        return a >> sh
    f = Fraction(a, 1 << sh)
    q = a >> sh
    rem = f - q
    if rem > Fraction(1, 2) or (rem == Fraction(1, 2) and (sticky or q & 1)):
        return q + 1
    return q


def main():
    rng = np.random.default_rng(7)
    fails = 0
    for dtype in (np.int64, object):
        a = rng.integers(-(1 << 50), 1 << 50, 20000)
        a[:8] = [0, 1, -1, 2, -2, 3, -3, (1 << 40) + (1 << 9)]
        sh = rng.integers(-6, 30, a.size)
        st = rng.random(a.size) < 0.3
        av = a.astype(dtype)
        for mode in ("even", "trunc"):
            got = X.shift_round(av, sh, mode, st if mode == "even" else None)
            ref = [ref_round(int(x), int(s), mode, bool(t)) for x, s, t in zip(a, sh, st)]
            bad = sum(int(g) != r for g, r in zip(got, ref))
            print(f"shift_round {mode:5s} {'int64' if dtype is np.int64 else 'pyint'}: {bad} mismatches")
            fails += bad
    # the two-limb wide accumulator (W > 29) against exact integers: values up to 68 bits,
    # right shifts 0..80 with and without sticky, blen, negation, addition, the int64 view
    a = [int(x) for x in rng.integers(-(1 << 62), 1 << 62, 6000)]
    a = [x * int(rng.integers(1, 64)) for x in a] + [0, 1, -1, (1 << 67) - 1, -(1 << 67), 1 << 15, -(1 << 16)]
    wd = (np.array([x >> X.K for x in a], np.int64), np.array([x & X.MK for x in a], np.int64))
    sh = rng.integers(0, 81, len(a))
    st = rng.random(len(a)) < 0.3

    def val(t):
        return [int(h) * (1 << X.K) + int(l) for h, l in zip(*t)]
    for mode in ("even", "trunc"):
        got = val(X.wd_shift_round(wd, sh, mode, st if mode == "even" else None))
        ref = [ref_round(x, int(s), mode, bool(t) and mode == "even") for x, s, t in zip(a, sh, st)]
        bad = sum(g != r for g, r in zip(got, ref))
        print(f"wd_shift_round {mode:5s}: {bad} mismatches")
        fails += bad
    bad = sum(int(g) != (x if x >= 0 else ~x).bit_length() for g, x in zip(X.wd_blen(wd), a))
    bad += sum(g != -x for g, x in zip(val(X.wd_neg(wd)), a))
    bad += sum(g != 2 * x for g, x in zip(val(X.wd_add(wd, wd)), a))
    m = rng.integers(-(1 << 31), 1 << 31, 3000)
    d = rng.integers(0, 36, m.size)
    bad += sum(g != int(x) << int(e) for g, x, e in zip(val(X.wd_lshift(m, d)), m, d))
    small = [x >> 30 for x in a]
    ws = (np.array([x >> X.K for x in small], np.int64), np.array([x & X.MK for x in small], np.int64))
    bad += sum(int(g) != x for g, x in zip(X.wd_to_int(ws), small))
    A = rng.integers(-(1 << 31), 1 << 31, (50, 8, 8))
    B = rng.integers(-(1 << 31), 1 << 31, (50, 8, 8))
    ref = np.matmul(A.astype(object), B.astype(object))
    bad += sum(g != int(r) for g, r in zip(val(tuple(t.ravel() for t in X.wd_matmul(A, B))), ref.ravel()))
    print(f"wide blen / neg / add / lshift / int view / matmul: {bad} mismatches")
    fails += bad
    # ties: exact halves round to even, with sticky they round up
    for x, s, st, want in ((5, 1, False, 2), (7, 1, False, 4), (5, 1, True, 3), (-5, 1, False, -2), (-3, 1, False, -2)):
        g = int(X.shift_round(np.array([x]), np.array([s]), "even", np.array([st]))[0])
        fails += g != want
        print(f"tie {x}/2^{s} sticky {st}: {g} (want {want})")
    v, sat = X.saturate(np.array([127, 128, -128, -129, 0]), 8)
    ok = list(v) == [127, 127, -128, -128, 0] and list(sat) == [False, True, False, True, False]
    fails += not ok
    print("saturate 8-bit:", "ok" if ok else f"FAIL {v} {sat}")
    # reciprocal through the engine's op: 1/s for random positive s, both widths
    for w, pyint in ((18, False), (25, False), (32, False), (32, True)):
        fm = X.Format(w, "bfp", pyint=pyint)
        bad = 0
        for _ in range(2000):
            ms = int(rng.integers(1, 1 << (w - 1)))
            es = int(rng.integers(-40, 10))
            eng = X.FixedFilter.__new__(X.FixedFilter)
            eng.fmt, eng.S = fm, 1
            eng.sat_count, eng.div_flag = np.zeros(1, np.int64), np.zeros(1, bool)
            eng.mant = {"s": np.array([[[ms]]], dtype=fm.dtype)}
            eng.exp = {"s": np.array([es])}
            eng._recip(("recip", "rinv", "s"))
            mq, eq = int(eng.mant["rinv"][0, 0, 0]), int(eng.exp["rinv"][0])
            exact = Fraction(1, ms) / Fraction(2) ** es
            # half-even rounding of the exact reciprocal to w - 1 magnitude bits at exponent eq
            want = exact / Fraction(2) ** eq
            q = want.numerator // want.denominator
            rem = want - q
            if rem > Fraction(1, 2) or (rem == Fraction(1, 2) and q & 1):
                q += 1
            q = min(q, (1 << (w - 1)) - 1)
            bad += q != mq or not ((1 << (w - 2)) <= mq < (1 << (w - 1)))
        print(f"recip W={w}{' pyint' if pyint else ''}: {bad} mismatches of 2000")
        fails += bad
    # whole filter runs at W = 32: the limbs against Python integers, every matrix at every step
    import kf_float
    import kf_systems
    import numerics_study
    sysm = numerics_study.system_by_name("rand_n8_nominal")
    seeds = list(range(6))
    x0 = kf_systems.initial_estimate(sysm, seeds)
    consts = kf_float.constants(sysm)
    se = X.static_exponents(X.profile(sysm, "joseph", steps=300), 32, consts=consts.keys())
    for sc, form, rnd in (("static", "standard", "even"), ("bfp", "joseph", "even"), ("bfp", "joseph", "trunc")):
        fs = [X.FixedFilter(sysm, x0, X.Format(32, sc, rnd, form, "upper", se, pyint=pi)) for pi in (False, True)]
        bad = 0
        for _, xt, u, z in kf_systems.simulate(sysm, seeds, 150):
            for f in fs:
                f.step(u, z)
            bad += sum(not (np.array_equal(fs[0].mant[k].astype(object), fs[1].mant[k])
                            and np.array_equal(fs[0].exp[k], fs[1].exp[k])) for k in fs[0].mant)
        print(f"W32 {sc} {form} {rnd}: limbs vs Python integers, {bad} differing matrices in 150 steps")
        fails += bad
    print("PASS" if fails == 0 else f"FAIL ({fails})")
    return fails


if __name__ == "__main__":
    sys.exit(1 if main() else 0)
