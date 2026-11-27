#!/usr/bin/env python3
"""RV32I core-level regression: tests/tb_core.v with the MMIO wait-state model.

    python3 tests/run_tests.py [--suite directed|all] [--only name,...] [--ram-aw N] [--config C]

Every program in tests/programs/ (asm.py source + .exp expected state) runs in
each MMIO timing mode below, so the mmio_ready stall path is exercised with
fixed and random wait states, including back-to-back MMIO instructions. Per
run a JSON file in the rtl-regression-v1 schema (async_fifo docs/interface.md
section 7) goes to tests/results/<suite>/, and a rtl-regression-summary-v1
roll-up to tests/results/<suite>_summary.json (<suite>_only_summary.json for a
--only run, so a partial run never replaces the full roll-up).

.exp lines (`#` comments):
    xN <value>          register
    M <addr> <value>    data RAM word at byte address
    B <count>           branch / JAL / JALR resolutions before the halt
    H <cause>           the run ends in a halt with this cause (11 ECALL, 3 EBREAK,
                        2 illegal instruction, 0 misaligned jump target)
    T <value>           last value written to TOHOST (0x8000_1000)
    IO <offset> <value> MMIO scratch word at byte offset from 0x8000_0000
    MODES <m>[,<m>...]  run only in these MMIO modes (programs without MMIO
                        accesses gain nothing from the wait-state modes)
    TOP legacy          needs the legacy top's SPI bridge: run by
                        tests/run_regression.sh only, skipped here
    CONFIG <c>[,<c>...] core configurations to run in (default rv32i and rv32im,
                        the two halt-mode cores; see CONFIGS); a run of another
                        --config skips it
    TRAPS <n>           traps taken (precise configurations)
    IRQS <n>            interrupts taken
    IRQ <n>             raise the external interrupt at random, about every n cycles

In the precise configurations every directed run is also lockstep-compared
with the reference ISS (tests/lockstep.py): register writes, stores, trap
entries and the retired-instruction count must equal iss.py's.

Core configurations (compile-time defines of tests/tb_core.v):
    rv32i     v1.1: TRAP_MODE "halt", RV32I             (default)
    rv32im    TRAP_MODE "halt", RV32IM
    zicsr     TRAP_MODE "precise": RV32I + Zicsr, M-mode traps, interrupts, counters
    zicsr_m   precise, RV32IM
    zicsr_mc  precise, RV32IMC
"""

import argparse
import concurrent.futures as cf
import json
import os
import pathlib
import re
import subprocess
import sys
import time

TESTS = pathlib.Path(__file__).resolve().parent
ROOT = TESTS.parent
# $RV32I_BUILD / $RV32I_RESULTS redirect every build and result of a run (e.g. a regression of
# a variant core: tests/regress_all.sh with RTL_DIR set), so the published results stay untouched
BUILD = pathlib.Path(os.environ.get("RV32I_BUILD") or TESTS / "build")
RESULTS = pathlib.Path(os.environ.get("RV32I_RESULTS") or TESTS / "results")

# MMIO timing modes: name -> plusargs
MMIO_MODES = {
    "wait0": {"mmio_wait": 0},
    "wait1": {"mmio_wait": 1},
    "wait3": {"mmio_wait": 3},
    "rand4": {"mmio_rand": 4},
}
SEEDS_RANDOM = (1, 2, 3)

# core configuration -> tb_core.v defines
CONFIGS = {
    "rv32i": [],
    "rv32im": ["EN_M"],
    "zicsr": ["PRECISE"],
    "zicsr_m": ["PRECISE", "EN_M"],
    "zicsr_mc": ["PRECISE", "EN_M", "EN_C"],
}


def config_flags(config):
    """-> dict(precise, en_m, en_c) for iss.Iss"""
    d = CONFIGS[config]
    return {"precise": "PRECISE" in d, "en_m": "EN_M" in d, "en_c": "EN_C" in d}


def march(config):
    f = config_flags(config)
    return "rv32i" + ("m" if f["en_m"] else "") + ("c" if f["en_c"] else "") + ("_zicsr" if f["precise"] else "")


