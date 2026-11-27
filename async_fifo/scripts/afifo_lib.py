#!/usr/bin/env python3
"""afifo_lib.py -- shared helpers for the async FIFO scripts.

Builds Verilator binaries of the harness (one per DUT configuration, cached
by a hash of the parameters and source files), runs them with plusargs, and
defines the shared experiment matrices:

  PARAM_CONFIGS  data/address-width configurations (plan §4)
  CLOCK_MATRIX   write/read clock pairs (plan §4; Project 3 reuses it)
  PROFILES       traffic profiles (fifo_types_pkg::profile_e)

Every script imports these so the same names and seeds appear in every
JSON file. Paths are relative to the repository root.
"""

from __future__ import annotations

import hashlib
import json
import os
import pathlib
import subprocess
import sys
import time

ROOT = pathlib.Path(__file__).resolve().parent.parent
SIM = ROOT / "sim"
BUILD = SIM / "build"
RESULTS = ROOT / "results"
TOOLS_ENV = ROOT.parent / "tools_env.sh"

# --------------------------------------------------------------------------
# Experiment matrices
# --------------------------------------------------------------------------

# name -> (DATA_WIDTH, ADDR_WIDTH, SYNC_STAGES, EN_LEVEL, DUT_KIND)
PARAM_CONFIGS = {
    "d8_a2": (8, 2, 2, 1, 0),        # smallest practical
    "d16_a3": (16, 3, 2, 1, 0),
    "d32_a4": (32, 4, 2, 1, 0),      # baseline
    "d33_a2": (33, 2, 2, 1, 0),      # Project 3 control-channel FIFOs
    "d64_a5": (64, 5, 2, 1, 0),
    "d33_a8": (33, 8, 2, 1, 0),      # Project 3 result FIFO
    "d128_a6": (128, 6, 2, 1, 0),    # larger
    "d32_a4_s3": (32, 4, 3, 1, 0),   # 3-stage synchronizers
    "d32_a4_nolvl": (32, 4, 2, 0, 0),  # EN_LEVEL = 0 tie-off path
    "d8_a1": (8, 1, 2, 1, 0),        # depth 2: the ADDR_WIDTH = 1 full-compare branch
    "axis_d33_a8": (33, 8, 2, 1, 1),  # axis_async_fifo, Project 3 stream FIFOs
    "axis_d33_a2": (33, 2, 2, 1, 1),  # axis_async_fifo, Project 3 AXI4-Lite CDC FIFOs
}

# name -> (write period ps, read period ps, description)
CLOCK_MATRIX = {
    "w5_r11": (5000, 11000, "fast write, prime ratio"),
    "w7_r11": (7000, 11000, "moderate, prime ratio"),
    "w7_r13": (7000, 13000, "moderate, prime ratio"),
    "w10_r20": (10000, 20000, "integer ratio"),
    "w11_r7": (11000, 7000, "read faster"),
    "w13_r7": (13000, 7000, "read faster"),
    "w20_r10": (20000, 10000, "read faster, integer ratio"),
    "w100M_r10M": (10000, 100000, "very fast write (100 MHz / 10 MHz)"),
    "w10M_r100M": (100000, 10000, "very fast read (10 MHz / 100 MHz)"),
    "w100M_r99M5": (10000, 10050, "near-equal 100 MHz / 99.5 MHz (period 10.050 ns)"),
    "w133M_r37M": (7519, 27027, "high prime ratio 133 MHz / 37 MHz (periods 7.519 / 27.027 ns)"),
}

PROFILES = {
    1: "burst",
    2: "alternate",
    3: "write_heavy",
    4: "read_heavy",
    5: "balanced",
    6: "long_idle",
    7: "fill_drain",
    8: "random_reset",
    10: "mix",
}

DUT_KINDS = {0: "async_fifo", 1: "axis_async_fifo", 2: "skewed_gray_cdc",
             3: "broken_binary_cdc", 4: "broken_sync_cdc"}

TB_FILES = (SIM / "files_tb.f")
RTL_FILES = (SIM / "files_rtl.f")


def tool_env() -> dict:
    """Environment with the oss-cad-suite and Vivado paths appended (tools_env.sh)."""
    env = dict(os.environ)
    if TOOLS_ENV.exists():
        out = subprocess.run(["bash", "-c", f". '{TOOLS_ENV}' && printf '%s\\n%s' \"$PATH\" \"$SKY130_LIB\""],
                             capture_output=True, text=True)
        if out.returncode == 0 and out.stdout:
            path, _, lib = out.stdout.partition("\n")
            env["PATH"] = path
            if lib:
                env.setdefault("SKY130_LIB", lib)
    return env


