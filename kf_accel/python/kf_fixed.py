"""Bit-exact fixed-point model of the Kalman filter engine.

Runs the operation list of kf_program.py in integer arithmetic exactly as the
RTL will (from Phase 3 on, the RTL unit tests call the primitives below and
the block test compares every step's x and P with this model). Vectorised
over S seeds: every matrix is an integer array (S, rows, cols) of W-bit
two's-complement mantissas plus one exponent per seed, value = mant * 2^exp.

Number formats (docs/design.md section 3.1):

  static  every named matrix has a fixed exponent, chosen offline by profiling
          the float filter (profile_formats). Writeback shifts are constants
          of the program.
  bfp     block floating point: every matrix carries its own exponent, set at
          each writeback so that the largest element uses all W - 1 magnitude
          bits (the FFT's PEAK_EXP idea applied per matrix). The inputs u, z
          arrive in a static format in both modes (a sensor word has one
          format).

Arithmetic of one gemm dst = add + (-1)^neg * op(a) op(b):

  1. every output element is an exact dot product of W x W products in an
     accumulator of W_ACC = 2W + 4 bits (n <= 8 terms cannot overflow it);
     its exponent is e_a + e_b;
  2. an addend is aligned to the accumulator: shifted left (exactly) by up to
     W + 3 bits; if it is coarser still, the product sum is first rounded
     right to the addend's exponent - (W + 3); if it is finer, the addend is
     rounded right to the products' exponent;
  3. writeback: one shift right with rounding (half-even or truncation) or a
     left shift, then saturation to W bits, counted. In bfp the shift is
     chosen from the leading-bit position of the largest element (a
     leading-sign detector over the result).

Reciprocal (1/s for the scalar update): s is normalised so that its mantissa
has W - 1 significant bits, then 2^(2W) is divided by it with a restoring
divider (W + 3 quotient bits); the remainder gives the sticky bit for
rounding. s <= 0 sets the divergence flag of that seed.

Stored exponents are 8-bit registers (EXP_MIN..EXP_MAX); a result whose
exponent would leave that range underflows (loses its low bits) or saturates.

Symmetry options: "upper" computes only the upper triangle of a symmetric
result and mirrors it (the scratchpad will serve P[j][i] from P[i][j]),
"symmetrize" runs P = (P + P^T) / 2 after each update, "none" stores P in full.
"""

import numpy as np

import kf_program

GUARD_RECIP = 2
EXP_MIN, EXP_MAX = -128, 127      # stored exponents are 8-bit signed registers


def acc_bits(w):
    return 2 * w + 4


class Format:
    """one configuration of the arithmetic"""

    def __init__(self, w, scaling="bfp", rounding="even", form="standard", symmetry="upper",
                 static_exp=None, pyint=False):
        assert scaling in ("static", "bfp") and rounding in ("even", "trunc")
        self.w, self.scaling, self.rounding = w, scaling, rounding
        self.form, self.symmetry = form, symmetry
        self.static_exp = static_exp or {}
        # wider than int64: two int64 limbs (wd_*), or exact Python integers with pyint=True
        # (the slow reference the limbs are checked against)
        self.obj = acc_bits(w) > 62 and pyint
        self.wide = acc_bits(w) > 62 and not pyint
        self.dtype = object if self.obj else np.int64

    @property
    def name(self):
        return f"W{self.w}_{self.scaling}_{self.rounding}_{self.form}_{self.symmetry}"

    def as_dict(self):
        return {"w": self.w, "scaling": self.scaling, "rounding": self.rounding,
                "form": self.form, "symmetry": self.symmetry}


# ---------------------------------------------------------------- primitives

def blen(v):
    """magnitude bits of a two's-complement value: v needs blen(v) + 1 bits signed"""
    if v.dtype == object:
        return np.frompyfunc(lambda a: (a if a >= 0 else ~a).bit_length(), 1, 1)(v).astype(np.int64)
    t = np.where(v < 0, ~v, v)
    # frexp is exact below 2^53; above, float rounding can only overstate by one bit
    bl = np.frexp(t.astype(float))[1].astype(np.int64)
    over = (bl > 53) & ((np.int64(1) << np.clip(bl - 1, 0, 62)) > t)
    return bl - over


