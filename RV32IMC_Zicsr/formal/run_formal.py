#!/usr/bin/env python3
"""riscv-formal checks of the RV32IMC_Zicsr v2.0 core.

    python3 formal/run_formal.py [--config zicsr_mc] [--only PATTERN] [--jobs N]
                                 [--rtl-dir DIR] [--timeout S] [--depth-scale F] [--bp-bits B]

Framework: third_party/riscv-formal (YosysHQ, ISC licence), unmodified. Its
genchecks.py expects the core in <basedir>/cores/<core>/ next to
<basedir>/checks and <basedir>/insns, so this script builds that tree in
formal/work/<config>/ (copies of checks/ and insns/, plus wrapper.sv,
checks.cfg and the RTL), runs genchecks.py there, and runs every generated
SymbiYosys job (sby, yosys-smtbmc, solver boolector) itself, several in
parallel, each with a time limit.

Every absolute path here contains a space ("EE Core"), which sby and yosys
split on; the generated .sby files are therefore rewritten to use paths
relative to their own directory.

Configuration: the precise-mode core (TRAP_MODE "precise") with the ISA of
the chosen tests/run_tests.CONFIGS entry; RISCV_FORMAL_ALTOPS replaces
multiply / divide results with riscv-formal's alternative operations
(muldiv.v) so the proofs stay tractable while the M pipeline timing (late
multiply result, iterative divider) is kept; RISCV_FORMAL_ALIGNED_MEM
(misaligned accesses trap). The harness and its assumptions: wrapper.sv.

Checks (depths in CHECKS_CFG below, in cycles from reset; a pass means no
counterexample exists within that depth, a bounded proof):
  insn_*    every instruction of the ISA does what the specification says
            (riscv-formal's per-instruction models in insns/)
  reg       register reads return the last value written
  pc_fwd / pc_bwd   consecutive instructions agree on the PC
  causal    an instruction never reads a result from a younger one
  unique    no two instructions share an order number
  liveness  an instruction after any other eventually retires (fairness)
  cover     the harness can retire instructions at all (not vacuous)

Output: formal/work/<config>/cores/rv32i/checks/<check>/ (sby logs, traces
of any counterexample) and tests/results/formal_<config>.json.
"""

import argparse
import concurrent.futures as cf
import json
import os
import pathlib
import re
import shutil
import signal
import subprocess
import sys
import time

HERE = pathlib.Path(__file__).resolve().parent
ROOT = HERE.parent
RVF = ROOT.parent / "third_party" / "riscv-formal"
sys.path.insert(0, str(ROOT / "tests"))
import run_tests as rt  # noqa: E402

OSS = os.environ.get("OSS_CAD_BIN", os.path.expanduser("~/eda/oss-cad-suite/bin"))

CHECKS_CFG = """[options]
isa {isa}
solver boolector

[depth]
insn            {insn}
reg       {reg_lo}    {reg}
pc_fwd    {pc_lo}    {pc}
pc_bwd    {pc_lo}    {pc}
liveness  1  {live_lo} {live}
unique    1  {uniq_lo} {uniq}
causal    {caus_lo}    {caus}
cover     1     {cover}

[sort]
reg_ch0

[defines]
`define RISCV_FORMAL_ALIGNED_MEM
`define RISCV_FORMAL_ALTOPS
`define RV32I_FORMAL_EXTMEM
`define SYNTHESIS
`define RV32I_EN_M {en_m}
`define RV32I_EN_C {en_c}
`define RV32I_FORMAL_BP_BITS {bp_bits}
`define RV32I_FORMAL_IMEM_BITS {imem_bits}

[defines liveness]
`define RV32I_FAIRNESS

[verilog-files]
@basedir@/cores/@core@/wrapper.sv
{rtl}

[cover]
always @* if (!reset) cover (channel[0].cnt_insns == 2);
"""

LIVE_WINDOW_M = 44
# depths (cycles from reset); the core needs 5 cycles from reset to its first retirement
DEPTHS = {"insn": 20, "reg_lo": 15, "reg": 25, "pc_lo": 10, "pc": 30, "live_lo": 10, "live": 30,
          "uniq_lo": 10, "uniq": 30, "caus_lo": 10, "caus": 30, "cover": 15}


