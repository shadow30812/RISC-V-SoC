#!/usr/bin/env python3
"""kf_accel RTL regression (Verilator).

    python3 scripts/run_regression.py [--only tb_kf_arith] [--jobs 2]

Benches and their parameter sets are in BENCHES. Per run: results/rtl/<run>.json
(rtl-regression-v1, as in every project of the portfolio); summary:
results/rtl_summary.json.
"""

import argparse
import concurrent.futures as cf
import json
import pathlib
import subprocess
import sys
import time

ROOT = pathlib.Path(__file__).resolve().parents[1]
BUILD = ROOT / "build" / "sim"
RESULTS = ROOT / "results" / "rtl"

CORE_SYSTEMS = ("cartpole", "pwm_dac", "rand_n2_nominal", "rand_n3_nominal", "rand_n4_nominal", "rand_n6_nominal",
                "rand_n8_nominal", "rand_n4_q_small", "rand_n4_q_large", "rand_n4_light", "rand_n6_ill_p0",
                "rand_n6_nonnormal")

BENCHES = {
    "tb_kf_arith": {"files": ["rtl/kf_arith.sv", "tb/unit/tb_kf_arith.sv"],
                    "runs": [{"W": w} for w in (16, 18, 25, 32)]},
    # every study system (python/gen_core_vectors.py) at every lane count; DEPTH covers the program
    "tb_kf_core": {"files": ["rtl/kf_arith.sv", "rtl/kf_core.sv", "tb/unit/tb_kf_core.sv"],
                   "runs": [{"LANES": l, "DEPTH": d, "_vec": f"core_{s}_l{l}"}
                            for l, d in ((1, 1024), (2, 512), (4, 256), (8, 128))
                            for s in CORE_SYSTEMS]
                           # streams that never stall: CYCLES_LAST_STEP must equal kf_program.cost_rtl
                           + [{"LANES": l, "DEPTH": d, "_vec": f"core_{s}_l{l}", "_args": "+stall=0"}
                              for l, d in ((1, 1024), (4, 256), (8, 128)) for s in CORE_SYSTEMS]
                           # failure paths and host-port edges (python/gen_core_directed.py)
                           # W = 22, the runner-up of the numerics study (findings N19): a verified build option
                           + [{"W": 22, "LANES": 4, "DEPTH": 256, "_vec": f"core_{s}_l4_w22", "_args": a}
                              for s in CORE_SYSTEMS for a in ("", "+stall=0")]
                           # the Joseph-form programs: other microcode on the same hardware (the largest program, 55 words)
                           + [{"LANES": 4, "DEPTH": 256, "_vec": f"core_{s}_l4_joseph", "_args": a}
                              for s in CORE_SYSTEMS for a in ("", "+stall=0")]
                           # every GEMM shape 1..8 x 1..8 x 1..8 with every option, RECIP / IN / OUT between them
                           # (python/gen_core_random.py), at every lane count and at W = 22
                           + [{"LANES": l, "DEPTH": d, "_vec": f"core_random_l{l}", "_args": a}
                              for l, d in ((1, 1024), (2, 512), (4, 256), (8, 128)) for a in ("", "+stall=0")]
                           + [{"W": 22, "LANES": 4, "DEPTH": 256, "_vec": "core_random_l4_w22", "_args": a}
                              for a in ("", "+stall=0")]
                           + [{"LANES": 4, "DEPTH": 256, "_vec": "core_directed"},
                              {"LANES": 4, "DEPTH": 256, "_vec": "core_directed", "_args": "+stall=0"}]},
    # Phase 5: the same command files through AXI4-Lite and AXI4-Stream with Project 2's protocol checkers,
    # plus BATCH mode and the register map
    "tb_kf_top": {"files": ["../fft_amba/tb/assertions/sva_pkg.sv", "../fft_amba/rtl/axi_lite_slave.sv",
                            "../fft_amba/tb/assertions/axil_protocol_sva.sv",
                            "../fft_amba/tb/assertions/axis_protocol_sva.sv", "rtl/kf_arith.sv", "rtl/kf_core.sv",
                            "rtl/kf_top.sv", "tb/unit/tb_kf_top.sv"],
                  "runs": [{"LANES": 4, "DEPTH": 256, "_vec": v, "_args": a}
                           for v, a in (("core_cartpole_l4", ""), ("core_cartpole_l4", "+stall=0"),
                                        ("core_rand_n8_nominal_l4", ""), ("core_rand_n4_q_large_l4", ""),
                                        ("core_directed", ""), ("core_directed", "+stall=0"),
                                        ("core_batch_cartpole_l4", ""), ("core_batch_rand_n8_nominal_l4", ""))]},
}


def build(bench, params):
    """the simulator for one parameter set (vector files are run arguments, see build_tag)"""
    params = {k: v for k, v in params.items() if not k.startswith("_")}
    tag = bench + "".join(f"_{k}{v}" for k, v in sorted(params.items()))
    mdir = BUILD / tag
    exe = mdir / "sim_tb"
    srcs = [ROOT / f for f in BENCHES[bench]["files"]]
    if exe.exists() and exe.stat().st_mtime > max(f.stat().st_mtime for f in srcs):
        return exe
    mdir.mkdir(parents=True, exist_ok=True)
    cmd = ["verilator", "--binary", "--timing", "--assert", "--x-assign", "unique", "--x-initial", "unique", "-Wno-fatal", "-Wno-lint", "-Wno-style", "--top-module",
           bench, "--Mdir", str(mdir.relative_to(ROOT)), "-o", "sim_tb", "-j", "2", "-MAKEFLAGS", "CURDIR=obj",
           *[f"-G{k}={v}" for k, v in params.items()], *BENCHES[bench]["files"]]
    r = subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True)
    if r.returncode or not exe.exists():
        sys.exit(f"build of {tag} failed:\n{r.stdout[-3000:]}\n{r.stderr[-3000:]}")
    return exe