def core_ram_aw():
    """RAM_ADDR_WIDTH default of src/rv32i_core.v: the default RAM size of every
    test script (each RAM is 4 * 2^N bytes)"""
    m = re.search(r"parameter\s+RAM_ADDR_WIDTH\s*=\s*(\d+)", (ROOT / "src" / "rv32i_core.v").read_text())
    return int(m.group(1))


DEFAULT_RAM_AW = core_ram_aw()


def tool_version(cmd):
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=30)
        return (r.stdout or r.stderr).splitlines()[0].strip()
    except (OSError, IndexError, subprocess.TimeoutExpired):
        return None


def compile_tb(ram_aw, rtl_dir=None, tag="", config="rv32i", defines=(), sim="iverilog"):
    """rtl_dir (or $RTL_DIR) replaces src/, e.g. for mutation checks of the harness;
    defines: extra -D macros (e.g. RISCV_FORMAL for tests/rvfi_check.py; use a tag).
    sim="verilator" builds the same bench with Verilator instead (compile_tb_verilator)."""
    if sim == "verilator":
        return compile_tb_verilator(ram_aw, rtl_dir, tag, config, defines)
    BUILD.mkdir(parents=True, exist_ok=True)
    rtl = pathlib.Path(rtl_dir or os.environ.get("RTL_DIR") or ROOT / "src")
    out = BUILD / f"tb_core_aw{ram_aw}{tag}{'' if config == 'rv32i' else '_' + config}.vvp"
    srcs = sorted(str(p) for p in rtl.glob("*.v") if p.name != "system.v")
    defs = [f"-D{d}" for d in (*CONFIGS[config], *defines)]
    # The MMIO model's read mux is deliberately sensitive to its whole scratch array
    cmd = ["iverilog", "-g2005", "-Wall", "-Wno-sensitivity-entire-array", f"-DRAM_AW={ram_aw}", *defs, "-s", "tb_core",
           "-o", str(out), *srcs, str(TESTS / "tb_core.v")]
    r = subprocess.run(cmd, capture_output=True, text=True)
    log = (r.stdout + r.stderr).strip()
    if r.returncode or log:
        sys.exit(f"compile failed:\n{log}")
    return out


def compile_tb_verilator(ram_aw, rtl_dir=None, tag="", config="rv32i", defines=()):
    """tb_core.v built with Verilator (--binary --timing): about 80 times faster than
    iverilog, for long programs (CoreMark). iverilog stays the reference simulator of
    every regression: Verilator is two-state (no X), so it cannot show an X reaching a
    register, which the iverilog runs would. CoreMark's cycle counts are compared
    between the two (sw/coremark/coremark_run.py --sim). GNU Make cannot work in a
    directory whose path has a space, so Verilator runs in ROOT with relative paths."""
    rtl = pathlib.Path(rtl_dir or os.environ.get("RTL_DIR") or ROOT / "src")
    mdir = BUILD / f"vl_tb_core_aw{ram_aw}{tag}_{config}"
    exe = mdir / "tb_core"
    srcs = sorted(p for p in rtl.glob("*.v") if p.name != "system.v") + [TESTS / "tb_core.v"]
    if exe.exists() and exe.stat().st_mtime > max(p.stat().st_mtime for p in srcs):
        return exe
    rel = [os.path.relpath(p, ROOT) for p in srcs]
    defs = [f"-D{d}" for d in (*CONFIGS[config], *defines)]
    cmd = ["verilator", "--binary", "--timing", "-O3", "--timescale", "1ns/1ps", "-Wno-fatal", "-Wno-lint",
           "-Wno-style", f"-DRAM_AW={ram_aw}", *defs, "--top-module", "tb_core", "--Mdir", os.path.relpath(mdir, ROOT),
           "-MAKEFLAGS", "CURDIR=obj", "-j", "2", "-o", "tb_core", *rel]
    r = subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True,
                       env=dict(os.environ, PATH="/usr/bin:" + os.environ["PATH"]))  # Verilator 5.030
    if r.returncode or not exe.exists():
        sys.exit(f"verilator build failed:\n{r.stdout[-3000:]}{r.stderr[-3000:]}")
    return exe


