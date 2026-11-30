"""Shared helpers for the rv_debug scripts: Verilator builds of the benches, OpenOCD / GDB launch.

Builds run with cwd = rv_debug and relative paths only, and make's CURDIR is overridden, because make
cannot handle the space in ".../EE Core/..." (Phase 0 note, rv_fft_soc/scripts/soclib.py does the same).
Every heavy process runs at nice 19 on at most 12 cores (CPUS; 0-11 here, DBG_CPUS overrides) inside a memory-capped systemd scope.
"""

import os
import pathlib
import shutil
import socket
import subprocess
import sys
import time

ROOT = pathlib.Path(__file__).resolve().parents[1]           # rv_debug
TMP = ROOT.parent
BUILD = ROOT / "build"
RESULTS = ROOT / "results"
OPENOCD = pathlib.Path.home() / "eda/xpack-openocd-0.12.0-7/bin/openocd"
GDB = TMP / "toolchains/xpack-riscv-none-elf-gcc-15.2.0-1/bin/riscv-none-elf-gdb"

AFIFO = ["../async_fifo/rtl/" + f for f in ("gray_pkg.sv", "cdc_sync.sv", "fifo_mem.sv", "wptr_full.sv",
                                            "rptr_empty.sv", "async_fifo.sv", "rst_sync.sv")]
DEBUG_RTL = AFIFO + ["rtl/jtag_tap.sv", "rtl/dtm.sv", "rtl/dmi_cdc.sv", "rtl/dm_top.sv", "rtl/sba_router.sv",
                     "rtl/rv_debug_top.sv"]

BENCHES = {
    # OpenOCD over remote_bitbang: debug block + stub hart + memory models (C++ main)
    "tb_dm_rbb": {"files": DEBUG_RTL + ["tb/hart_stub.sv", "tb/tb_dm_rbb.sv"], "main": "tb/rbb_main.cpp"},
    # self-checking unit benches (--binary --timing)
    "tb_dm": {"files": DEBUG_RTL + ["tb/hart_stub.sv", "tb/tb_dm_rbb.sv", "tb/tb_dm.sv"]},
}

CPUS = os.environ.get("DBG_CPUS") or f"0-{min(os.cpu_count() or 1, 12) - 1}"   # at most 12 cores, numbered from 0
PREFIX = ["nice", "-n", "19", "taskset", "-c", CPUS]


def scope(mem_gb):
    """Run inside a memory-capped user scope (laptop memory rule)."""
    if shutil.which("systemd-run"):
        return ["systemd-run", "--user", "--scope", "-q", "-p", f"MemoryMax={mem_gb}G", "-p", "MemorySwapMax=0"]
    return []


def build(bench, params=None, defines=None, tag=None, extra_files=None, mem_gb=3, overrides=None):
    """overrides maps a file of the bench's list to a replacement (a mutant), relative to rv_debug or absolute"""
    params = params or {}
    defines = defines or {}
    spec = BENCHES[bench]
    name = tag or bench + "".join(f"_{k}{v}" for k, v in sorted(params.items()))
    mdir = BUILD / name
    exe = mdir / "sim_tb"
    overrides = overrides or {}
    files = [str(pathlib.Path(overrides[f]).resolve().relative_to(ROOT, walk_up=True)) if f in overrides else f
             for f in spec["files"]] + list(extra_files or [])
    srcs = [ROOT / f for f in files] + ([ROOT / spec["main"]] if "main" in spec else [])
    newest = max(f.stat().st_mtime for f in srcs)
    if exe.exists() and exe.stat().st_mtime > newest:
        return exe
    mdir.mkdir(parents=True, exist_ok=True)
    rel = str(mdir.relative_to(ROOT))
    common = ["--timescale", "1ns/1ps", "-Wno-fatal", "-Wno-lint", "-Wno-style", "--assert", "--top-module", bench,
              "--Mdir", rel, "-o", "sim_tb", "-j", "4", "-MAKEFLAGS", "CURDIR=obj",
              *[f"-G{k}={v}" for k, v in params.items()], *[f"+define+{k}={v}" for k, v in defines.items()]]
    if "main" in spec:
        wrapper = mdir / "main_wrap.cpp"
        wrapper.write_text(f'#define TOP_CLASS V{bench}\n#define TOP_HEADER "V{bench}.h"\n'
                           f'#include "{(ROOT / spec["main"]).as_posix()}"\n')
        cmd = ["verilator", "--cc", "--exe", "--build", "-O3", *common, str(wrapper.relative_to(ROOT)), *files]
    else:
        cmd = ["verilator", "--binary", "--timing", *common, *files]
    r = subprocess.run(PREFIX + cmd, cwd=ROOT, capture_output=True, text=True)
    if r.returncode or not exe.exists():
        sys.exit(f"build of {name} failed:\n{r.stdout[-4000:]}\n{r.stderr[-4000:]}")
    return exe


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


def wait_port(port, timeout=30):
    t0 = time.time()
    while time.time() - t0 < timeout:
        try:
            socket.create_connection(("127.0.0.1", port), timeout=1).close()
            return True
        except OSError:
            time.sleep(0.1)
    return False


def start_rbb(exe, port, log, args=(), mem_gb=3):
    """Start a remote_bitbang bench; returns the Popen once it listens (it accepts one client)."""
    f = open(log, "w")
    p = subprocess.Popen(scope(mem_gb) + PREFIX + [str(exe), "--port", str(port), *args], stdout=f,
                         stderr=subprocess.STDOUT, cwd=ROOT)
    t0 = time.time()
    while time.time() - t0 < 30:
        if "RBB listening" in pathlib.Path(log).read_text():
            return p
        if p.poll() is not None:
            break
        time.sleep(0.1)
    raise RuntimeError(f"bench did not start: {pathlib.Path(log).read_text()[-2000:]}")


def openocd_cmd(cfg, port, extra=()):
    return PREFIX + [str(OPENOCD), "-c", f"set RBB_PORT {port}", "-f", str(cfg), *extra]
