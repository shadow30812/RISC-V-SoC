"""Shared helpers for the rv_fft_soc scripts: builds, runs, JSON records.

Benches are compiled with Verilator 5 (--binary --timing --assert), as in
Projects 1 and 2. A bench prints one "STATS k=v ..." line and "RESULT: PASS" or
"RESULT: FAIL"; run records follow the rtl-regression-v1 schema of
deps/async_fifo/docs/interface.md section 7.
"""

import hashlib
import json
import os
import pathlib
import re
import subprocess
import sys
import time

ROOT = pathlib.Path(__file__).resolve().parents[1]
DEPS = ROOT / "deps"
BUILD = ROOT / "sim" / "build"
RESULTS = ROOT / "results"

# Core configuration of the SoC (Project 4, Phase G; Project 5 adds the *_dma ones), chosen with $SOC_CORE:
#   v1    RV32I v1.1 behaviour (TRAP_MODE "halt"), firmware -march=rv32i: the published v1.0 SoC
#   v2    v2.0 core, precise traps and interrupts, CLINT, bus errors trap   -march=rv32i_zicsr
#   v2m   v2 plus the M extension                                            -march=rv32im_zicsr
#   v2mc  v2 plus M and C                                                    -march=rv32imc_zicsr
# "params" go to the system benches (tb_soc -> soc_top, tb_cpu_bus -> rv32i_core); the unit benches
# have no core. A configuration other than v1 builds into sim/build/core_<name>/ and writes its
# results to results/core_<name>/, so the published v1 results are never overwritten.
CORES = {
    "v1": {"params": {}, "march": "rv32i", "traps": False},
    "v2": {"params": {"PRECISE": 1}, "march": "rv32i_zicsr", "traps": True},
    "v2m": {"params": {"PRECISE": 1, "EN_M": 1}, "march": "rv32im_zicsr", "traps": True},
    "v2mc": {"params": {"PRECISE": 1, "EN_M": 1, "EN_C": 1}, "march": "rv32imc_zicsr", "traps": True},
    # Project 5 (rv_fft_soc v2.0): v2m plus the DMA, the interrupt controller and the stream routers;
    # the three D-cache coherency builds (docs/dma_design.md sections 4.2-4.3)
    "v2m_dma": {"params": {"PRECISE": 1, "EN_M": 1, "EN_DMA": 1}, "march": "rv32im_zicsr", "traps": True,
                "dma": True},
    "v2m_dma_sw": {"params": {"PRECISE": 1, "EN_M": 1, "EN_DMA": 1, "DMA_COHERENCY": '"software"'},
                   "march": "rv32im_zicsr", "traps": True, "dma": True, "cflags": ["-DDMA_SW_COHERENCY"]},
    "v2m_dma_nocoh": {"params": {"PRECISE": 1, "EN_M": 1, "EN_DMA": 1, "DMA_COHERENCY": '"none"'},
                      "march": "rv32im_zicsr", "traps": True, "dma": True},
    # Project 6 (rv_fft_soc v2.1): v2m_dma plus kf_accel and, in the system bench, the plant
    # (docs/kf_integration.md)
    "v2m_kf": {"params": {"PRECISE": 1, "EN_M": 1, "EN_DMA": 1, "EN_KF": 1}, "march": "rv32im_zicsr", "traps": True,
               "dma": True, "kf": True},
    # Project 7 (rv_fft_soc v2.2): v2m_kf plus the crossbar, the CPU window and the SDRAM controller, x16 / -6A
    # (docs/sdram_integration.md); x32 / -7E is the same core with SDRAM_DQ / SDRAM_GRADE set per test
    "v2m_sdram": {"params": {"PRECISE": 1, "EN_M": 1, "EN_DMA": 1, "EN_KF": 1, "EN_SDRAM": 1},
                  "march": "rv32im_zicsr", "traps": True, "dma": True, "kf": True, "sdram": True},
    # Project 8 (rv_fft_soc v2.3): v2m_sdram plus JTAG debug (deps/rv_debug: TAP, DTM, DMI crossing, debug
    # module, system bus access; RV32IMC_Zicsr v2.2 debug mode)
    "v2m_sdram_dbg": {"params": {"PRECISE": 1, "EN_M": 1, "EN_DMA": 1, "EN_KF": 1, "EN_SDRAM": 1, "EN_DEBUG": 1},
                      "march": "rv32im_zicsr", "traps": True, "dma": True, "kf": True, "sdram": True,
                      "debug": True},
    # v2m plus debug only (no DMA: the debugger is the data-RAM port's only master)
    "v2m_dbg": {"params": {"PRECISE": 1, "EN_M": 1, "EN_DEBUG": 1}, "march": "rv32im_zicsr", "traps": True,
                "debug": True},
}
CORE = os.environ.get("SOC_CORE", "v1")
if CORE not in CORES:
    sys.exit(f"SOC_CORE={CORE}: not one of {', '.join(CORES)}")