def sim_cmd(exe):
    """command line prefix that runs a compiled bench (iverilog .vvp or Verilator binary)"""
    return ["vvp", "-n", str(exe)] if str(exe).endswith(".vvp") else [str(exe)]


def parse_exp(path):
    """-> (check lines for tb_core.v, list of MMIO mode names)"""
    out = []
    modes = list(MMIO_MODES)
    for n, line in enumerate(path.read_text().splitlines(), 1):
        f = line.split("#")[0].split()
        if not f:
            continue
        try:
            k = f[0]
            if k[0] in "xX" and len(f) == 2:
                reg = int(k[1:])
                assert 1 <= reg <= 31
                out.append(f"0 {reg} {int(f[1], 0) & 0xFFFFFFFF:08x}")
            elif k == "M" and len(f) == 3:
                addr = int(f[1], 0)
                assert addr % 4 == 0
                out.append(f"1 {addr // 4} {int(f[2], 0) & 0xFFFFFFFF:08x}")
            elif k == "B" and len(f) == 2:
                out.append(f"2 0 {int(f[1], 0):08x}")
            elif k == "H" and len(f) == 2:
                out.append(f"3 0 {int(f[1], 0):08x}")
            elif k == "T" and len(f) == 2:
                out.append(f"4 0 {int(f[1], 0) & 0xFFFFFFFF:08x}")
            elif k == "TRAPS" and len(f) == 2:
                out.append(f"6 0 {int(f[1], 0):08x}")
            elif k == "IRQS" and len(f) == 2:
                out.append(f"7 0 {int(f[1], 0):08x}")
            elif k in ("CONFIG", "IRQ") and len(f) == 2:
                pass  # exp_configs() / exp_irq()
            elif k == "MODES" and len(f) == 2:
                modes = f[1].split(",")
                assert all(m in MMIO_MODES for m in modes)
            elif k == "TOP" and f[1:] == ["legacy"]:
                return None, None
            elif k == "IO" and len(f) == 3:
                off = int(f[1], 0)
                assert off % 4 == 0 and off < 256
                out.append(f"5 {off // 4} {int(f[2], 0) & 0xFFFFFFFF:08x}")
            else:
                raise ValueError
        except (ValueError, AssertionError):
            sys.exit(f"{path}:{n}: bad line: {line.strip()}")
    return out, modes


def exp_field(path, key):
    for line in path.read_text().splitlines():
        f = line.split("#")[0].split()
        if len(f) == 2 and f[0] == key:
            return f[1]
    return None


def exp_configs(path):
    """core configurations a program runs in (CONFIG line; default: the two halt-mode
    configurations rv32i and rv32im, where a v1.1 program must behave identically)"""
    v = exp_field(path, "CONFIG")
    return v.split(",") if v else ["rv32i", "rv32im"]


def core_programs(config=None):
    """tests/programs/*.s that run on tb_core.v (not marked TOP legacy)"""
    return sorted(p.stem for p in (TESTS / "programs").glob("*.s")
                  if parse_exp(p.with_suffix(".exp"))[0] is not None and
                  (config is None or config in exp_configs(p.with_suffix(".exp"))))