def setup(config, rtl_dir, scale, bp_bits=2, imem_bits=5, debug=False, fair_runs=False, live_window=0, irq_hold=False):
    f = rt.config_flags(config)
    if not f["precise"]:
        sys.exit("formal checks need a precise-mode configuration (zicsr, zicsr_m, zicsr_mc)")
    isa = "rv32i" + ("m" if f["en_m"] else "") + ("c" if f["en_c"] else "")
    work = HERE / "work" / (config + ("_dbg" if debug else "") + ("_fair" if fair_runs else "") + ("_ih" if irq_hold else ""))
    core = work / "cores" / "rv32i"
    if work.exists():
        shutil.rmtree(work)
    for d in ("checks", "insns"):
        shutil.copytree(RVF / d, work / d)
    (core / "rtl").mkdir(parents=True)
    rtl = sorted(p for p in pathlib.Path(rtl_dir).glob("*.v") if p.name != "system.v")
    for p in rtl:
        shutil.copy(p, core / "rtl" / p.name)
    shutil.copy(HERE / "wrapper.sv", core / "wrapper.sv")
    depths = {k: max(1, round(v * scale)) for k, v in DEPTHS.items()}
    if f["en_m"]:
        # liveness: the next instruction must retire within live - live_lo cycles of the trigger. A divide
        # holds EX for up to 36 cycles (4 + 32 quotient bits), plus up to 3 wait cycles per memory access
        # under the fairness assumptions, so with M the window is at least LIVE_WINDOW_M cycles whatever the
        # depth scale (a shorter window fails on any long division: docs/v2_findings.md F8)
        depths["live"] = max(depths["live"], depths["live_lo"] + LIVE_WINDOW_M)
    if live_window:  # a minimum liveness window in cycles (with --fair-runs the core may stall; D14)
        depths["live"] = max(depths["live"], depths["live_lo"] + live_window)
    cfg = CHECKS_CFG if not debug else CHECKS_CFG.replace("`define RISCV_FORMAL_ALTOPS\n",
                                                             "`define RISCV_FORMAL_ALTOPS\n`define RV32I_FORMAL_DEBUG\n", 1)
    if fair_runs:   # the fairness assumptions as runs of waiting cycles (wrapper.sv; rv_debug/docs/findings.md D14)
        cfg = cfg.replace("`define RISCV_FORMAL_ALTOPS\n", "`define RISCV_FORMAL_ALTOPS\n`define RV32I_FAIRNESS_RUNS\n", 1)
    if irq_hold:    # interrupt lines held at least 4 cycles once raised (wrapper.sv; findings.md D14)
        cfg = cfg.replace("`define RISCV_FORMAL_ALTOPS\n", "`define RISCV_FORMAL_ALTOPS\n`define RV32I_FAIRNESS_IRQ_HOLD\n", 1)
    cfg = cfg.format(isa=isa, en_m=int(f["en_m"]), en_c=int(f["en_c"]), bp_bits=bp_bits, imem_bits=imem_bits,
                            rtl="\n".join(f"@basedir@/cores/@core@/rtl/{p.name}" for p in rtl), **depths)
    (core / "checks.cfg").write_text(cfg)
    env = dict(os.environ, PATH=os.environ["PATH"] + ":" + OSS)
    r = subprocess.run([sys.executable, str(work / "checks" / "genchecks.py")], cwd=core,
                       capture_output=True, text=True, env=env)
    if r.returncode:
        sys.exit(f"genchecks failed:\n{r.stdout}{r.stderr}")
    chk = core / "checks"
    for sby in chk.glob("*.sby"):
        sby.write_text(relative_paths(sby.read_text(), str(work)))
    return work, chk, env, isa, depths


def relative_paths(text, base):
    """[files] entries are relative to the .sby file (checks/: base = ../../..);
    [script] commands run in the job's src/ directory, two levels deeper"""
    out, section = [], None
    for ln in text.splitlines():
        if ln.startswith("["):
            section = ln
        out.append(ln.replace(base, "../../../../.." if section == "[script]" else "../../.."))
    return "\n".join(out) + "\n"


