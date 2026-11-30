"""Shared helpers for running Vivado xsim (xvlog / xelab / xsim / xcrg) from sdram_ctrl scripts.

xsim must run with the user's normal HOME: the Vivado 2026.1 simulator licence check reads it,
and a redirected HOME fails with "Could not obtain the necessary license for Simulator"
(found in Phase 0, docs/uvm_qualification.md). All outputs stay in the build directory given.

Every tool runs in its own systemd user scope with a memory ceiling (SDRAM_MEM_GB, default 3 GB, no
swap) and a wall-clock limit (SDRAM_TIMEOUT_S, default 1800 s): a runaway simulation is killed alone
instead of exhausting the laptop's 13 GB (an unbounded x32 run did that once, 2026-10-30). All the scopes
sit in one slice whose total is capped too (SDRAM_TOTAL_GB, default 5 GB): twelve parallel jobs at 3 GB each
could otherwise ask for 36 GB, and the desktop session itself needs 3-4 GB plus page cache (a 7 GB cap still
ran the laptop out of memory, 2026-10-30). A job also waits to start while less than SDRAM_FREE_GB (default
4 GB) is free system-wide, so memory pressure delays work instead of killing it.

Parallelism is set by memory on this laptop, not by its core count. Each tool RESERVES memory before it
starts (run(..., est_gb)): the caller's estimate of its peak, by default 2 GB. A tool starts only while the
reservations of everything running, its own included, fit in the slice minus a 0.5 GB margin; at most
SDRAM_MAX_SIMS (default 4) run at once in any case. run_uvm.py estimates each run from its last measured
peak. Why: simulations differ by a factor of three, and a fixed job count either wastes the machine or, as
on 2026-10-30, lets four large runs fill the slice so the kernel kills one, which the desktop reports to
the user.

Which peak: run() measures the resident peak itself (ru_maxrss, info["rss_mb"]): the largest process of
the tool, which agrees with sampling /proc. The figure xsim prints ("Simulation Memory Usage ... Peak: N KB")
is not that: on long runs it was 1.15-1.3 times the kernel's resident peak, on short ones lower (there the
xsim launcher, about 0.66 GB resident, is the largest process). A run's charge to the slice measured
about 0.14 GB above its kernel's resident peak (2026-10-30, one 1.63 GB run sampled through its cgroup).
"""

import fcntl
import os
import re
import subprocess
import threading
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
VIVADO_BIN = Path(os.environ.get("VIVADO_BIN", os.path.expanduser("~/Vivado/2026.1/Vivado/bin")))
# at most 12 cores, numbered from 0 (the development laptop kept its last 4 free); SDRAM_CPUS overrides
CPUS = os.environ.get("SDRAM_CPUS") or f"0-{min(os.cpu_count() or 1, 12) - 1}"


def cpu_set(spec=None):
    """A taskset list such as "0-3,8" as a set of core numbers (for os.sched_setaffinity)."""
    out = set()
    for part in (spec or CPUS).split(","):
        lo, _, hi = part.partition("-")
        out.update(range(int(lo), int(hi or lo) + 1))
    return out


MEM_GB = os.environ.get("SDRAM_MEM_GB", "3")
TIMEOUT_S = os.environ.get("SDRAM_TIMEOUT_S", "1800")
TOTAL_GB = os.environ.get("SDRAM_TOTAL_GB", "5")
FREE_GB = float(os.environ.get("SDRAM_FREE_GB", "4"))
MAX_SIMS = int(os.environ.get("SDRAM_MAX_SIMS", "4"))
DEFAULT_EST_GB = 2.0
# No file a tool writes may exceed this (its log above all): a runaway that prints every cycle stops at once
# (SIGXFSZ) instead of growing until the memory ceiling kills it (one mutant run wrote a 961 MB log, 2026-10-30)
LOG_MB = int(os.environ.get("SDRAM_LOG_MB", "500"))
_res = threading.Condition()
_reserved = [0.0, 0]                    # GB reserved, tools running
SLICE = "eecore-sim.slice"
_slice_lock = threading.Lock()
_slice_set = False
_launch_lock = threading.Lock()
LAUNCH_LOCK = ROOT / "build" / ".launch.lock"