def run_one(vvp, name, hexf, chkf, mode, plus, seed, outdir, ram_aw, dhex=None, config="rv32i"):
    run_id = f"{name}_{mode}" + (f"_s{seed}" if "mmio_rand" in plus else "")
    args = [*sim_cmd(vvp), f"+hex={hexf}", f"+chk={chkf}", f"+seed={seed}"]
    args += [f"+{k}={v}" for k, v in plus.items()]
    if dhex:
        args.append(f"+dhex={dhex}")
    t0 = time.time()
    r = subprocess.run(args, capture_output=True, text=True, timeout=600)
    wall = time.time() - t0
    log = r.stdout + r.stderr
    (outdir / "logs").mkdir(parents=True, exist_ok=True)
    (outdir / "logs" / f"{run_id}.log").write_text(log)
    stats = {}
    m = re.search(r"^STATS (.*)$", log, re.M)
    if m:
        for kv in m.group(1).split():
            k, v = kv.split("=")
            stats[k] = int(v, 16) if v.startswith("0x") else int(v)
    fails = [ln for ln in log.splitlines() if ln.startswith("[FAIL]")]
    # RTL assertions that halt the hart (illegal encoding, misaligned jump
    # target) are the expected outcome of a test that checks that halt cause
    # (an unexpected halt fails in tb_core.v); every other assertion fails the run
    asserts = [ln for ln in log.splitlines() if ln.startswith("[ASSERT]")]
    halt_asserts = [ln for ln in asserts if ln.endswith("hart halted")]
    bad_asserts = [ln for ln in asserts if not ln.endswith("hart halted")]
    passed = "RESULT: PASS" in log and r.returncode == 0 and not bad_asserts
    d = {
        "schema": "rtl-regression-v1", "project": "rv32i", "bench": "tb_core", "test": name,
        "seed": seed,
        "config": {"mmio_mode": mode, **plus, "ram_addr_width": ram_aw,
                   **({} if config == "rv32i" else {"core": config})},
        "counts": {
            "instret": stats.get("instret"), "branches": stats.get("branches"),
            "mispredicts": stats.get("mispredicts"), "target_mispredicts": stats.get("target_mispredicts"),
            "checks": stats.get("checks"), "halt_assertions": len(halt_asserts),
            "mmio_reads": stats.get("mmio_reads"), "mmio_writes": stats.get("mmio_writes"),
            "mmio_wait_cycles": stats.get("mmio_wait_cycles"), "mmio_back_to_back": stats.get("mmio_b2b"),
            "mismatches": len(fails), "assert_failures": len(bad_asserts), "check_failures": len(fails),
            **({k: stats.get(k) for k in ("traps", "interrupts", "irq_raised", "mmio_errors")} if config != "rv32i" else {}),
        },
        **({"cycle_causes": {k[2:]: v for k, v in stats.items() if k.startswith("c_")}} if config != "rv32i" else {}),
        "timing": {"cycles": stats.get("cycles")},
        "halt": {"halted": stats.get("halted"), "cause": stats.get("cause"), "pc": stats.get("halt_pc"),
                 "tohost": stats.get("tohost")},
        "first_failure": (fails + bad_asserts)[0] if (fails or bad_asserts) else None,
        "result": "PASS" if passed else "FAIL",
        "run_id": run_id, "wall_s": round(wall, 3), "returncode": r.returncode,
    }
    (outdir / f"{run_id}.json").write_text(json.dumps(d, indent=1) + "\n")
    return d


