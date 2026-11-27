"""Independent checks of the Python reference (run: pytest python/tests).

The fixed-point model is the oracle for bit-exact RTL comparison, so it is
validated here against definitions and against numpy's float FFT.
"""
from fractions import Fraction
import math
import pathlib
import sys

import numpy as np
import pytest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))

from analyze_error import error_metrics, tone_metrics          # noqa: E402
from fft_reference import (FFTConfig, bitrev_perm, fft_fixed_core,  # noqa: E402
                           fft_float, frame_stream, output_scaler)
from fixed_point import (ROUND_MODES, magnitude_bits, round_shift,  # noqa: E402
                         saturate, wrap)
from generate_twiddles import (SUPPORTED_WIDTHS, render_package,   # noqa: E402
                               stage_twiddles, twiddle_table)
from run_reference import build                                 # noqa: E402


# ---------------------------------------------------------------- rounding
def _ref_round(x: int, s: int, mode: str) -> int:
    v = Fraction(x, 1 << s)
    fl = math.floor(v)
    r = v - fl
    if mode == "trunc":
        return fl
    if r < Fraction(1, 2):
        return fl
    if r > Fraction(1, 2):
        return fl + 1
    # exact tie
    if mode == "half_up":
        return fl + 1
    if mode == "half_even":
        return fl + (fl % 2)
    if mode == "half_away":
        return fl + 1 if v > 0 else fl
    raise AssertionError


@pytest.mark.parametrize("mode", ROUND_MODES)
def test_round_shift_exhaustive(mode):
    xs = np.arange(-512, 512)
    for s in range(0, 7):
        got = round_shift(xs, s, mode)
        exp = np.array([_ref_round(int(x), s, mode) for x in xs])
        assert np.array_equal(got, exp), (mode, s)


def test_saturate_and_wrap():
    x = np.arange(-300, 300)
    y, f = saturate(x, 8)
    assert y.min() == -128 and y.max() == 127
    assert np.array_equal(f, (x < -128) | (x > 127))
    w = wrap(x, 8)
    assert np.all(((w - x) % 256) == 0) and w.min() >= -128 and w.max() <= 127


def test_magnitude_bits():
    for v, b in [(0, 0), (1, 1), (2, 2), (3, 2), (-1, 0), (-2, 1), (-3, 2),
                 (32767, 15), (-32768, 15), (32768, 16)]:
        assert int(magnitude_bits(np.array([v]))[0]) == b, v


# ---------------------------------------------------------------- twiddles
@pytest.mark.parametrize("tw", SUPPORTED_WIDTHS)
def test_twiddle_quantisation(tw):
    re, im = twiddle_table(1024, tw)
    k = np.arange(512)
    w = np.exp(-2j * np.pi * k / 1024) * (1 << (tw - 1))
    # each component within half an LSB, except values that round to +1.0,
    # which saturate to 1 - 2^-(TW-1) (error below one LSB)
    sat = np.floor(w.real + 0.5) >= (1 << (tw - 1))
    assert np.all(np.abs(re[~sat] - w.real[~sat]) <= 0.5 + 1e-9)
    assert np.all(np.abs(re[sat] - w.real[sat]) <= 1.0)
    assert np.all(np.abs(im - w.imag) <= 0.5 + 1e-9)
    assert re[0] == (1 << (tw - 1)) - 1 and im[0] == 0
    assert re[256] == 0 and im[256] == -(1 << (tw - 1))     # -j exact