CORE_BENCHES = ("tb_soc", "tb_cpu_bus")
if CORE != "v1":
    BUILD = BUILD / f"core_{CORE}"
    RESULTS = RESULTS / f"core_{CORE}"
    RESULTS.mkdir(parents=True, exist_ok=True)

# Simulation-only support code shared by every bench (one sva_pkg: upstream_notes N12)
SVA_COMMON = ["deps/async_fifo/tb/sva/sva_pkg.sv", "deps/fft_amba/tb/assertions/axil_protocol_sva.sv"]

# RV32I v1.1 core (Verilog-2001) without the legacy top, and the legacy SPI master
RV32I_CORE = sorted(f"deps/rv32imc_zicsr/src/{p.name}" for p in (DEPS / "rv32imc_zicsr" / "src").glob("*.v") if p.name != "system.v")
SPI_MASTER = [f"deps/rv32imc_zicsr/RV32I.srcs/sources_1/imports/src/{f}" for f in ("core.v", "fifo.v", "top.v")]

# Project 1 FIFO RTL (package first) and its checkers with their binds
AFIFO_RTL = [f"deps/async_fifo/rtl/{f}" for f in ("gray_pkg.sv", "cdc_sync.sv", "fifo_mem.sv", "wptr_full.sv",
                                                  "rptr_empty.sv", "async_fifo.sv", "axis_async_fifo.sv",
                                                  "rst_sync.sv")]
AFIFO_SVA = [f"deps/async_fifo/tb/sva/{f}" for f in ("sva_stats_pkg.sv", "axis_protocol_sva.sv", "gray_chk_sva.sv",
                                                     "async_fifo_sva.sv", "rst_sync_sva.sv", "fifo_binds.sv")]

# Project 2 FFT RTL in synthesis order (deps/fft_amba/synth/files.f) and its design checkers
FFT_RTL = ["deps/fft_amba/" + ln.strip() for ln in (DEPS / "fft_amba" / "synth" / "files.f").read_text().splitlines()
           if ln.strip()]
FFT_SVA = ["deps/fft_amba/tb/assertions/fft_design_sva.sv", "deps/fft_amba/tb/assertions/fft_binds.sv"]
# Project 6 (v2.1): kf_accel v1.0 and the subsystem around it. Its stream FIFOs are Project 2's
# sync_fifo, which FFT_RTL already lists (deps/fft_amba/synth/files.f).
KF_RTL = ["deps/kf_accel/rtl/kf_arith.sv", "deps/kf_accel/rtl/kf_core.sv", "deps/kf_accel/rtl/kf_top.sv",
          "rtl/kf_subsys.sv"]
# Project 7 (v2.2): sdram_ctrl v1.0 (package first; its CSR front end is Project 2's axi_lite_slave, which FFT_RTL
# already lists), the crossbar and the CPU window bridge
SDRAM_RTL = [f"deps/sdram_ctrl/rtl/{f}" for f in ("sdram_pkg.sv", "addr_map.sv", "sdram_timing.sv", "init_seq.sv",
                                                  "refresh_ctrl.sv", "sdram_phy.sv", "sdram_backend.sv",
                                                  "sdram_front.sv", "sdram_sched.sv", "perf_counters.sv",
                                                  "sdram_csr.sv", "sdram_ctrl_top.sv")]