def tool_versions() -> dict:
    env = tool_env()
    v = {}
    for name, cmd in (("verilator", ["verilator", "--version"]),
                      ("iverilog", ["iverilog", "-V"]),
                      ("yosys", ["yosys", "-V"])):
        try:
            r = subprocess.run(cmd, capture_output=True, text=True, env=env, timeout=30)
            v[name] = (r.stdout or r.stderr).splitlines()[0].strip()
        except Exception:  # noqa: BLE001 -- tool absent is recorded, not fatal
            v[name] = "unavailable"
    v["python"] = sys.version.split()[0]
    return v


def file_list(f: pathlib.Path) -> list[str]:
    return [ln.strip() for ln in f.read_text().splitlines() if ln.strip() and not ln.startswith("#")]


def _src_digest(files: list[str]) -> str:
    h = hashlib.sha1()
    for rel in files:
        p = (SIM / rel).resolve()
        h.update(rel.encode())
        h.update(p.read_bytes())
    return h.hexdigest()[:10]


def build(top: str, params: dict, trace: bool = False, quiet: bool = True,
          flist: pathlib.Path | None = None, tag_prefix: str = "") -> pathlib.Path:
    """Build (or reuse) a Verilator binary of `top` with -G params; return its path.

    flist overrides the harness file list (paths relative to sim/), e.g. for
    mutated RTL copies.
    """
    flist = flist or TB_FILES
    files = file_list(flist)
    key = json.dumps({"top": top, "params": params, "trace": trace, "flist": str(flist),
                      "src": _src_digest(files)}, sort_keys=True)
    tag = hashlib.sha1(key.encode()).hexdigest()[:12]
    name = tag_prefix + f"{top}_" + "_".join(f"{k}{v}" for k, v in sorted(params.items())) + f"_{tag}"
    d = BUILD / name
    exe = d / "sim"
    if exe.exists():
        return exe
    d.mkdir(parents=True, exist_ok=True)
    gargs = [f"-G{k}={v}" for k, v in sorted(params.items())]
    cmd = ["verilator", "--binary", "-j", "8", "--timing", "--assert",
           "-Wno-fatal", "-Wno-lint", "-Wno-style", "-Wno-INITIALDLY",
           "--timescale", "1ns/100fs", "--top-module", top,
           "-Mdir", str(d.relative_to(SIM)), "-o", "sim",
           # Verilator's makefiles refuse paths with spaces; CURDIR is only used
           # by that check (same workaround as fft_amba)
           "-MAKEFLAGS", "CURDIR=obj",
           *(["--trace"] if trace else []), *gargs, "-f", str(flist.relative_to(SIM))]
    t0 = time.time()
    r = subprocess.run(cmd, cwd=SIM, capture_output=True, text=True, env=tool_env())
    (d / "build.log").write_text(" ".join(cmd) + "\n\n" + r.stdout + r.stderr)
    if r.returncode != 0 or not exe.exists():
        raise RuntimeError(f"build failed for {name}; see {d / 'build.log'}")
    if not quiet:
        print(f"built {name} in {time.time() - t0:.1f} s", flush=True)
    return exe


def run(exe: pathlib.Path, plusargs: dict, json_out: pathlib.Path, log_out: pathlib.Path,
        timeout: float = 1800) -> dict:
    """Run a harness binary; return the parsed JSON summary (plus run metadata)."""
    seed = plusargs.get("SEED", 1)
    args = [str(exe), f"+verilator+seed+{seed}"]
    for k, v in plusargs.items():
        args.append(f"+{k}" if v is True else f"+{k}={v}")
    args.append(f"+JSON={json_out}")
    json_out.parent.mkdir(parents=True, exist_ok=True)
    t0 = time.time()
    try:
        r = subprocess.run(args, capture_output=True, text=True, timeout=timeout)
        rc, out = r.returncode, r.stdout + r.stderr
    except subprocess.TimeoutExpired as e:
        rc, out = -9, (e.stdout or b"").decode(errors="replace") + "\nTIMEOUT\n"
    wall = time.time() - t0
    log_out.write_text(" ".join(args) + "\n\n" + out)
    try:
        d = json.loads(json_out.read_text())
    except Exception:  # noqa: BLE001 -- a crashed run is reported as FAIL
        d = {"schema": "rtl-regression-v1", "project": "async_fifo", "result": "FAIL",
             "error": "no JSON summary (crash or timeout)"}
    d["wall_s"] = round(wall, 3)
    d["returncode"] = rc
    if rc != 0:
        d["result"] = "FAIL"
    return d


def write_json(path: pathlib.Path, obj) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(obj, indent=1) + "\n")
