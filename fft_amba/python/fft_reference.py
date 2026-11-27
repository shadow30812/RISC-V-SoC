"""Golden reference for the streaming FFT accelerator.

Two independent references live here:

1. ``fft_float``: numpy.fft.fft in float64 -- the mathematical truth.
2. ``fft_fixed``: a bit-accurate fixed-point model of the *arithmetic* the
   accelerator is specified to perform (radix-2 decimation-in-frequency,
   one quantisation point per butterfly output), written as the textbook
   array-based in-place DIF algorithm.  It does not model the hardware
   schedule (delay lines, streaming order, stalls, frame control); those are
   what the RTL-vs-model comparison checks.  The model itself is validated
   against ``fft_float`` in python/tests.

Numerical specification (docs/fixed_point.md has the derivation)
-----------------------------------------------------------------
* Input: W_IN-bit signed parts (Q1.(W_IN-1) when W_IN = 16).
* Stage 0 input width w_0 = W_IN + 1 (one guard bit), so the complex
  magnitude of every sample stays below half the representable range and
  no twiddle rotation can overflow.
* Schedule "grow_first" (RTL SCHEDULE=0): stage s leaves its butterfly
  result unscaled (width + 1) until the width reaches W_INT; the remaining
  n_scaled = W_IN + 1 + L - W_INT stages divide by 2.
* Schedule "scale_all" (RTL SCHEDULE=1): the input is shifted left by
  F = W_INT - W_IN - 1 bits into a W_INT-bit word and every stage divides by
  2.  Both schedules produce the same output scale: X / 2^n_scaled.
* Stage s, span 2D = N / 2^s, pair (a, b) = (x[n], x[n + D]):
      sum  = round(a + b, scale_s)
      diff = round((a - b) * Wq(2D, n), (TW - 1) + scale_s)   (n != 0)
      diff = round(a - b, scale_s)                            (n == 0)
  where the complex product is formed exactly (re = ac - bd, im = ad + bc)
  and rounded once.  ``round`` is the selected policy (fixed_point.py).
* Output of the core (W_INT bits) is in bit-reversed order; natural order
  is produced by the reorder buffer when NATURAL_ORDER = 1.
* Output scaler: y = sat_OUT(round(x, s)), 0 <= s <= S_MAX = W_INT - OUT.
"""
from __future__ import annotations

from dataclasses import dataclass, field, replace

import numpy as np

from fixed_point import (apply_overflow, magnitude_bits, round_shift,
                         saturate)
from generate_twiddles import stage_twiddles

SCHEDULES = ("grow_first", "scale_all")


@dataclass(frozen=True)
class FFTConfig:
    log2n: int = 8
    w_in: int = 16
    w_int: int = 22
    tw_width: int = 16
    out_width: int = 16
    round_mode: str = "half_even"
    schedule: str = "grow_first"
    natural_order: bool = True
    overflow: str = "check"          # internal overflow policy (model only)

    def __post_init__(self):
        if self.schedule not in SCHEDULES:
            raise ValueError(f"unknown schedule {self.schedule}")
        if not (self.w_in + 1 <= self.w_int <= self.w_in + 1 + self.log2n):
            raise ValueError("require W_IN+1 <= W_INT <= W_IN+1+LOG2N")
        if self.w_int < self.out_width:
            raise ValueError("W_INT must be >= OUT_WIDTH")

    # ---- derived quantities -------------------------------------------
    @property
    def n(self) -> int:
        return 1 << self.log2n

    @property
    def n_scaled(self) -> int:
        """Number of divide-by-2 steps applied inside the core."""
        return self.w_in + 1 + self.log2n - self.w_int

    @property
    def s_max(self) -> int:
        return self.w_int - self.out_width

    @property
    def frac_shift(self) -> int:
        """Left shift applied to the input word (scale_all only)."""
        return self.w_int - self.w_in - 1 if self.schedule == "scale_all" else 0

    def stage_scale(self) -> list[int]:
        L = self.log2n
        if self.schedule == "scale_all":
            return [1] * L
        k = self.n_scaled
        return [0] * (L - k) + [1] * k

    def stage_widths(self) -> list[int]:
        """Width of each stage's input; the last entry is the core output."""
        w = [self.w_in + 1 + self.frac_shift]
        for sc in self.stage_scale():
            w.append(w[-1] + 1 - sc)
        assert w[-1] == self.w_int
        return w

    def with_(self, **kw) -> "FFTConfig":
        return replace(self, **kw)


def bitrev(i: int, bits: int) -> int:
    r = 0
    for _ in range(bits):
        r = (r << 1) | (i & 1)
        i >>= 1
    return r


def bitrev_perm(log2n: int) -> np.ndarray:
    return np.array([bitrev(i, log2n) for i in range(1 << log2n)], dtype=np.int64)


# ---------------------------------------------------------------------------
# Float reference
# ---------------------------------------------------------------------------
def fft_float(re, im) -> np.ndarray:
    """DFT of integer input samples, in input-LSB units (complex128)."""
    x = np.asarray(re, dtype=np.float64) + 1j * np.asarray(im, dtype=np.float64)
    return np.fft.fft(x)