XBAR_RTL = ["rtl/axi4_xbar.sv", "rtl/axil2axi4.sv"]
# Project 8 (v2.3): the debug block (deps/rv_debug; its async FIFO and rst_sync are AFIFO_RTL's) and the arbiters
DEBUG_RTL = [f"deps/rv_debug/rtl/{f}" for f in ("jtag_tap.sv", "dtm.sv", "dmi_cdc.sv", "dm_top.sv", "sba_router.sv",
                                                "rv_debug_top.sv")] + ["rtl/axil_arb2.sv", "rtl/axi4_arb2.sv"]
SOC_RTL = ["rtl/mmio2axil.sv", "rtl/axil_interconnect.sv", "rtl/axil_spi.sv", "rtl/axil_timer.sv",
           "rtl/axil2axis_tx.sv", "rtl/axis2axil_rx.sv", "rtl/axil_cdc.sv", "rtl/axil_clint.sv",
           "rtl/axil_intc.sv", "rtl/axis_route.sv", "rtl/axi4_dma.sv"] + KF_RTL + SDRAM_RTL + XBAR_RTL + DEBUG_RTL + \
          ["rtl/soc_top.sv"]

BENCHES = {
    "tb_soc": {
        "files": SVA_COMMON + AFIFO_RTL + AFIFO_SVA + RV32I_CORE + SPI_MASTER + FFT_RTL + FFT_SVA + SOC_RTL + [
            "tb/plant_io.sv", "deps/sdram_ctrl/dv/tb/sdram_model.sv", "tb/sva/mmio2axil_sva.sv",
            "tb/sva/axi4_protocol_sva.sv", "tb/sva/soc_binds.sv", "tb/tb_soc.sv", "deps/rv_debug/tb/rbb_dpi.c"],
    },
    "tb_axil_cdc": {
        "files": SVA_COMMON + AFIFO_RTL + AFIFO_SVA + [
            "deps/fft_amba/rtl/axi_lite_slave.sv", "rtl/axil_cdc.sv", "tb/unit/tb_axil_cdc.sv"],
    },
    "tb_stream_ports": {
        "files": SVA_COMMON + AFIFO_RTL + AFIFO_SVA + [
            "deps/fft_amba/rtl/axi_lite_slave.sv", "rtl/axil2axis_tx.sv", "rtl/axis2axil_rx.sv",
            "tb/unit/tb_stream_ports.sv"],
    },
    "tb_cpu_bus": {
        "files": SVA_COMMON + RV32I_CORE + SPI_MASTER + [
            "deps/async_fifo/rtl/rst_sync.sv", "deps/fft_amba/rtl/axi_lite_slave.sv",
            "rtl/mmio2axil.sv", "rtl/axil_interconnect.sv", "rtl/axil_spi.sv", "rtl/axil_timer.sv",
            "tb/sva/mmio2axil_sva.sv", "tb/unit/axil_mem_slave.sv", "tb/tb_cpu_bus.sv"],
    },
    "tb_axil_interconnect": {
        "files": SVA_COMMON + ["rtl/axil_interconnect.sv", "tb/unit/axil_mem_slave.sv",
                               "tb/unit/tb_axil_interconnect.sv"],
    },
    "tb_axil_clint": {
        "files": SVA_COMMON + ["deps/fft_amba/rtl/axi_lite_slave.sv", "rtl/axil_clint.sv", "tb/unit/tb_axil_clint.sv"],
    },
    "tb_dma_ram_port": {
        "files": SVA_COMMON + RV32I_CORE + ["tb/sva/axi4_protocol_sva.sv", "tb/unit/tb_dma_ram_port.sv"],
    },
    "tb_axi4_dma": {
        "files": SVA_COMMON + ["deps/async_fifo/tb/sva/axis_protocol_sva.sv", "deps/fft_amba/rtl/axi_lite_slave.sv",
                               "rtl/axi4_dma.sv", "tb/sva/axi4_protocol_sva.sv", "tb/unit/tb_axi4_dma.sv"],
    },
    "tb_intc_route": {
        "files": SVA_COMMON + ["deps/async_fifo/tb/sva/axis_protocol_sva.sv", "deps/fft_amba/rtl/axi_lite_slave.sv",
                               "rtl/axil_intc.sv", "rtl/axis_route.sv", "tb/unit/tb_intc_route.sv"],
    },
    "tb_mmio2axil": {
        "files": SVA_COMMON + ["rtl/mmio2axil.sv", "fault_injection/mmio2axil_double_issue.sv",
                               "tb/sva/mmio2axil_sva.sv", "tb/unit/tb_mmio2axil.sv"],
    },
}