def test_stage_twiddles_are_decimated_table():
    re, im = twiddle_table(1024, 16)
    for span in range(1, 11):
        r2, i2 = stage_twiddles(span, 16)
        stride = 1024 >> span
        assert np.array_equal(r2, re[::stride][: (1 << span) // 2])
        assert np.array_equal(i2, im[::stride][: (1 << span) // 2])


def test_package_in_sync():
    pkg = pathlib.Path(__file__).resolve().parents[2] / "rtl" / "fft_twiddle_pkg.sv"
    assert pkg.read_text() == render_package(), "run python/generate_twiddles.py"


# ---------------------------------------------------------------- FFT model
def test_bitrev_perm_is_involution():
    for L in range(1, 11):
        p = bitrev_perm(L)
        assert np.array_equal(p[p], np.arange(1 << L))


@pytest.mark.parametrize("log2n", [2, 3, 6, 8, 10])
def test_full_growth_impulse_and_constant_exact(log2n):
    cfg = FFTConfig(log2n=log2n, w_int=17 + log2n)          # Option B, no scaling
    n = cfg.n
    re = np.zeros(n, dtype=np.int64); im = np.zeros(n, dtype=np.int64)
    re[0], im[0] = 12345, -321
    yr, yi = fft_fixed_core(re, im, cfg)
    assert np.all(yr == 12345) and np.all(yi == -321)
    re = np.full(n, -777); im = np.full(n, 4321)
    yr, yi = fft_fixed_core(re, im, cfg)
    assert yr[0] == -777 * n and yi[0] == 4321 * n
    assert np.all(yr[1:] == 0) and np.all(yi[1:] == 0)


@pytest.mark.parametrize("schedule", ["grow_first", "scale_all"])
@pytest.mark.parametrize("mode", ROUND_MODES)
@pytest.mark.parametrize("log2n,w_int", [(6, 18), (8, 20), (8, 25), (10, 22)])
def test_fixed_matches_float(schedule, mode, log2n, w_int):
    cfg = FFTConfig(log2n=log2n, w_int=w_int, round_mode=mode, schedule=schedule)
    rng = np.random.default_rng(log2n * 100 + w_int)
    n = cfg.n
    snrs = []
    for _ in range(4):
        re = rng.integers(-32768, 32768, n); im = rng.integers(-32768, 32768, n)
        yr, yi = fft_fixed_core(re, im, cfg)        # overflow='check' raises on overflow
        X = fft_float(re, im)
        m = error_metrics((yr + 1j * yi) * (1 << cfg.n_scaled), X)
        snrs.append(m["snr_db"])
    # loose sanity bound: the model must track the float FFT closely; the
    # precise numbers are characterised by scripts/precision_sweep.py
    assert min(snrs) > 60.0, snrs


@pytest.mark.parametrize("log2n", [6, 8, 10])
def test_near_overflow_pattern_does_not_overflow(log2n):
    cfg = FFTConfig(log2n=log2n, w_int=17)            # Option A: tightest width
    v = build(cfg, "near_overflow", 3, seed=5, shift_policy="fixed:1")
    assert len(v["stats"]) == 3     # overflow='check' would have raised


def test_output_scaler_saturates_never_wraps():
    cfg = FFTConfig(log2n=8, w_int=20)
    x = np.array([-(1 << 19), (1 << 19) - 1, 40000, -40000, 5, -6])
    r = output_scaler(x, x, 0, cfg)
    assert r.re.max() <= 32767 and r.re.min() >= -32768
    assert list(r.re[:4]) == [-32768, 32767, 32767, -32768]
    assert r.sat_count == 8
    assert r.peak_exp == 19


def test_tone_spectrum_metrics():
    cfg = FFTConfig(log2n=8, w_int=20)
    v = build(cfg, "tone", 1, seed=3, shift_policy=f"fixed:{cfg.s_max - 1}", amp=0.9)
    er, ei, _ = v["exp"]
    k0 = v["frame_infos"][0]["k0"]
    tm = tone_metrics(er + 1j * ei, k0)
    assert tm["sfdr_dbc"] > 60


# ---------------------------------------------------------------- framing
def test_frame_stream_rules():
    n = 4
    re = list(range(1, 14)); im = [0] * 13
    #        frame0 ok    early(2)  missing      extra -> 4 + early(1)
    last = [0, 0, 0, 1,   0, 1,     0, 0, 0, 0,  0, 0, 1]
    fs = frame_stream(re, im, last, n)
    assert len(fs.frames) == 4
    assert fs.early_tlast == 2 and fs.missing_tlast == 1
    assert list(fs.frames[1][0]) == [5, 6, 0, 0]
    assert list(fs.frames[2][0]) == [7, 8, 9, 10]
    assert list(fs.frames[3][0]) == [11, 12, 13, 0]
    fs2 = frame_stream(re[:12], im[:12], last[:12], n, tlast_ignore=True)
    assert len(fs2.frames) == 3 and fs2.early_tlast == 0 and fs2.missing_tlast == 0


def test_build_sof_markers_match_frames():
    cfg = FFTConfig(log2n=6, w_int=20)
    v = build(cfg, "random", 6, seed=9, shift_policy="random", error_mode="mixed")
    sof = v["stim"][3]
    assert int(sof.sum()) == len(v["shifts"]) == len(v["stats"])
