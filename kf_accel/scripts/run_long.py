#!/usr/bin/env python3
"""The long runs (Phase 7): >= 10^6 filter steps of kf_core compared with the model, step by step.

    python3 scripts/run_long.py [--jobs 12] [--seeds 10] [--steps 8400]

Generates build/vectors/core_long_<system>_l<lanes>.txt with python/gen_core_long.py (one process
per system), then runs each file on the block test at its lane count with random stream stalls.
Every step compares the output words, the hash of the whole stored state (H) and the counters (C);
each seed ends with a word-by-word read-back and a STEP_COUNT check. Writes results/long_runs.json.
"""

import argparse
import concurrent.futures as cf
import json
import pathlib
import subprocess
import sys
import time

ROOT = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
sys.path.insert(0, str(ROOT / "python"))
import gen_core_long as G  # noqa: E402
import run_regression as R  # noqa: E402

DEPTH = {1: 1024, 2: 512, 4: 256, 8: 128}


def generate(name, seeds, steps):
    r = subprocess.run([sys.executable, "gen_core_long.py", "--seeds", str(seeds), "--steps", str(steps),
                        "--systems", name], cwd=ROOT / "python", capture_output=True, text=True)
    if r.returncode:
        sys.exit(f"generation of {name} failed:\n{r.stderr[-2000:]}")
    return r.stdout.strip()


def simulate(exe, name, lanes, expect):
    t0 = time.time()
    vec = f"build/vectors/core_long_{name}_l{lanes}.txt"
    r = subprocess.run([str(exe), "+verilator+rand+reset+2", f"+vec={vec}"], cwd=ROOT, capture_output=True,
                       text=True, timeout=7200)
    log = r.stdout + r.stderr
    (ROOT / "results" / "rtl").mkdir(parents=True, exist_ok=True)
    (ROOT / "results" / "rtl" / f"long_{name}_l{lanes}.log").write_text(log)
    stats = {}
    for line in log.splitlines():
        if line.startswith("STATS "):
            stats = {k: int(v) for k, v in (kv.split("=") for kv in line.split()[1:])}
    # every step of every seed must have run and been hashed (a short run would check less, findings N21)
    ok = ("RESULT: PASS" in log and "[FAIL]" not in log and r.returncode == 0
          and stats.get("steps") == expect and stats.get("hashes") == expect)
    return {"system": name, "lanes": lanes, "result": "PASS" if ok else "FAIL", **stats,
            "wall_s": round(time.time() - t0, 1)}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--jobs", type=int, default=2)
    ap.add_argument("--seeds", type=int, default=10)
    ap.add_argument("--steps", type=int, default=8400)
    a = ap.parse_args()
    plan = [(nm, G.LANES[i % 4]) for i, nm in enumerate(G.SYSTEMS)]
    t0 = time.time()
    with cf.ThreadPoolExecutor(max_workers=a.jobs) as ex:
        for line in ex.map(lambda p: generate(p[0], a.seeds, a.steps), plan):
            print(line, flush=True)
    print(f"generated in {time.time() - t0:.0f} s", flush=True)
    exes = {l: R.build("tb_kf_core", {"LANES": l, "DEPTH": DEPTH[l]}) for l in sorted({l for _, l in plan})}
    with cf.ThreadPoolExecutor(max_workers=a.jobs) as ex:
        res = list(ex.map(lambda p: simulate(exes[p[1]], *p, a.seeds * a.steps), plan))
    for r in res:
        print(f"{r['result']}  {r['system']:18s} L{r['lanes']}  steps {r.get('steps', 0):6d}  hashes {r.get('hashes', 0):6d}  "
              f"outputs {r.get('outputs', 0):7d}  {r['wall_s']:6.0f} s", flush=True)
    steps = sum(r.get("steps", 0) for r in res)
    hashes = sum(r.get("hashes", 0) for r in res)
    npass = sum(r["result"] == "PASS" for r in res)
    out = {"schema": "kf-long-v1", "seeds_per_system": a.seeds, "steps_per_seed": a.steps, "files": len(res),
           "pass": npass, "steps": steps, "state_hashes": hashes,
           "outputs": sum(r.get("outputs", 0) for r in res), "runs": res}
    (ROOT / "results" / "long_runs.json").write_text(json.dumps(out, indent=1) + "\n")
    print(f"kf_accel long runs: {npass}/{len(res)} files pass, {steps} steps, {hashes} state hashes compared")
    return 0 if npass == len(res) else 1


if __name__ == "__main__":
    sys.exit(main())