# ---------------------------------------------------------------------------
# Fixed-point model of the core
# ---------------------------------------------------------------------------
def fft_fixed_core(re, im, cfg: FFTConfig, *, order: str | None = None):
    """Run one frame through the fixed-point model.

    Returns (re, im) int64 arrays of W_INT-bit core outputs in the order
    requested ('natural', 'bitrev'); default follows cfg.natural_order.
    """
    N, L = cfg.n, cfg.log2n
    a_re = np.asarray(re, dtype=np.int64).copy()
    a_im = np.asarray(im, dtype=np.int64).copy()
    if a_re.shape != (N,) or a_im.shape != (N,):
        raise ValueError(f"frame must have {N} samples")
    lo, hi = -(1 << (cfg.w_in - 1)), (1 << (cfg.w_in - 1)) - 1
    if a_re.min() < lo or a_re.max() > hi or a_im.min() < lo or a_im.max() > hi:
        raise ValueError("input sample outside the W_IN-bit range")

    a_re <<= cfg.frac_shift
    a_im <<= cfg.frac_shift
    widths = cfg.stage_widths()
    scales = cfg.stage_scale()
    tw_frac = cfg.tw_width - 1

    for s in range(L):
        D = N >> (s + 1)
        sc = scales[s]
        w_out = widths[s + 1]
        # view as (blocks, 2, D): element [b, 0, n] = x[b*2D + n],
        #                         element [b, 1, n] = x[b*2D + D + n]
        xr = a_re.reshape(-1, 2, D)
        xi = a_im.reshape(-1, 2, D)
        sr, si = xr[:, 0, :] + xr[:, 1, :], xi[:, 0, :] + xi[:, 1, :]
        dr, di = xr[:, 0, :] - xr[:, 1, :], xi[:, 0, :] - xi[:, 1, :]

        wr, wi = stage_twiddles(L - s, cfg.tw_width)   # W_(2D)^n, n < D
        pr = dr * wr[None, :] - di * wi[None, :]
        pi = dr * wi[None, :] + di * wr[None, :]
        rot_r = round_shift(pr, tw_frac + sc, cfg.round_mode)
        rot_i = round_shift(pi, tw_frac + sc, cfg.round_mode)
        # n == 0: W = 1 exactly, multiplier bypassed
        rot_r[:, 0] = round_shift(dr[:, 0], sc, cfg.round_mode)
        rot_i[:, 0] = round_shift(di[:, 0], sc, cfg.round_mode)

        out_sr = apply_overflow(round_shift(sr, sc, cfg.round_mode), w_out, cfg.overflow)
        out_si = apply_overflow(round_shift(si, sc, cfg.round_mode), w_out, cfg.overflow)
        out_dr = apply_overflow(rot_r, w_out, cfg.overflow)
        out_di = apply_overflow(rot_i, w_out, cfg.overflow)

        a_re = np.stack([out_sr, out_dr], axis=1).reshape(N)
        a_im = np.stack([out_si, out_di], axis=1).reshape(N)

    # a_* now holds X[bitrev(i)] at position i
    if order is None:
        order = "natural" if cfg.natural_order else "bitrev"
    if order == "bitrev":
        return a_re, a_im
    p = bitrev_perm(L)
    return a_re[p], a_im[p]


def core_output_scale(cfg: FFTConfig) -> float:
    """Core output LSB expressed in input LSBs: X ~= y * 2^n_scaled."""
    return float(1 << cfg.n_scaled)


# ---------------------------------------------------------------------------
# Output scaler model
# ---------------------------------------------------------------------------
@dataclass
class ScalerResult:
    re: np.ndarray
    im: np.ndarray
    sat_count: int
    peak_exp: int


def output_scaler(re, im, shift: int, cfg: FFTConfig) -> ScalerResult:
    if not 0 <= shift <= cfg.s_max:
        raise ValueError(f"shift {shift} outside 0..{cfg.s_max}")
    yr, fr = saturate(round_shift(re, shift, cfg.round_mode), cfg.out_width)
    yi, fi = saturate(round_shift(im, shift, cfg.round_mode), cfg.out_width)
    peak = int(max(magnitude_bits(re).max(), magnitude_bits(im).max()))
    return ScalerResult(yr, yi, int(fr.sum() + fi.sum()), peak)


def total_output_scale(cfg: FFTConfig, shift: int) -> float:
    """Port output LSB expressed in input LSBs: X ~= y * 2^(n_scaled + shift)."""
    return float(1 << (cfg.n_scaled + shift))


# ---------------------------------------------------------------------------
# Frame-control model (TLAST handling), independent of the RTL framer
# ---------------------------------------------------------------------------
@dataclass
class FramedStream:
    frames: list = field(default_factory=list)     # list of (re, im) arrays
    early_tlast: int = 0                           # frames padded
    missing_tlast: int = 0                         # frames closed by count


def frame_stream(re, im, tlast, n: int, tlast_ignore: bool = False) -> FramedStream:
    """Split an input beat stream into N-sample frames by the documented
    rules (docs/interface.md, 'Frame errors'):

    * TLAST on the N-th sample: normal frame.
    * TLAST before the N-th sample (premature): the frame is completed with
      zero samples and ERR_EARLY_TLAST is raised.
    * No TLAST on the N-th sample: the frame still ends by count and
      ERR_MISSING_TLAST is raised.
    * tlast_ignore: frames are formed purely by count; no errors.
    A trailing partial frame without TLAST stays pending (not returned).
    """
    out = FramedStream()
    cur_r: list[int] = []
    cur_i: list[int] = []
    for r, i, t in zip(re, im, tlast):
        cur_r.append(int(r))
        cur_i.append(int(i))
        t = bool(t) and not tlast_ignore
        if len(cur_r) == n:
            if not t and not tlast_ignore:
                out.missing_tlast += 1
            out.frames.append((np.array(cur_r), np.array(cur_i)))
            cur_r, cur_i = [], []
        elif t:
            out.early_tlast += 1
            pad = n - len(cur_r)
            out.frames.append((np.array(cur_r + [0] * pad), np.array(cur_i + [0] * pad)))
            cur_r, cur_i = [], []
    return out
