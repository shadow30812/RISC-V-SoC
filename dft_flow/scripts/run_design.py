#!/usr/bin/env python3
"""The whole DFT test flow for one design, step by step (Project 9; docs/spec.md).

  1 DRC      dft_drc.py on the synthesized netlist; if R2 fails, test_mux.py fixes it (fix/netlist_tm.v, the
             netlist place and route uses)
  2 model    tie_ports.py: test_mode = 1 and every port that drives an asynchronous set / reset held inactive
             (atpg/atpg_netlist.v, the capture model)
  3 ATPG     to_gates.tcl (Yosys) -> netlist_to_bench.py -> Atalanta -s 7 (gate list)
  4 cells    cellsim.py on Atalanta's patterns: fault-free responses checked against Atalanta's, cell-pin coverage
  5 top-up   topup.py adds random patterns for testable cell-pin faults Atalanta's patterns miss; cellsim again
  6 replay   for every place-and-route run with scan (runs/<d>/pnr_scan_<N>): chains.py, then the scan replay of
             the patterns on the routed netlist with the Sky130 cell models (all, or the first --replay patterns)
  7 inject   inject_check.py on the run with the fewest chains
  8 mission  mission_check.py on every scan run: with scan_enable = 0 and test_mode = 0 the routed netlist behaves
             like the original synthesized one under random inputs (--mission input changes)
Writes runs/<design>/results.json. Steps whose outputs exist are skipped unless --force.

    python3 run_design.py <design> [--sample N] [--replay K] [--mission M] [--steps 1,2,...] [--force]
"""
import argparse
import json
import os
import pathlib
import re
import subprocess
import sys
import time

HERE = pathlib.Path(__file__).resolve().parent
DFT = HERE.parent
TMP = DFT.parent
# DFT_ATALANTA=big: third_party/atalanta_big, the same tool with a larger pattern store and a bound check (findings
# T10); the large designs overflow the original's store of 32,000 patterns before compaction
ATALANTA = TMP / "third_party" / ("atalanta_big/atalanta" if os.environ.get("DFT_ATALANTA") == "big" else "atalanta/bin/atalanta")
OSS = pathlib.Path(os.environ.get("OSS_CAD_BIN") or pathlib.Path.home() / "eda" / "oss-cad-suite" / "bin")
sys.path.insert(0, str(pathlib.Path(__file__).parent))
from netlist import SKY130_LIB_DEFAULT  # noqa: E402

os.environ.setdefault("SKY130_LIB", SKY130_LIB_DEFAULT)
# OpenROAD: tools_env.sh sets OPENROAD_BIN; the default is the build this workspace used
OPENROAD_BIN = os.environ.get("OPENROAD_BIN") or os.path.expanduser("~/eda/install/OpenROAD/bin/openroad")
# at most 12 cores, numbered from 0 (the development laptop kept its last 4 free)
CPUS = f"0-{min(os.cpu_count() or 1, 12) - 1}"

# other reset-like inputs (port: active level), held inactive in the mission check except rare pulses
MISSION_RESETS = {"dbg": {"trst_n": 0},
                  # synchronous resets: ATPG drives them as data, so held_in_test does not list them (findings T17)
                  "kf": {"rst_n": 0}, "fft": {"rst_n": 0}}
DESIGNS = {   # top, clock ports
    "fifo": ("async_fifo", ["wclk", "rclk"]),
    "dbg": ("rv_debug_top", ["clk", "tck"]),
    "fft": ("fft_top", ["clk"]),
    "kf": ("kf_top", ["clk"]),
    "rv32": ("rv32i_core", ["clk"]),
}


def sh(cmd, log=None, cwd=None, env=None, bash=False):
    t0 = time.time()
    e = dict(os.environ, PATH=os.environ["PATH"] + ":" + str(OSS), **(env or {}))
    r = subprocess.run(cmd, cwd=cwd, env=e, capture_output=True, text=True, shell=isinstance(cmd, str),
                       executable="/bin/bash" if bash else None)
    if log:
        pathlib.Path(log).write_text(r.stdout + r.stderr)
    if r.returncode:
        sys.exit(f"FAILED ({r.returncode}): {cmd}\n{(r.stdout + r.stderr)[-3000:]}")
    return r.stdout, time.time() - t0