def run_one(chk, name, env, timeout):
    t0 = time.time()
    # own process group: on a timeout the solver processes sby started (yosys-smtbmc, boolector) are
    # killed with it instead of running on as orphans
    p = subprocess.Popen(["sby", "-f", f"{name}.sby"], cwd=chk, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                         text=True, env=env, start_new_session=True)
    try:
        log, _ = p.communicate(timeout=timeout)
        status = "PASS" if "DONE (PASS" in log else "FAIL" if "DONE (FAIL" in log else \
                 "ERROR" if "ERROR" in log or p.returncode else "UNKNOWN"
    except subprocess.TimeoutExpired:
        os.killpg(p.pid, signal.SIGKILL)
        log, _ = p.communicate()
        status = "TIMEOUT"
    m = re.findall(r"(?:Checking assertions|Checking cover) in step (\d+)", log)
    return {"check": name, "status": status, "seconds": round(time.time() - t0, 1),
            "last_step": int(m[-1]) if m else None,
            "error": next((ln for ln in log.splitlines() if "ERROR" in ln or "Assert failed" in ln), None)}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--config", default="zicsr_mc")
    ap.add_argument("--only", default="", help="regular expression on check names")
    ap.add_argument("--jobs", type=int, default=4)
    ap.add_argument("--timeout", type=int, default=3600)
    ap.add_argument("--rtl-dir", default=str(ROOT / "src"))
    ap.add_argument("--depth-scale", type=float, default=1.0)
    ap.add_argument("--bp-bits", type=int, default=2, help="branch predictor index bits in the proofs (wrapper.sv)")
    ap.add_argument("--imem-bits", type=int, default=5, help="fixed instruction memory: 2^n words (wrapper.sv)")
    ap.add_argument("--list", action="store_true")
    ap.add_argument("--debug", action="store_true", help="v2.2: EN_DEBUG = 1 with free debug inputs (wrapper.sv)")
    ap.add_argument("--fair-runs", action="store_true",
                    help="fairness as 'no run of more than 3 stalled cycles' (RV32I_FAIRNESS_RUNS); own work directory")
    ap.add_argument("--irq-hold", action="store_true",
                    help="with --fair-runs: an interrupt line, once raised, stays raised at least 4 cycles; own work directory")
    ap.add_argument("--live-window", type=int, default=0,
                    help="minimum liveness window (cycles from trigger to check), whatever the depth scale")
    a = ap.parse_args()
    t0 = time.time()
    work, chk, env, isa, depths = setup(a.config, a.rtl_dir, a.depth_scale, a.bp_bits, a.imem_bits, a.debug,
                                        a.fair_runs, a.live_window, a.irq_hold)
    names = sorted(p.stem for p in chk.glob("*.sby"))
    if a.only:
        names = [n for n in names if re.search(a.only, n)]
    if a.list:
        print("\n".join(names))
        return 0
    print(f"{len(names)} checks for {a.config} ({isa}), {a.jobs} in parallel", flush=True)
    res = []
    with cf.ThreadPoolExecutor(max_workers=a.jobs) as ex:
        for d in ex.map(lambda n: run_one(chk, n, env, a.timeout), names):
            res.append(d)
            print(f"{d['status']:7s} {d['check']:28s} {d['seconds']:8.1f} s", flush=True)
    counts = {s: sum(d["status"] == s for d in res) for s in ("PASS", "FAIL", "ERROR", "TIMEOUT", "UNKNOWN")}
    out = {"schema": "riscv-formal-v1", "config": a.config, "isa": isa, "depths": depths,
           "bp_bits": a.bp_bits, "imem_bits": a.imem_bits, "framework": "riscv-formal " + _commit(RVF), "solver": "boolector (yosys-smtbmc)",
           "tools": {"yosys": _version(["yosys", "-V"], env), "sby": _version(["sby", "--version"], env)},
           "defines": ["RISCV_FORMAL_ALIGNED_MEM", "RISCV_FORMAL_ALTOPS"] + (["RV32I_FORMAL_DEBUG"] if a.debug else [])
                      + (["RV32I_FAIRNESS_RUNS"] if a.fair_runs else [])
                      + (["RV32I_FAIRNESS_IRQ_HOLD"] if a.irq_hold else []),
           "live_window_min": a.live_window,
           "counts": counts,
           "wall_s": round(time.time() - t0, 1), "checks": res}
    # a reduced-depth run keeps its own file (formal_<config>_x0.6.json), so it never replaces the full-depth one
    tag = ("_dbg" if a.debug else "") + ("_fair" if a.fair_runs else "") + ("_ih" if a.irq_hold else "") + ("" if a.depth_scale == 1.0 else f"_x{a.depth_scale:g}") + \
          (f"_w{a.live_window}" if a.live_window else "") + \
          ("" if not a.only else "_only")
    (rt.RESULTS / f"formal_{a.config}{tag}.json").write_text(json.dumps(out, indent=1) + "\n")
    print(f"formal {a.config}: " + ", ".join(f"{k} {v}" for k, v in counts.items() if v))
    return 0 if counts["PASS"] == len(res) else 1


def _commit(p):
    try:
        return subprocess.run(["git", "-C", str(p), "rev-parse", "--short", "HEAD"], capture_output=True,
                              text=True).stdout.strip()
    except OSError:
        return "?"


def _version(cmd, env):
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, env=env, timeout=30)
        return (r.stdout or r.stderr).strip().splitlines()[0]
    except (OSError, IndexError, subprocess.TimeoutExpired):
        return None


if __name__ == "__main__":
    raise SystemExit(main())
