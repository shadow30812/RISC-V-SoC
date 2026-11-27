"""Shared helpers for the fft_amba scripts: paths, file lists, Verilator
builds (cached per configuration), vector generation and run post-processing.
"""
from __future__ import annotations

import hashlib
import json
import os
import pathlib
import shutil
import subprocess
import sys
import threading
import time

import numpy as np

ROOT = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "python"))

from fft_reference import FFTConfig                    # noqa: E402
from fixed_point import ROUND_FROM_CODE, from_unsigned  # noqa: E402

RTL_FILES = [
    "rtl/fixed_point_utils.sv", "rtl/fft_twiddle_pkg.sv", "rtl/axis_if.sv",
    "rtl/complex_add.sv", "rtl/complex_mult.sv", "rtl/sdp_ram.sv",
    "rtl/twiddle_rom.sv", "rtl/fft_stage.sv", "rtl/fft_core.sv",
    "rtl/reorder_buffer.sv", "rtl/output_scaler.sv", "rtl/axis_register.sv",
    "rtl/sync_fifo.sv", "rtl/fft_framer.sv", "rtl/axi_lite_slave.sv",
    "rtl/fft_control.sv", "rtl/fft_top.sv",
]
TB_COMMON = ["tb/assertions/sva_pkg.sv", "tb/tb_pkg.sv", "tb/unit/tb_unit_pkg.sv",
             "tb/assertions/axis_protocol_sva.sv", "tb/assertions/axil_protocol_sva.sv",
             "tb/assertions/fft_design_sva.sv"]
TB_BFM = ["tb/axis_driver.sv", "tb/axis_monitor.sv", "tb/axi_lite_driver.sv",
          "tb/frame_generator.sv", "tb/scoreboard.sv"]

BENCHES = {
    "tb_fft":            TB_COMMON + ["tb/assertions/fft_binds.sv"] + TB_BFM + ["tb/tb_fft.sv"],
    "tb_fxp":            TB_COMMON + ["tb/unit/tb_fxp.sv"],
    "tb_complex_mult":   TB_COMMON + ["tb/unit/tb_complex_mult.sv"],
    "tb_twiddle_rom":    TB_COMMON + ["tb/unit/tb_twiddle_rom.sv"],
    "tb_fft_stage":      TB_COMMON + ["tb/unit/tb_fft_stage.sv"],
    "tb_fft_core":       TB_COMMON + ["tb/frame_generator.sv", "tb/unit/tb_fft_core.sv"],
    "tb_reorder_buffer": TB_COMMON + ["tb/unit/tb_reorder_buffer.sv"],
    "tb_output_scaler":  TB_COMMON + ["tb/unit/tb_output_scaler.sv"],
    "tb_axis_register":  TB_COMMON + ["tb/unit/tb_axis_register.sv"],
    "tb_axi_lite_slave": TB_COMMON + TB_BFM[2:3] + ["tb/unit/tb_axi_lite_slave.sv"],
}

TOOLS_ENV = {}
_BUILD_LOCKS: dict = {}
_LOCKS_GUARD = threading.Lock()


def tool_versions() -> dict:
    out = {}
    for name, cmd in (("verilator", ["verilator", "--version"]),
                      ("python", [sys.executable, "--version"])):
        try:
            out[name] = subprocess.run(cmd, capture_output=True, text=True).stdout.strip()
        except OSError:
            out[name] = "unavailable"
    out["numpy"] = np.__version__
    return out


def build(bench: str, params: dict, jobs: int = 4, log=None, trace: bool = False) -> pathlib.Path:
    """Build (or reuse) a Verilator binary for bench + parameters."""
    files = RTL_FILES + BENCHES[bench]
    key = bench + "_" + "_".join(f"{k}{v}" for k, v in sorted(params.items())) + ("_trace" if trace else "")
    with _LOCKS_GUARD:
        lock = _BUILD_LOCKS.setdefault(key, threading.Lock())
    with lock:
        return _build_locked(bench, params, jobs, log, trace, files, key)