def _slice():
    """Cap the slice every job runs in (a runtime-only property: gone at the next login)."""
    global _slice_set
    with _slice_lock:
        if not _slice_set:
            subprocess.run(["systemctl", "--user", "set-property", "--runtime", SLICE, f"MemoryMax={TOTAL_GB}G",
                            "MemorySwapMax=0"], check=True)
            _slice_set = True


def mem_available_gb():
    for ln in Path("/proc/meminfo").read_text().splitlines():
        if ln.startswith("MemAvailable:"):
            return int(ln.split()[1]) / 2**20
    return 0.0


def _wait_for_memory():
    """Start one job at a time, and only with FREE_GB free; the pause lets the last one grow first.
    The lock file makes this hold across processes too (two regression scripts at once): three xsim
    started within 3 s of each other from two scripts failed their licence check ("Could not obtain
    the necessary license for Simulator", 2026-10-30); started 1.5 s apart they do not."""
    with _launch_lock:
        LAUNCH_LOCK.parent.mkdir(parents=True, exist_ok=True)
        with open(LAUNCH_LOCK, "w") as lk:
            fcntl.flock(lk, fcntl.LOCK_EX)
            while mem_available_gb() < FREE_GB:
                time.sleep(2)
            time.sleep(1.5)


def tool(name):
    return str(VIVADO_BIN / name)


def run(cmd, cwd, log, est_gb=None, info=None):
    """Run one tool at nice 19 on the allowed cores, memory- and time-limited; the log gets stdout and
    stderr. est_gb: expected peak memory (reserved until the tool ends). info: a dict that receives
    rss_mb, the largest resident set of any process of the tool (the kernel's ru_maxrss over the
    process tree). Return code 124 = timed out; 137 / -9 = killed (memory ceiling)."""
    _slice()
    budget = float(TOTAL_GB) - 0.5
    est = min(float(est_gb or DEFAULT_EST_GB), budget)
    with _res:
        while _reserved[1] > 0 and (_reserved[0] + est > budget or _reserved[1] >= MAX_SIMS):
            _res.wait()
        _reserved[0] += est
        _reserved[1] += 1
    try:
        return _run_limited(cmd, cwd, log, info)
    finally:
        with _res:
            _reserved[0] -= est
            _reserved[1] -= 1
            _res.notify_all()


def _run_limited(cmd, cwd, log, info=None):
    _wait_for_memory()
    full = ["timeout", "-s", "KILL", TIMEOUT_S, "systemd-run", "--user", "--scope", "-q", f"--slice={SLICE}",
            "-p", f"MemoryMax={MEM_GB}G", "-p", "MemorySwapMax=0", "prlimit", f"--fsize={LOG_MB << 20}",
            "nice", "-n", "19", "taskset", "-c", CPUS] + \
        [str(c) for c in cmd]
    with open(Path(cwd) / log, "w") as f:
        p = subprocess.Popen(full, cwd=cwd, stdout=f, stderr=subprocess.STDOUT)
        # wait4, not wait: its rusage covers the tool's whole process tree (every level of timeout ->
        # scope -> prlimit -> nice -> taskset -> xsim -> xsimk waits for its child), so ru_maxrss is
        # the resident peak of the largest process, in KB
        _, status, ru = os.wait4(p.pid, 0)
        p.returncode = os.waitstatus_to_exitcode(status)
        if info is not None:
            info["rss_mb"] = ru.ru_maxrss // 1024
        return p.returncode


def version():
    out = subprocess.run([tool("xsim"), "-version"], capture_output=True, text=True).stdout
    m = re.search(r"v(\d{4}\.\d+)", out)
    return m.group(1) if m else out.strip()


def uvm_version():
    """The bundled UVM library version, from its source directory name."""
    base = VIVADO_BIN.parent / "data" / "system_verilog"
    found = sorted(p.name for p in base.glob("uvm_*"))
    return found[-1].replace("uvm_", "") if found else "unknown"