def atalanta_summary(log):
    t = open(log).read()
    # Atalanta reports the coverage before compaction; if compaction lost faults it says so only in this line
    # (findings T10: the pattern file then detects far fewer faults than the printed coverage)
    m = re.search(r"Error in test compaction.*", t)
    if m:
        sys.exit(f"{log}: {m.group(0)}")
    g = lambda pat: (re.search(pat, t) or [None, None])[1]
    return {"patterns_before_compaction": int(g(r"before compaction\s*:\s*(\d+)")),
            "patterns": int(g(r"after compaction\s*:\s*(\d+)")),
            "fault_coverage_pct": float(g(r"Fault coverage\s*:\s*([\d.]+)")),
            "collapsed_faults": int(g(r"collapsed faults\s*:\s*(\d+)")),
            "redundant": int(g(r"redundant faults\s*:\s*(\d+)")),
            "aborted": int(g(r"aborted faults\s*:\s*(\d+)")),
            "cpu_s": float(g(r"Total\s*:\s*([\d.]+) Secs"))}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("design")
    ap.add_argument("--sample", type=int, default=0, help="cell-pin faults: a seeded sample instead of all")
    ap.add_argument("--replay", type=int, default=0, help="replay only the first K patterns (0 = all)")
    ap.add_argument("--inject", type=int, default=40)
    ap.add_argument("--inject-count", type=int, default=0,
                    help="patterns per injected fault (0 = the --replay count, or 100); one fault costs one full replay")
    ap.add_argument("--inject-jobs", type=int, default=4)
    ap.add_argument("--mission", type=int, default=20000, help="input changes of the mission-mode check")
    ap.add_argument("--steps", default="1,2,3,4,5,6,7,8")
    ap.add_argument("--force", action="store_true")
    a = ap.parse_args()
    d = a.design
    top, clocks = DESIGNS[d]
    steps = {int(x) for x in a.steps.split(",")}
    R = DFT / "runs" / d
    for sub in ("fix", "atpg"):
        (R / sub).mkdir(parents=True, exist_ok=True)
    synth = TMP / "asic_flow" / "runs" / d / "synth" / "netlist.v"
    resf = R / "results.json"
    res = json.loads(resf.read_text()) if resf.exists() else {}
    res.update(design=d, top=top, clocks=clocks)

    def save():
        resf.write_text(json.dumps(res, indent=1) + "\n")

    py = sys.executable
    if 1 in steps:
        out, _ = sh([py, HERE / "dft_drc.py", synth, top, "--json", R / "fix" / "drc_synth.json"])
        drc = json.loads((R / "fix" / "drc_synth.json").read_text())
        res["drc_synth"] = {k: drc[k] for k in ("cells", "flops", "flops_by_type", "latches", "clock_edges",
                                                "async_roots", "violations", "violation_groups")}
        if drc["violations"]:
            out, _ = sh([py, HERE / "test_mux.py", synth, top, R / "fix" / "netlist_tm.v"])
            res["test_mux"] = out.strip()
            sh([py, HERE / "dft_drc.py", R / "fix" / "netlist_tm.v", top, "--json", R / "fix" / "drc_fixed.json"])
            fixed = json.loads((R / "fix" / "drc_fixed.json").read_text())
            res["drc_fixed"] = {k: fixed[k] for k in ("cells", "flops", "async_roots", "violations")}
        save()
    base = R / "fix" / "netlist_tm.v" if (R / "fix" / "netlist_tm.v").exists() else synth
    res["pnr_netlist"] = str(base.relative_to(TMP))
    drc = json.loads((R / "fix" / "drc_synth.json").read_text())
    reset_ports = sorted({k.split(":", 1)[1] for k in drc["async_roots"] if k.startswith("port:")})
    res["held_in_test"] = {p: 1 for p in reset_ports} | ({"test_mode": 1} if base != synth else {})
    model = R / "atpg" / "atpg_netlist.v"
    if 2 in steps and (a.force or not model.exists()):
        ties = [f"{p}={v}" for p, v in res["held_in_test"].items()]
        out, _ = sh([py, HERE / "tie_ports.py", base, top, model, *ties])
        res["tie_ports"] = out.strip()
        save()
    A = R / "atpg"
    if 3 in steps and (a.force or not (A / f"{d}.test").exists()):
        _, tg = sh(["yosys", "-q", "-c", HERE / "to_gates.tcl"], log=A / "to_gates.log",
                   env={"DFT_NETLIST": str(model), "DFT_TOP": top, "DFT_JSON": str(A / "gates.json")})
        out, _ = sh([py, HERE / "netlist_to_bench.py", A / "gates.json", top, A / d])
        res["bench"] = out.strip()
        nff = len(json.loads((A / f"{d}.map.json").read_text())["flops"])
        if nff != res["drc_synth"]["flops"]:
            sys.exit(f"the gate model has {nff} flip-flops, the netlist {res['drc_synth']['flops']}")
        # Atalanta's own exit status is kept (a crash used to look like "grep found nothing"); its progress lines
        # go to stderr, kept in atalanta.err (only the last 200 lines)
        _, ta = sh(f"nice -n 19 '{ATALANTA}' -s 7 -t {d}.test {d}.bench > atalanta.raw 2> >(tail -n 200 > atalanta.err); "
                   f"rc=$?; grep -v '^iLastUndetectedFault' atalanta.raw > atalanta.log; rm -f atalanta.raw; exit $rc",
                   cwd=A, bash=True)
        res["atalanta"] = atalanta_summary(A / "atalanta.log") | {"wall_s": round(ta, 1), "to_gates_s": round(tg, 1),
                                                                  "binary": str(ATALANTA.relative_to(TMP))}
        save()
    smp = ["--sample", str(a.sample), "--seed", "1"] if a.sample else []
    if 4 in steps:
        _, t = sh([py, HERE / "cellsim.py", model, top, A / f"{d}.test", A / f"{d}.map.json", "--check-responses",
                   "--json", A / "cellsim_atpg.json", *smp])
        res["cellsim_atpg"] = json.loads((A / "cellsim_atpg.json").read_text())
        res["cellsim_atpg"].pop("undetected_list", None)
        save()
    topped = A / f"{d}_full.test"
    full = A / f"{d}_final.test"
    if 5 in steps:
        # 5a random top-up for the cell-pin list, 5b a SAT miter on what is left: a fault is proved redundant, or
        # its witness becomes a pattern (confirmed in cellsim first), 5c the final cell-pin coverage
        if a.force or not topped.exists():
            sh([py, HERE / "topup.py", model, top, A / f"{d}.test", A / f"{d}.map.json", topped, "--json",
                A / "topup.json"])
        res["topup"] = {k: v for k, v in json.loads((A / "topup.json").read_text()).items() if k != "remaining"}
        sh([py, HERE / "cellsim.py", model, top, topped, A / f"{d}.map.json", "--json", A / "cellsim_full.json", *smp])
        res["cellsim_topup"] = json.loads((A / "cellsim_full.json").read_text())
        res["cellsim_topup"].pop("redundant_list", None)
        if not a.sample:
            sh([py, HERE / "redundancy.py", model, top, A / "cellsim_full.json", "--json", A / "redundancy.json",
                "--patterns-in", topped, "--patterns-out", full, "--map", A / f"{d}.map.json"])
            red = json.loads((A / "redundancy.json").read_text())
            res["sat"] = {k: red[k] for k in ("checked", "redundant", "testable", "witness_confirmed", "errors",
                                              "sat_patterns_added")}
        else:
            full.write_text(topped.read_text())
        sh([py, HERE / "cellsim.py", model, top, full, A / f"{d}.map.json", "--json", A / "cellsim_final.json", *smp])
        fin = json.loads((A / "cellsim_final.json").read_text())
        if not a.sample:
            proved = {r["fault"] for r in json.loads((A / "redundancy.json").read_text())["rows"]
                      if r["verdict"] == "redundant"}
            left = [x for x in fin["undetected_list"] if x not in proved]
            fin["sat_redundant"] = len([x for x in fin["undetected_list"] if x in proved])
            fin["unresolved"] = len(left)
            tgt = fin["faults"] - fin["classes"].get("clock / reset", 0)
            fin["test_coverage_sat"] = (fin["detected_by_patterns"] + fin["scan_path"]) / (
                tgt - fin["redundant_constant"] - fin["sat_redundant"])
        res["cellsim_final"] = fin
        save()
    resets = ",".join(f"{p}={v}" for p, v in res["held_in_test"].items() if p != "test_mode")
    runs = sorted(R.glob("pnr_scan_*"), key=lambda p: int(p.name.split("_")[-1]))
    if steps & {6, 7, 8}:
        # a layout without final.v is unfinished or was cleaned up (*.v is git-ignored): stop rather than leave its
        # earlier replay / injection / mission results in results.json as if they had been checked again
        missing = [p.name for p in runs if not (p / "final.v").exists() or not (p / "routed.odb").exists()]
        if missing:
            sys.exit(f"{d}: steps 6-8 need final.v and routed.odb in runs/{d}/{{{','.join(missing)}}}; "
                     f"run scripts/run_pnr_scan.sh for those chain counts first (or remove the folders)")
        if not runs:
            sys.exit(f"{d}: steps 6-8 need runs/{d}/pnr_scan_<N>; run scripts/run_pnr_scan.sh first")

    def sim_netlist(run):
        """final_sim.v: the routed netlist written again from routed.odb with the nets renamed that OpenROAD named
        like a port they are not on (findings T15); steps 6-8 simulate it. Returns its path and the count."""
        f = run / "final_sim.v"
        if not f.exists() or f.stat().st_mtime < (run / "routed.odb").stat().st_mtime:
            # the script by a relative path: OpenROAD sources its script argument unquoted ("EE Core", T12)
            out, _ = sh(f"cd '{TMP}' && DFT_ODB='{run / 'routed.odb'}' DFT_OUT='{f}' taskset -c {CPUS} nice -n 19 "
                        f"'{OPENROAD_BIN}' -no_init -exit "
                        f"dft_flow/scripts/sim_netlist.tcl", bash=True)
            (run / "sim_netlist.log").write_text(out)
        m = re.search(r"DFT_SIM_NETLIST renamed_nets=(\d+) connected=(\d+)", (run / "sim_netlist.log").read_text())
        if not m:
            sys.exit(f"{run}: sim_netlist.tcl did not finish")
        return f, {"renamed": int(m.group(1)), "connected": int(m.group(2))}
    if 6 in steps:
        res["replay"] = res.get("replay", {})
        for run in runs:
            fsim, renamed = sim_netlist(run)
            sh([py, HERE / "chains.py", fsim, top, "--json", run / "chains.json"])
            ch = json.loads((run / "chains.json").read_text())
            rd = run / "replay"
            sh([py, HERE / "pattern2tb.py", fsim, top, run / "chains.json", full, A / f"{d}.map.json",
                model, rd, "--count", str(a.replay), "--resets", resets, "--clocks", ",".join(clocks)])
            out, t = sh(["bash", rd / "run.sh"])
            m = re.search(r"SCAN_REPLAY patterns=(\d+) chains=(\d+) longest=(\d+) unload_mismatch_cycles=(\d+) "
                          r"po_mismatch_patterns=(\d+)", out)
            res["replay"][run.name] = {"chains": len(ch["chains"]), "lengths": ch["lengths"],
                                       "flops": ch["flops"], "on_chains": ch["on_chains"],
                                       "chain_buffers": ch["chain_buffers"], "problems": ch["problems"],
                                       "patterns": int(m.group(1)), "unload_mismatch_cycles": int(m.group(4)),
                                       "po_mismatch_patterns": int(m.group(5)), "sim_s": round(t, 1),
                                       "sim_netlist_renamed_nets": renamed,
                                       "clock_outputs_not_compared": int(re.search(r"clock_outputs_not_compared=(\d+)", out).group(1))}
            fm = re.search(r"SCAN_FLUSH chains=\d+ lengths=\S+ cycles=(\d+) mismatches=(\d+)", out)
            res["replay"][run.name]["flush"] = {"cycles": int(fm.group(1)), "mismatches": int(fm.group(2))}
            print(f"{d} {run.name}: {res['replay'][run.name]}", flush=True)
            save()
    if 7 in steps and runs:
        run = runs[0]
        out, _ = sh([py, HERE / "inject_check.py", d, top, run, A, model, "--count", str(a.inject_count or a.replay or 100),
                     "--sample", str(a.inject), "--jobs", str(a.inject_jobs), "--seed", "1", "--resets", resets, "--clocks", ",".join(clocks),
                     "--final", sim_netlist(run)[0]])
        j = json.loads((run / "inject_check" / "inject.json").read_text())
        res["inject"] = {k: j[k] for k in ("patterns", "fault_free", "sampled", "seed", "agree", "cellsim_detected")}
        res["inject"]["run"] = run.name
        print(out.strip())
        save()
    if 8 in steps:
        res["mission"] = res.get("mission", {})
        act = {p: 1 - v for p, v in res["held_in_test"].items() if p != "test_mode"} | MISSION_RESETS.get(d, {})
        for run in runs:
            sh([py, HERE / "mission_check.py", synth, sim_netlist(run)[0], top, "--resets",
                ",".join(f"{p}={v}" for p, v in act.items()), "--clocks", ",".join(clocks), "--changes",
                str(a.mission), "--out", run / "mission", "--json", run / "mission" / "mission.json"]
               + (["--negative"] if run == runs[0] else []))
            res["mission"][run.name] = json.loads((run / "mission" / "mission.json").read_text())
            print(f"{d} {run.name} mission: {res['mission'][run.name]}", flush=True)
            save()
    print(json.dumps({k: res.get(k) for k in ("atalanta", "sat", "inject")}, indent=1)[:2500])


if __name__ == "__main__":
    main()