def run_job(vvp, name, hexf, chkf, mode, plus, seed, outdir, ram_aw, config):
    """One directed run. In the precise configurations the run is also lockstep-compared
    with iss.py (lockstep.py): the .exp checks and an independent model must both agree."""
    if not config_flags(config)["precise"]:
        return run_one(vvp, name, hexf, chkf, mode, plus, seed, outdir, ram_aw, config=config)
    import lockstep
    bdir = BUILD / "lockstep_directed"
    bdir.mkdir(parents=True, exist_ok=True)
    return lockstep.run_image(vvp, name, hexf, None, ram_aw, outdir, bdir, modes=(mode,), checks=chkf.read_text(),
                              config=config, plus_extra=plus, seeds=(seed,), chkf=chkf)[0]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--suite", default="directed")
    ap.add_argument("--only", default="")
    ap.add_argument("--ram-aw", type=int, default=DEFAULT_RAM_AW)
    ap.add_argument("--jobs", type=int, default=4)
    ap.add_argument("--config", default="rv32i", choices=list(CONFIGS))
    a = ap.parse_args()
    if a.config != "rv32i" and a.suite == "directed":
        a.suite = f"directed_{a.config}"

    t_start = time.time()
    vvp = compile_tb(a.ram_aw, config=a.config)
    outdir = RESULTS / a.suite
    outdir.mkdir(parents=True, exist_ok=True)

    progs = core_programs(a.config)
    if a.only:
        progs = [p for p in progs if p in a.only.split(",")]
    jobs = []
    for name in progs:
        src, exp = TESTS / "programs" / f"{name}.s", TESTS / "programs" / f"{name}.exp"
        if not exp.exists():
            sys.exit(f"missing {exp}")
        hexf, chkf = BUILD / f"{name}.hex", BUILD / f"{name}.chk"
        r = subprocess.run([sys.executable, str(ROOT / "asm.py"), str(src), str(hexf)],
                           capture_output=True, text=True, stdin=subprocess.DEVNULL)
        if r.returncode:
            sys.exit(f"assembly failed for {name}:\n{r.stdout}{r.stderr}")
        checks, modes = parse_exp(exp)
        if checks is None:
            continue  # TOP legacy
        chkf.write_text("\n".join(checks) + "\n")
        irq = exp_field(exp, "IRQ")
        for mode in modes:
            plus = dict(MMIO_MODES[mode], **({"irq_rand": int(irq)} if irq else {}))
            for seed in (SEEDS_RANDOM if "mmio_rand" in plus else (1,)):
                jobs.append((name, hexf, chkf, mode, plus, seed))

    results = []
    with cf.ThreadPoolExecutor(max_workers=a.jobs) as ex:
        futs = [ex.submit(run_job, vvp, *j, outdir, a.ram_aw, a.config) for j in jobs]
        for f in futs:
            d = f.result()
            results.append(d)
            c = d["counts"]
            print(f"{d['result']}  {d['run_id']:40s} {d['timing']['cycles']} cycles, {c['instret']} instr, "
                  f"{c['branches']} br / {c['mispredicts']} mp ({c['target_mispredicts']} tgt), mmio {c['mmio_reads']}r/{c['mmio_writes']}w "
                  f"+{c['mmio_wait_cycles']} wait, b2b {c['mmio_back_to_back']}"
                  + ("" if d["result"] == "PASS" else f"\n      {d['first_failure']}"), flush=True)

    keys = ("instret", "branches", "mispredicts", "target_mispredicts", "halt_assertions", "checks", "mmio_reads", "mmio_writes", "mmio_wait_cycles",
            "mmio_back_to_back", "mismatches", "assert_failures", "check_failures")
    totals = {k: sum((d["counts"][k] or 0) for d in results) for k in keys}
    totals["cycles"] = sum((d["timing"]["cycles"] or 0) for d in results)
    if config_flags(a.config)["precise"]:
        for k in ("traps", "interrupts", "mmio_errors", "trace_mismatches", "trace_nondet_values"):
            totals[k] = sum((d["counts"].get(k) or 0) for d in results)
    totals.update(runs=len(results), pass_=sum(d["result"] == "PASS" for d in results))
    totals["pass"] = totals.pop("pass_")
    totals["fail"] = totals["runs"] - totals["pass"]
    summary = {
        "schema": "rtl-regression-summary-v1", "project": "rv32i", "suite": a.suite,
        "wall_s": round(time.time() - t_start, 1),
        "tools": {"iverilog": tool_version(["iverilog", "-V"]), "python": sys.version.split()[0]},
        "totals": totals,
        "failed_runs": [{"run_id": d["run_id"], "seed": d["seed"], "failure": d["first_failure"]}
                        for d in results if d["result"] != "PASS"],
    }
    # a filtered run (--only) must not replace the full suite's roll-up
    (RESULTS / f"{a.suite}{'_only' if a.only else ''}_summary.json").write_text(json.dumps(summary, indent=1) + "\n")
    print(f"{a.suite}: {totals['pass']}/{totals['runs']} passed")
    return 0 if totals["fail"] == 0 else 1


if __name__ == "__main__":
    raise SystemExit(main())