def shift_round(acc, sh, rounding, sticky=None):
    """acc * 2^-sh rounded to an integer (sh > 0), or acc * 2^-sh exactly (sh <= 0).

    half-even: round to nearest, ties to even; `sticky` marks values that are
    slightly above acc (a nonzero remainder below acc's LSB, from the divider).
    trunc: floor (drop the bits), what a plain arithmetic shift does.
    (The fast paths below change nothing in the result: python/test_primitives.py
    and the reference comparison in docs/numerics.md check that.)
    """
    obj = acc.dtype == object
    if not np.any(sh):
        return acc
    if obj:
        sr = np.maximum(sh, 0).astype(object)
    else:
        sr = np.minimum(np.maximum(sh, 0), 62)
    q = acc >> sr
    if rounding == "even":
        rem = acc - (q << sr)
        half = ((np.ones_like(acc) if obj else np.int64(1)) << sr) >> 1
        tie = rem == half
        tie &= ((q & 1) == 1) if sticky is None else (np.broadcast_to(sticky, acc.shape) | ((q & 1) == 1))
        up = (sh > 0) & ((rem > half) | tie)
        q = q + (up.astype(object) if obj else up)
    if np.all(sh >= 0):
        return q
    sl = np.maximum(-sh, 0).astype(object) if obj else np.minimum(np.maximum(-sh, 0), 62)
    return np.where(sh > 0, q, acc << sl)


def saturate(v, w, pre_bits=None):
    """clip to w-bit two's complement; returns (values, saturated mask)"""
    lim = 1 << (w - 1)
    bl = blen(v) if pre_bits is None else pre_bits
    sat = bl > w - 1
    out = np.where(sat, np.where(v < 0, -lim, lim - 1), v)
    return out, sat


# ---------------------------------------------------------------- wide accumulators
# W_ACC = 2W + 4 exceeds int64 above W = 29. Python integers (dtype object) are exact but
# about 30x slower, so a wide accumulator is held as two int64 limbs: value = H * 2^K + L with
# 0 <= L < 2^K. Mantissas stay int64 (W <= 32 bits). The results are identical to the Python
# integer path (python/test_primitives.py compares the two on random values and on whole
# filter runs).

K = 16
MK = (1 << K) - 1


def wd_norm(H, L):
    return H + (L >> K), L & MK


def wd_from(v):
    """int64 -> wide"""
    return v >> K, v & MK


def wd_matmul(A, B):
    """exact A @ B of W <= 32-bit mantissas, n <= 8 terms: A = Ah 2^K + Al keeps every partial
    sum below 2^51"""
    return wd_norm(np.matmul(A >> K, B), np.matmul(A & MK, B))


def wd_neg(a):
    H, L = a
    return np.where(L == 0, -H, -H - 1), np.where(L == 0, 0, (1 << K) - L)


def wd_add(a, b):
    return wd_norm(a[0] + b[0], a[1] + b[1])


def wd_lshift(m, d):
    """int64 m * 2^d exactly for 0 <= d <= 2K + 14 (|m| < 2^32)"""
    t = np.clip(d - K, 0, 62)
    u = np.clip(K - d, 0, K)
    return np.where(d >= K, m << t, m >> u), np.where(d >= K, 0, (m << np.clip(d, 0, K)) & MK)


def wd_to_int(a):
    """the value as int64 where it fits in 40 bits; elsewhere a value beyond that (keeps the sign)"""
    H, L = a
    return np.clip(H, -(1 << 40), 1 << 40) * (1 << K) + L


def wd_blen(a):
    H, L = a
    neg = H < 0
    tH, tL = np.where(neg, ~H, H), np.where(neg, MK ^ L, L)
    return np.where(tH > 0, blen(tH) + K, blen(tL))


def wd_shift_round(a, sh, rounding, sticky=None):
    """shift_round for sh >= 0 on a wide value; returns a wide value"""
    H, L = a
    s = np.minimum(np.maximum(sh, 0), K + 60)        # beyond 2 W_ACC bits the result no longer changes
    s = np.broadcast_to(s, H.shape)
    big = s >= K
    t = np.where(big, s - K, 0)
    sm = np.where(big, 0, s)
    # s >= K: q = H >> t; s < K: q = (H >> s) 2^K + ((H mod 2^s) << (K - s)) + (L >> s)
    qH = np.where(big, (H >> t) >> K, H >> sm)
    qL = np.where(big, (H >> t) & MK, ((H & ((1 << sm) - 1)) << (K - sm)) | (L >> sm))
    if rounding != "even":
        return qH, qL
    # remainder against half = 2^(s - 1)
    rh = H - ((H >> t) << t)                          # s >= K: rem = rh 2^K + L, 0 <= rh < 2^t
    half_t = np.where(t > 0, (1 << np.maximum(t - 1, 0)), 0)
    gt_big = np.where(t > 0, (rh > half_t) | ((rh == half_t) & (L > 0)), L > (1 << (K - 1)))
    eq_big = np.where(t > 0, (rh == half_t) & (L == 0), L == (1 << (K - 1)))
    rs = L & ((1 << sm) - 1)                          # s < K: rem = L mod 2^s
    hs = (1 << sm) >> 1
    gt = np.where(big, gt_big, rs > hs)
    eq = np.where(big, eq_big, rs == hs)
    odd = (qL & 1) == 1
    tie = eq & (odd if sticky is None else (np.broadcast_to(sticky, H.shape) | odd))
    up = (s > 0) & (gt | tie)
    return wd_norm(qH, qL + up)