def build_tag(bench, params):
    run_args = [f"+vec=build/vectors/{params['_vec']}.txt"] if "_vec" in params else []
    run_args += params.get("_args", "").split()
    tag = bench + "".join(f"_{k}{v}" for k, v in sorted(params.items()) if not k.startswith("_"))
    tag += f"_{params['_vec']}" if "_vec" in params else ""
    tag += "".join("_" + x.strip("+").replace("=", "") for x in params.get("_args", "").split())
    return tag, run_args


def run(exe, tag, args=()):
    t0 = time.time()
    # uninitialised flops and memories start random (--x-initial unique), so unwritten scratchpad
    # words are garbage, as they can be in hardware after an earlier program
    r = subprocess.run([str(exe), "+verilator+rand+reset+2", *args], cwd=ROOT, capture_output=True, text=True, timeout=1800)
    log = r.stdout + r.stderr
    RESULTS.mkdir(parents=True, exist_ok=True)
    (RESULTS / f"{tag}.log").write_text(log)
    ok = "RESULT: PASS" in log and r.returncode == 0 and "[FAIL]" not in log
    stats = {}
    for line in log.splitlines():
        if line.startswith("STATS "):
            for kv in line.split()[1:]:
                k, v = kv.split("=")
                stats[k] = int(v)
    # a command-file run that executed nothing has checked nothing (findings N21)
    if any(x.startswith("+vec=") for x in args) and stats.get("steps", 0) == 0:
        ok = False
    rec = {"schema": "rtl-regression-v1", "project": "kf_accel", "bench": "_".join(tag.split("_")[:3]), "test": tag, "seed": 0,
           "config": {"tag": tag}, "counts": {**stats, "mismatches": stats.get("check_failures", 0),
                                              "assert_failures": 0}, "result": "PASS" if ok else "FAIL",
           "wall_s": round(time.time() - t0, 2)}
    (RESULTS / f"{tag}.json").write_text(json.dumps(rec, indent=1) + "\n")
    return rec


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--only", default="")
    ap.add_argument("--jobs", type=int, default=2)
    a = ap.parse_args()
    subprocess.run([sys.executable, str(ROOT / "python" / "gen_arith_vectors.py")], cwd=ROOT / "python", check=True,
                   capture_output=True)
    if not a.only or "tb_kf_core" in a.only or "tb_kf_top" in a.only:
        for lanes in (1, 2, 4, 8):
            subprocess.run([sys.executable, str(ROOT / "python" / "gen_core_vectors.py"), "--lanes", str(lanes),
                            "--systems", ",".join(CORE_SYSTEMS)], cwd=ROOT / "python", check=True, capture_output=True)
        subprocess.run([sys.executable, str(ROOT / "python" / "gen_core_vectors.py"), "--lanes", "4", "--form", "joseph",
                        "--systems", ",".join(CORE_SYSTEMS)], cwd=ROOT / "python", check=True, capture_output=True)
        subprocess.run([sys.executable, str(ROOT / "python" / "gen_core_vectors.py"), "--lanes", "4", "--w", "22",
                        "--systems", ",".join(CORE_SYSTEMS)], cwd=ROOT / "python", check=True, capture_output=True)
        subprocess.run([sys.executable, str(ROOT / "python" / "gen_core_directed.py")], cwd=ROOT / "python", check=True,
                       capture_output=True)
        for w in (18, 22):
            subprocess.run([sys.executable, str(ROOT / "python" / "gen_core_random.py"), "--w", str(w), "--lanes",
                            *(["1", "2", "4", "8"] if w == 18 else ["4"])], cwd=ROOT / "python", check=True,
                           capture_output=True)
        subprocess.run([sys.executable, str(ROOT / "python" / "gen_core_vectors.py"), "--batch", "--systems",
                        "cartpole,rand_n8_nominal"], cwd=ROOT / "python", check=True, capture_output=True)
    jobs, built = [], {}
    for b, spec in BENCHES.items():
        if a.only and b not in a.only.split(","):
            continue
        for p in spec["runs"]:
            key = (b, tuple(sorted((k, v) for k, v in p.items() if not k.startswith("_"))))
            if key not in built:            # one build per parameter set, many vector files
                built[key] = build(b, p)
            jobs.append((built[key], *build_tag(b, p)))
    recs = []
    with cf.ThreadPoolExecutor(max_workers=a.jobs) as ex:
        for rec in ex.map(lambda j: run(*j), jobs):
            recs.append(rec)
            print(f"{rec['result']}  {rec['test']:24s} {rec['counts']}")
    s = {"schema": "rtl-regression-summary-v1", "project": "kf_accel", "runs": len(recs),
         "pass": sum(r["result"] == "PASS" for r in recs), "records": [r["test"] for r in recs]}
    (ROOT / "results" / ("rtl_only_summary.json" if a.only else "rtl_summary.json")).write_text(json.dumps(s, indent=1) + "\n")
    print(f"kf_accel RTL: {s['pass']}/{s['runs']} runs pass")
    return 0 if s["pass"] == s["runs"] else 1


if __name__ == "__main__":
    sys.exit(main())