def tool_versions():
    out = {}
    for name, cmd in (("verilator", ["verilator", "--version"]), ("python", [sys.executable, "--version"])):
        try:
            out[name] = subprocess.run(cmd, capture_output=True, text=True).stdout.strip()
        except OSError:
            out[name] = None
    return out


SOURCE_DIRS = ("rtl", "src", "tb", "fault_injection", "sw")


def upstream_state():
    """What each deps/ entry points at: git commit (+dirty flag) or a content hash."""
    st = {}
    for d in sorted(DEPS.iterdir()):
        if not d.is_dir():
            continue
        r = subprocess.run(["git", "-C", str(d), "rev-parse", "--short", "HEAD"], capture_output=True, text=True)
        if r.returncode == 0:
            # only the source directories the SoC uses
            dirty = subprocess.run(["git", "-C", str(d), "status", "--porcelain", "--untracked-files=no", "--",
                                    *[s for s in SOURCE_DIRS if (d / s).exists()]],
                                   capture_output=True, text=True).stdout.strip() != ""
            st[d.name] = r.stdout.strip() + ("+dirty" if dirty else "")
        else:
            # the RTL directory: rtl/*.sv (async_fifo, fft_amba) or, if there is
            # none, src/*.v (rv32i; before this fallback its hash was that of no file)
            files = sorted((d / "rtl").glob("*.sv")) or sorted((d / "src").glob("*.v"))
            h = hashlib.sha256()
            for f in files:
                h.update(f.read_bytes())
            st[d.name] = ("rtl" if (d / "rtl").is_dir() and files and files[0].parent.name == "rtl" else "src") + \
                "-sha256:" + h.hexdigest()[:16]
    return st


def build(bench, params=None, tag=None, overrides=None, defines=None, extra_files=None):
    """Compile a bench; params is a dict of top-level parameters, overrides maps a
    file of the bench's list to a replacement (e.g. a mutant), defines are
    +define+ macros, extra_files are appended. Returns the executable."""
    params = params or {}
    if bench in CORE_BENCHES:
        params = {**CORES[CORE]["params"], **params}
    overrides = overrides or {}
    defines = defines or {}
    if bench == "tb_soc" and CORES[CORE].get("kf"):
        defines = {"SOC_PLANT_IO": 1, **defines}     # the plant on slave 11 (simulation only)
    extra_files = extra_files or []
    # (a string parameter's quotes are not part of the directory name: make cannot handle them)
    name = tag or bench + "".join(f"_{k}{str(v).strip(chr(34))}" for k, v in sorted(params.items()))
    mdir = BUILD / name
    exe = mdir / "sim_tb"
    files = [str(pathlib.Path(overrides[f]).relative_to(ROOT)) if f in overrides else f
             for f in BENCHES[bench]["files"]] + list(extra_files)
    srcs = [ROOT / f for f in files]
    newest = max(f.stat().st_mtime for f in srcs)
    if exe.exists() and exe.stat().st_mtime > newest:
        return exe
    mdir.mkdir(parents=True, exist_ok=True)
    cmd = ["verilator", "--binary", "--timing", "--assert", "--timescale", "1ns/1ps", "-Wno-fatal", "-Wno-lint",
           "-Wno-style", "--top-module", bench, "--Mdir", str(mdir.relative_to(ROOT)), "-o", "sim_tb", "-j",
           "4", "-MAKEFLAGS", "CURDIR=obj",
           *[f"-G{k}={v}" for k, v in params.items()], *[f"+define+{k}={v}" for k, v in defines.items()],
           # no fused multiply-add in the generated C++: the plant's `real` arithmetic (tb/plant_io.sv) must
           # round each operation as PyControls' NumPy code does (docs/kf_integration.md, finding K1)
           "-CFLAGS", "-ffp-contract=off", *files]
    r = subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True)
    if r.returncode or not exe.exists():
        sys.exit(f"build of {name} failed:\n{r.stdout[-3000:]}\n{r.stderr[-3000:]}")
    return exe