def quantize(xf, e, w, dtype=np.int64):
    """float -> w-bit mantissa at exponent e (per seed), round half-even, saturate"""
    e = np.asarray(e, float).reshape((-1,) + (1,) * (xf.ndim - 1))
    m = np.rint(np.ldexp(xf, (-e).astype(int)))
    lim = float(1 << (w - 1))
    sat = (m > lim - 1) | (m < -lim)
    m = np.clip(m, -lim, lim - 1).astype(np.int64)
    if dtype == object:
        m = m.astype(object)
    return m, sat


def block_exp(xf, w, headroom=0):
    """exponent per seed so that max |x| uses w - 1 magnitude bits (plus headroom bits)"""
    mx = np.max(np.abs(xf.reshape(xf.shape[0], -1)), axis=1)
    e = np.where(mx > 0, np.floor(np.log2(np.where(mx > 0, mx, 1.0))) + 1 + headroom - (w - 1), -(w - 1))
    return e.astype(np.int64)


def dequant(m, e):
    e = np.asarray(e, np.int64).reshape((-1,) + (1,) * (m.ndim - 1))
    return np.ldexp(m.astype(float), np.broadcast_to(e, m.shape).astype(np.int32))


# ---------------------------------------------------------------- the engine

class FixedFilter:
    """the program interpreted in fixed point, vectorised over S seeds"""

    # matrices whose writeback checks the diagonal (the CHKDIAG descriptor bit): P in a filter step.
    # A class default, so instances built without __init__ (test_primitives, gen_core_random) have it;
    # gen_core_random.py sets its own per program.
    chkdiag = frozenset({"P"})

    def __init__(self, sysm, x0, fmt, consts=None, prog=None):
        from kf_float import constants
        self.sysm, self.fmt, self.S = sysm, fmt, x0.shape[0]
        n, m, p = sysm["n"], sysm["m"], sysm["p"]
        # prog: an operation list decoded from microcode (uasm.decode) for the block test;
        # by default the program kf_program generates, which is the same list
        self.prog = prog if prog is not None else kf_program.step_program(n, m, p, fmt.form, fmt.symmetry)
        self.mant, self.exp = {}, {}
        S, w = self.S, fmt.w
        for k, a in (consts or constants(sysm)).items():
            af = np.broadcast_to(a, (S,) + a.shape)
            e = self._static_or_block(k, af, 0)
            self.mant[k], _ = quantize(af, e, w, fmt.dtype)
            self.exp[k] = e
        self._load("x", x0.reshape(S, -1, 1).astype(float), 1)
        self._load("P", np.broadcast_to(sysm["P0"], (S,) + sysm["P0"].shape).astype(float), 1)
        self.sat_count = np.zeros(S, np.int64)          # saturated writebacks and inputs
        self.div_flag = np.zeros(S, bool)                # s <= 0 or a negative diagonal of P
        # the first divergence event per seed, as DIV_CAUSE records it (architecture.md section 7):
        # cause 0 s <= 0 (name = the reciprocal's source), 1 negative diagonal, 2 exponent overflow
        self.div_first = [None] * S
        self.in_sat = 0

    def _div_event(self, mask, cause, name):
        for j in np.flatnonzero(mask):
            if self.div_first[j] is None and not self.div_flag[j]:
                self.div_first[j] = (cause, name)

    def _static_or_block(self, name, af, headroom):
        if self.fmt.scaling == "static" or name in ("u",) or name.startswith("z"):
            return np.full(self.S, self.fmt.static_exp[name], np.int64)
        return block_exp(af, self.fmt.w, headroom)

    def _load(self, name, af, headroom):
        e = self._static_or_block(name, af, headroom)
        self.mant[name], sat = quantize(af, e, self.fmt.w, self.fmt.dtype)
        self.exp[name] = e
        return sat

    def value(self, name):
        return dequant(self.mant[name], self.exp[name])

    # one writeback: shift, round, saturate, (mirror)
    def _writeback(self, dst, acc, e_c, sym, sticky=None):
        w, S = self.fmt.w, self.S
        upper = sym and self.fmt.symmetry == "upper"
        bl = None
        wide = self.fmt.wide
        if wide and not isinstance(acc, tuple):
            acc = wd_from(acc)
        r, c = (acc[0] if wide else acc).shape[1:]
        if self.fmt.scaling == "static":
            sh = self.fmt.static_exp[dst] - e_c
        else:
            bl = wd_blen(acc) if wide else blen(acc)
            blm = np.triu(bl) if upper else bl          # only the computed elements set the exponent
            bmax = np.max(blm.reshape(S, -1), axis=1)
            sh = np.where(bmax > 0, bmax - (w - 1), 0)
            # the exponent register clamps: below EXP_MIN the result loses low bits (underflow);
            # above EXP_MAX it saturates, which also flags the seed as diverged
            e_new = e_c + sh
            over = e_new > EXP_MAX
            sh = np.where(e_new < EXP_MIN, EXP_MIN - e_c, np.where(over, EXP_MAX - e_c, sh))
            self._div_event(over, 2, dst)
            self.div_flag |= over
        sh3 = sh.reshape(S, 1, 1)
        lim = 1 << (w - 1)
        if wide:
            # right shift (or none) in limbs; a left shift is exact only where it does not saturate,
            # and there the value has at most w - 1 bits, so it fits int64 before shifting
            vi = wd_to_int(wd_shift_round(acc, sh3, self.fmt.rounding, sticky))
            if np.any(sh3 < 0):
                vi = np.where(sh3 < 0, wd_to_int(acc) << np.clip(-sh3, 0, 62), vi)
            v, nz, neg = vi, (acc[0] != 0) | (acc[1] != 0), acc[0] < 0
        else:
            v = shift_round(acc, sh3, self.fmt.rounding, sticky)
            nz, neg = acc != 0, acc < 0
        # saturation: after a right shift (or none) compare with the W-bit range; a left
        # shift saturates if the value needs more than w - 1 magnitude bits
        sat = (v > lim - 1) | (v < -lim)
        if np.any(sh3 < 0):
            if bl is None:
                bl = wd_blen(acc) if wide else blen(acc)
            # zero needs no bits: a left shift of 0 never saturates (formal check, findings N8)
            sat = np.where(sh3 < 0, ((bl - sh3) > (w - 1)) & nz, sat)
        if np.any(sat):
            v = np.where(sat, np.where(neg, -lim, lim - 1), v)
            self.sat_count += np.sum(np.triu(sat) if upper else sat, axis=(1, 2))
        if upper:
            il = np.tril_indices(r, -1)
            v[:, il[0], il[1]] = v[:, il[1], il[0]]
        self.mant[dst], self.exp[dst] = v, e_c + sh
        if dst in self.chkdiag:
            d = np.diagonal(v, axis1=1, axis2=2)
            self._div_event(np.any(d < 0, axis=1), 1, dst)
            self.div_flag |= np.any(d < 0, axis=1)

    def _gemm(self, o):
        _, dst, a, ta, b, tb, add, neg, sym = o
        w = self.fmt.w
        A = np.swapaxes(self.mant[a], 1, 2) if ta else self.mant[a]
        B = np.swapaxes(self.mant[b], 1, 2) if tb else self.mant[b]
        wide = self.fmt.wide
        acc = wd_matmul(A, B) if wide else np.matmul(A, B)
        if neg:
            acc = wd_neg(acc) if wide else -acc
        ea = self.exp[a] + self.exp[b]
        if add is None:
            self._writeback(dst, acc, ea, sym)
            return
        mD, eD = self.mant[add], self.exp[add]
        cap = w + 3
        e_c = np.maximum(ea, eD - cap)
        if wide:
            acc = wd_shift_round(acc, (e_c - ea).reshape(-1, 1, 1), self.fmt.rounding)
            d = np.broadcast_to((eD - e_c).reshape(-1, 1, 1), mD.shape)
            # the addend: exact left shift (d >= 0) or rounded right shift (d < 0, fits int64)
            ad = wd_lshift(mD, d)
            ar = wd_from(shift_round(mD, -np.minimum(d, 0), self.fmt.rounding))
            ad = (np.where(d >= 0, ad[0], ar[0]), np.where(d >= 0, ad[1], ar[1]))
            self._writeback(dst, wd_add(acc, ad), e_c, sym)
            return
        acc = shift_round(acc, (e_c - ea).reshape(-1, 1, 1), self.fmt.rounding)
        d = (eD - e_c).reshape(-1, 1, 1)
        acc = acc + shift_round(mD, -d, self.fmt.rounding)
        self._writeback(dst, acc, e_c, sym)

    def _recip(self, o):
        _, dst, src = o
        w = self.fmt.w
        ms, es = self.mant[src], self.exp[src]
        bad = ms[:, 0, 0] <= 0
        self._div_event(bad, 0, src)
        self.div_flag |= bad
        one = 1 if ms.dtype != object else int(1)
        ms = np.where(ms <= 0, one, ms)
        c = (w - 1) - blen(ms)
        msn = ms << (c.astype(object) if ms.dtype == object else c)
        if self.fmt.wide:     # 2^(2W - 2 + G) exceeds int64: one scalar per seed, Python integers
            num = np.full(ms.shape, 1 << (2 * w - 2 + GUARD_RECIP), dtype=object)
            q, rem = num // msn.astype(object), num % msn.astype(object)
            q, rem = q.astype(np.int64), rem.astype(np.int64)
        else:
            num = (np.ones_like(ms) << (2 * w - 2 + GUARD_RECIP))
            q, rem = num // msn, num % msn
        e_q = c[:, 0, 0] - es - (2 * w - 2 + GUARD_RECIP)
        self._writeback(dst, q, e_q, False, sticky=rem != 0)
        if bad.any():   # a diverged seed gets the largest representable reciprocal
            self.mant[dst][bad] = (1 << (w - 1)) - 1

    def _symm(self, o):
        dst = o[1]
        P = self.mant[dst]
        self._writeback(dst, P + np.swapaxes(P, 1, 2), self.exp[dst] - 1, False)

    def step(self, u, z):
        """one filter step; u (S, p), z (S, m) as floats (quantized to the input formats)"""
        S = self.S
        for o in self.prog:
            if o[0] == "input":
                name = o[1]
                val = u.reshape(S, -1, 1) if name == "u" else z[:, int(name[1:])].reshape(S, 1, 1)
                self.in_sat += int(np.sum(self._load(name, val, 0)))
            elif o[0] == "gemm":
                self._gemm(o)
            elif o[0] == "recip":
                self._recip(o)
            elif o[0] == "symm":
                self._symm(o)
        return self.x

    def output(self, name, out_exp):
        """the OUT op (architecture.md section 6.2): name's mantissas at exponent out_exp,
        rounded half-even and saturated to W bits, as kf_writeback does; returns (words, saturated)"""
        m = self.mant[name]
        sh = (np.asarray(out_exp, np.int64) - self.exp[name]).reshape(-1, 1, 1)
        v = shift_round(m, sh, "even")
        # a left shift saturates by the bit count of m, not of the shifted value: shift_round caps
        # its left shift at 62 bits, so a larger one wraps int64 (findings N15; _writeback does the same)
        bits = np.where(m == 0, 0, np.where(sh < 0, blen(m) - sh, blen(v)))
        lim = 1 << (self.fmt.w - 1)
        sat = bits > self.fmt.w - 1
        return np.where(sat, np.where(m < 0, -lim, lim - 1), v), sat

    @property
    def x(self):
        return self.value("x")[:, :, 0]

    @property
    def P(self):
        return self.value("P")


# ---------------------------------------------------------------- static formats

def profile(sysm, form, steps=2000, seeds=tuple(range(1000, 1010))):
    """max |value| of every named matrix over a float run on separate profiling seeds"""
    import kf_systems
    from kf_float import FloatFilter
    sd = list(seeds)
    x0 = kf_systems.initial_estimate(sysm, sd)
    ff = FloatFilter(sysm, x0, form=form)
    ff.track = {k: float(np.max(np.abs(v))) for k, v in ff.v.items()}
    for k, xt, u, z in kf_systems.simulate(sysm, sd, steps):
        ff.step(u, z)
    return ff.track


def static_exponents(maxabs, w, consts=()):
    """exponent per name: max |value| fits in w - 1 magnitude bits, one headroom bit for
    everything except the constant matrices (which are known exactly)"""
    out = {}
    for k, mx in maxabs.items():
        head = 0 if k in consts else 1
        out[k] = int(np.floor(np.log2(mx)) + 1 + head - (w - 1)) if mx > 0 else -(w - 1)
    return out
