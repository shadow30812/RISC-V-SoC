"""Bit-accurate fixed-point helpers for the FFT reference model.

Every function here is written from the mathematical definition of the
operation (floor division, explicit tie handling, explicit range checks).
Nothing is transcribed from the RTL; the RTL implements the same *policies*
with bias-and-shift adders, and the unit tests compare the two.

Integers are two's-complement values held in numpy int64 arrays (or Python
ints).  int64 is wide enough for every intermediate in the supported
configurations (largest product: 28-bit data x 20-bit twiddle = 48 bits).
"""
from __future__ import annotations

import numpy as np

#: Rounding policies supported by the model.  The RTL parameter ROUND_MODE
#: uses the integer codes in RTL_ROUND_CODE.
ROUND_MODES = ("trunc", "half_up", "half_even", "half_away")
RTL_ROUND_CODE = {"trunc": 0, "half_up": 1, "half_even": 2, "half_away": 3}
ROUND_FROM_CODE = {v: k for k, v in RTL_ROUND_CODE.items()}

#: Overflow policies (model only; the RTL core is overflow-free by
#: construction and the output scaler always saturates).
OVERFLOW_MODES = ("check", "sat", "wrap")


def _as_i64(x) -> np.ndarray:
    return np.asarray(x, dtype=np.int64)


def round_shift(x, s: int, mode: str = "half_even") -> np.ndarray:
    """Return x / 2**s rounded to an integer according to ``mode``.

    trunc      floor(x / 2^s)                      (round toward -inf)
    half_up    floor(x / 2^s + 1/2)                (ties toward +inf)
    half_even  nearest integer, ties to the even one (convergent)
    half_away  nearest integer, ties away from zero
    """
    if mode not in ROUND_MODES:
        raise ValueError(f"unknown rounding mode {mode!r}")
    x = _as_i64(x)
    if s < 0:
        raise ValueError("shift must be non-negative")
    if s == 0:
        return x.copy()
    d = np.int64(1) << np.int64(s)
    half = d // 2
    q = np.floor_divide(x, d)          # floor
    r = x - q * d                      # 0 <= r < d
    if mode == "trunc":
        return q
    if mode == "half_up":
        return q + (r >= half)
    if mode == "half_even":
        up = (r > half) | ((r == half) & (q % 2 != 0))
        return q + up
    # half_away: |x| rounded half-up, sign restored
    mag = np.abs(x)
    qm = np.floor_divide(mag, d)
    rm = mag - qm * d
    qm = qm + (rm >= half)
    return np.where(x < 0, -qm, qm)


def int_range(width: int) -> tuple[int, int]:
    """Inclusive range of a signed two's-complement integer of ``width`` bits."""
    return -(1 << (width - 1)), (1 << (width - 1)) - 1


def fits(x, width: int) -> np.ndarray:
    lo, hi = int_range(width)
    x = _as_i64(x)
    return (x >= lo) & (x <= hi)


def saturate(x, width: int) -> tuple[np.ndarray, np.ndarray]:
    """Clip to the signed ``width``-bit range; also return the per-element flag."""
    lo, hi = int_range(width)
    x = _as_i64(x)
    flag = (x < lo) | (x > hi)
    return np.clip(x, lo, hi), flag


def wrap(x, width: int) -> np.ndarray:
    """Two's-complement wraparound to ``width`` bits."""
    x = _as_i64(x)
    m = np.int64(1) << np.int64(width)
    h = np.int64(1) << np.int64(width - 1)
    return ((x + h) % m) - h


def apply_overflow(x, width: int, mode: str) -> np.ndarray:
    """Reduce ``x`` to ``width`` bits with the given overflow policy."""
    if mode == "check":
        if not np.all(fits(x, width)):
            bad = _as_i64(x)[~fits(x, width)]
            raise OverflowError(
                f"value {int(bad[0])} does not fit in {width} bits "
                f"({bad.size} element(s))")
        return _as_i64(x)
    if mode == "sat":
        return saturate(x, width)[0]
    if mode == "wrap":
        return wrap(x, width)
    raise ValueError(f"unknown overflow mode {mode!r}")


def to_unsigned(x, width: int) -> np.ndarray:
    """Two's-complement bit pattern of ``x`` as a non-negative integer."""
    return _as_i64(x) & ((np.int64(1) << np.int64(width)) - 1)


def from_unsigned(u, width: int) -> np.ndarray:
    u = _as_i64(u) & ((np.int64(1) << np.int64(width)) - 1)
    sign = np.int64(1) << np.int64(width - 1)
    return np.where(u & sign, u - (sign << 1), u)


def magnitude_bits(x) -> np.ndarray:
    """Number of magnitude bits of a signed value (excluding the sign bit).

    A value with b magnitude bits fits in a signed (b + 1)-bit word:
    x >= 0 -> bit_length(x); x < 0 -> bit_length(-x - 1).
    """
    x = _as_i64(x)
    v = np.where(x < 0, -x - 1, x)
    out = np.zeros(v.shape, dtype=np.int64)
    # bit_length via repeated comparison (values are < 2^62)
    for b in range(1, 63):
        out = np.where(v >= (np.int64(1) << np.int64(b - 1)), b, out)
    return out