def parse_stats(log):
    m = re.search(r"^STATS (.*)$", log, re.M)
    out = {}
    if m:
        for kv in m.group(1).split():
            k, v = kv.split("=", 1)
            out[k] = int(v) if re.fullmatch(r"-?\d+", v) else v
    return out


def run(exe, run_id, bench, plusargs, config, seed, outdir, expect="pass", timeout=1800):
    """Run one simulation and write its rtl-regression-v1 record.

    expect="pass": the run must print RESULT: PASS with no failures.
    expect="detect": a fault-injection or checker self-test; the run must FAIL
    (the defect was detected). result is PASS when the expectation is met."""
    args = [str(exe), *[f"+{k}={v}" if v is not True else f"+{k}" for k, v in plusargs.items()]]
    t0 = time.time()
    try:
        r = subprocess.run(args, capture_output=True, text=True, timeout=timeout, cwd=ROOT)
        log, rc = r.stdout + r.stderr, r.returncode
    except subprocess.TimeoutExpired as e:
        log, rc = (e.stdout or b"").decode() + "\n[FAIL] wall-clock timeout", -1
    wall = time.time() - t0
    (outdir / "logs").mkdir(parents=True, exist_ok=True)
    (outdir / "logs" / f"{run_id}.log").write_text(log)
    stats = parse_stats(log)
    # RTL simulation assertions (RV32IMC_Zicsr's memory.v / ram.v, the stream routers) print "[ASSERT]"
    fails = [ln for ln in log.splitlines() if "[FAIL]" in ln or "SVA FAIL" in ln or ln.startswith("[ASSERT]")]
    bench_pass = "RESULT: PASS" in log and rc == 0 and not fails
    detected = not bench_pass
    ok = bench_pass if expect == "pass" else detected
    counts = {k: v for k, v in stats.items() if isinstance(v, int)}
    counts.setdefault("check_failures", 0)
    counts.setdefault("assert_failures", 0)
    counts.setdefault("mismatches", counts.get("check_failures", 0))
    rec = {
        "schema": "rtl-regression-v1", "project": "rv_fft_soc", "bench": bench, "test": config.get("profile", ""),
        "seed": seed, "config": config, "counts": counts,
        "timing": {"cycles": stats.get("cycles")},
        "expect": expect, "detected": detected if expect == "detect" else None,
        "first_failure": fails[0] if fails else None,
        "result": "PASS" if ok else "FAIL",
        "run_id": run_id, "wall_s": round(wall, 3), "returncode": rc,
    }
    (outdir / f"{run_id}.json").write_text(json.dumps(rec, indent=1) + "\n")
    return rec


def summarize(suite, records, t0, outdir_name):
    keys = sorted({k for r in records for k, v in r["counts"].items() if isinstance(v, int)})
    totals = {k: sum(r["counts"].get(k, 0) for r in records if r["expect"] == "pass") for k in keys}
    totals.update(runs=len(records), pass_=sum(r["result"] == "PASS" for r in records))
    totals["pass"] = totals.pop("pass_")
    totals["fail"] = totals["runs"] - totals["pass"]
    totals["faults_injected"] = sum(r["expect"] == "detect" for r in records)
    totals["faults_detected"] = sum(bool(r["detected"]) for r in records if r["expect"] == "detect")
    s = {"schema": "rtl-regression-summary-v1", "project": "rv_fft_soc", "suite": suite,
         "wall_s": round(time.time() - t0, 1), "tools": tool_versions(), "upstream": upstream_state(),
         "totals": totals,
         "failed_runs": [{"run_id": r["run_id"], "seed": r["seed"], "failure": r["first_failure"]}
                         for r in records if r["result"] != "PASS"],
         "note": "totals of counters are over expect=pass runs only; fault and checker self-test runs "
                 "are counted in faults_injected / faults_detected"}
    (RESULTS / f"{outdir_name}_summary.json").write_text(json.dumps(s, indent=1) + "\n")
    return s