def _build_locked(bench, params, jobs, log, trace, files, key) -> pathlib.Path:
    h = hashlib.sha1(key.encode()).hexdigest()[:8]
    bdir = ROOT / "sim" / "build" / f"{bench}_{h}"
    exe = bdir / "sim_tb"
    newest = max((ROOT / f).stat().st_mtime for f in files)
    if exe.exists() and exe.stat().st_mtime > newest:
        return exe
    if bdir.exists():
        shutil.rmtree(bdir)
    bdir.mkdir(parents=True)
    gargs = [f"-G{k}={v}" for k, v in params.items()]
    cmd = ["verilator", "--binary", "--timing", "--assert", "--timescale", "1ns/1ps",
           "-Wno-fatal", "-Wno-lint", "-Wno-style", "--top-module", bench,
           "--Mdir", str(bdir.relative_to(ROOT)), "-o", "sim_tb", "-j", str(jobs),
           "-MAKEFLAGS", "CURDIR=obj", *(["--trace"] if trace else []), *gargs, *files]
    t0 = time.time()
    r = subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True)
    (bdir / "build.log").write_text(" ".join(cmd) + "\n\n" + r.stdout + r.stderr)
    if r.returncode != 0 or not exe.exists():
        raise RuntimeError(f"build failed for {key}; see {bdir / 'build.log'}")
    if log:
        log(f"built {bench} {params} in {time.time() - t0:.0f}s")
    return exe


def run_sim(exe: pathlib.Path, plusargs: list[str], cwd: pathlib.Path, timeout: int = 3600):
    cmd = [str(exe), *plusargs]
    t0 = time.time()
    r = subprocess.run(cmd, cwd=cwd, capture_output=True, text=True, timeout=timeout)
    (cwd / "sim.log").write_text(" ".join(cmd) + "\n\n" + r.stdout + r.stderr)
    return r.returncode, time.time() - t0


def cfg_from_params(p: dict) -> FFTConfig:
    return FFTConfig(log2n=p.get("LOG2_N", 8), w_in=p.get("W_IN", 16),
                     w_int=p.get("W_INT", 20), tw_width=p.get("TW_W", 16),
                     out_width=p.get("OUT_W", 16),
                     round_mode=ROUND_FROM_CODE[p.get("ROUND_MODE", 2)],
                     schedule="scale_all" if p.get("SCHEDULE", 0) else "grow_first",
                     natural_order=bool(p.get("NATURAL_ORDER", 1)))


def read_hex_beats(path: pathlib.Path, width: int):
    vals = [int(l, 16) for l in path.read_text().split()]
    a = np.array(vals, dtype=np.int64)
    re = from_unsigned(a & ((1 << width) - 1), width)
    im = from_unsigned((a >> 16) & ((1 << width) - 1), width)
    last = (a >> 32) & 1
    return re, im, last


def numerical_metrics(run_dir: pathlib.Path, cfg: FFTConfig, n_skipped_frames: int = 0) -> dict:
    """Python-side check of the RTL output dump plus error statistics
    against the float FFT (input-LSB units)."""
    from analyze_error import error_metrics
    out = run_dir / "rtl_out.hex"
    exp = run_dir / "vec" / "exp.hex"
    if not out.exists() or out.stat().st_size == 0:
        return {}
    rr, ri, rl = read_hex_beats(out, cfg.out_width)
    er, ei, el = read_hex_beats(exp, cfg.out_width)
    ref = np.load(run_dir / "vec" / "ref.npz")
    n = cfg.n
    res = {}
    if n_skipped_frames == 0 and len(rr) == len(er):
        res["python_bitexact"] = bool(np.array_equal(rr, er) and np.array_equal(ri, ei)
                                      and np.array_equal(rl, el))
        shifts = ref["shifts"]
        X = ref["ref_float"]
        y = (rr + 1j * ri).reshape(-1, n)
        scale = np.array([float(1 << (cfg.n_scaled + int(s))) for s in shifts])[:, None]
        m = error_metrics((y * scale).ravel(), X.ravel())
        res.update({k: m[k] for k in ("max_abs_error", "mean_abs_error", "rms_error",
                                      "snr_db", "max_rel_error")})
        # full-width core output (before the output scaler) vs float
        core = ref["core_out"]
        mc = error_metrics((core * float(1 << cfg.n_scaled)).ravel(), X.ravel())
        res["core_snr_db"] = mc["snr_db"]
        res["core_max_abs_error"] = mc["max_abs_error"]
    return res
