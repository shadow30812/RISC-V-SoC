"""Error and spectral metrics shared by every analysis script.

Definitions (all on complex sequences, per frame or pooled over frames)
-----------------------------------------------------------------------
e[k]          = y[k] * scale - X[k]           (input-LSB units)
max_abs_error = max |e[k]|
mean_abs_err  = mean |e[k]|
rms_error     = sqrt(mean |e[k]|^2)
snr_db        = 10 log10( sum |X|^2 / sum |e|^2 )     (inf if e == 0)
max_rel_error = max |e[k]| / |X[k]| over bins with |X[k]| >= rel_floor
                (bins below the floor carry no meaningful relative error)

Single-tone spectral metrics, computed on the accelerator *output spectrum*
y (which already is a spectrum) for a coherent tone at bin k0:
  SFDR  [dBc] = 10 log10( |y[k0]|^2 / max_{k != k0} |y[k]|^2 )
  SINAD [dB]  = 10 log10( |y[k0]|^2 / sum_{k != k0} |y[k]|^2 )
  ENOB        = (SINAD - 1.76) / 6.02
These include the input quantisation of the tone (a property of the
stimulus); ``processor_sinad`` isolates the accelerator by comparing with
the float FFT of the same quantised input.
"""
from __future__ import annotations

import math

import numpy as np


def error_metrics(y_scaled: np.ndarray, x_ref: np.ndarray, rel_floor: float = 1.0) -> dict:
    y_scaled = np.asarray(y_scaled, dtype=np.complex128)
    x_ref = np.asarray(x_ref, dtype=np.complex128)
    e = y_scaled - x_ref
    ae = np.abs(e)
    sig = float(np.sum(np.abs(x_ref) ** 2))
    noise = float(np.sum(ae ** 2))
    mask = np.abs(x_ref) >= rel_floor
    rel = float(np.max(ae[mask] / np.abs(x_ref[mask]))) if mask.any() else float("nan")
    return {
        "max_abs_error": float(ae.max()),
        "mean_abs_error": float(ae.mean()),
        "rms_error": float(math.sqrt(noise / ae.size)),
        "snr_db": (10.0 * math.log10(sig / noise)) if noise > 0 else float("inf"),
        "max_rel_error": rel,
        "signal_power": sig,
        "error_power": noise,
    }


def pooled_snr_db(sig_power: float, err_power: float) -> float:
    return 10.0 * math.log10(sig_power / err_power) if err_power > 0 else float("inf")


def tone_metrics(y: np.ndarray, k0: int) -> dict:
    p = np.abs(np.asarray(y, dtype=np.complex128)) ** 2
    ps = float(p[k0])
    rest = np.delete(p, k0)
    spur = float(rest.max())
    nad = float(rest.sum())
    sfdr = 10.0 * math.log10(ps / spur) if spur > 0 else float("inf")
    sinad = 10.0 * math.log10(ps / nad) if nad > 0 else float("inf")
    return {"sfdr_dbc": sfdr, "sinad_db": sinad,
            "enob": (sinad - 1.76) / 6.02 if math.isfinite(sinad) else float("inf")}


def processor_sinad(y_scaled: np.ndarray, x_ref: np.ndarray, k0: int) -> dict:
    """SINAD/ENOB of the processor alone: tone power over the power of the
    deviation from the float FFT of the same input."""
    e = np.asarray(y_scaled, dtype=np.complex128) - np.asarray(x_ref, dtype=np.complex128)
    ps = float(np.abs(x_ref[k0]) ** 2)
    pe = float(np.sum(np.abs(e) ** 2))
    sinad = 10.0 * math.log10(ps / pe) if pe > 0 else float("inf")
    return {"proc_sinad_db": sinad,
            "proc_enob": (sinad - 1.76) / 6.02 if math.isfinite(sinad) else float("inf")}
