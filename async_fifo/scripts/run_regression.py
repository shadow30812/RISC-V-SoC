#!/usr/bin/env python3
"""run_regression.py -- seed x clock-ratio x parameter x profile regression.

Suites
  smoke   baseline configuration, 3 clock pairs, mixed profile, plus one
          AXI4-Stream run (CI)
  full    every PARAM_CONFIGS entry x every CLOCK_MATRIX entry x every
          traffic profile (afifo_lib)

Each run writes results/regression/<suite>/<run_id>.json (rtl-regression-v1)
and its log under results/regression/<suite>/logs/. The roll-up
results/regression/<suite>_summary.json (rtl-regression-summary-v1) carries
the totals, coverage closure per configuration, tool versions and the list
of failed runs. Seeds are deterministic: run i of a suite uses seed
SEED_BASE[suite] + i, so any run reproduces from its JSON alone.

Usage: python3 scripts/run_regression.py --suite full --jobs 8
"""

from __future__ import annotations

import argparse
import concurrent.futures as cf
import time

import afifo_lib as L

SEED_BASE = {"smoke": 1000, "full": 100000}


def plan(suite: str) -> list[dict]:
    runs = []
    if suite == "smoke":
        for clk in ("w5_r11", "w11_r7", "w100M_r99M5"):
            runs.append({"cfg": "d32_a4", "clk": clk, "prof": 10})
        runs.append({"cfg": "axis_d33_a8", "clk": "w7_r13", "prof": 10})
    else:
        for cfg in L.PARAM_CONFIGS:
            for clk in L.CLOCK_MATRIX:
                for prof in L.PROFILES:
                    runs.append({"cfg": cfg, "clk": clk, "prof": prof})
    for i, r in enumerate(runs):
        r["seed"] = SEED_BASE[suite] + i
        r["id"] = f"{i:04d}_{r['cfg']}_{r['clk']}_{L.PROFILES[r['prof']]}_s{r['seed']}"
    return runs


def writes_for(cfg: str, suite: str) -> int:
    depth = 1 << L.PARAM_CONFIGS[cfg][1]
    base = 1500 if suite == "full" else 3000
    return max(base, 12 * depth)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--suite", choices=("smoke", "full"), default="smoke")
    ap.add_argument("--jobs", type=int, default=8)
    a = ap.parse_args()

    t_start = time.time()
    runs = plan(a.suite)
    out = L.RESULTS / "regression" / a.suite
    logs = out / "logs"
    logs.mkdir(parents=True, exist_ok=True)
    for old in out.glob("*.json"):
        old.unlink()

    # Build every configuration once
    exes = {}
    for cfg in sorted({r["cfg"] for r in runs}):
        dw, aw, ss, lvl, kind = L.PARAM_CONFIGS[cfg]
        exes[cfg] = L.build("tb_async_fifo", {"DATA_WIDTH": dw, "ADDR_WIDTH": aw, "SYNC_STAGES": ss,
                                              "EN_LEVEL": lvl, "DUT_KIND": kind}, quiet=False)

    def one(r):
        wper, rper, _ = L.CLOCK_MATRIX[r["clk"]]
        d = L.run(exes[r["cfg"]],
                  {"SEED": r["seed"], "PROFILE": r["prof"], "WRITES": writes_for(r["cfg"], a.suite),
                   "WPER_PS": wper, "RPER_PS": rper},
                  out / f"{r['id']}.json", logs / f"{r['id']}.log")
        d["run_id"] = r["id"]
        d["matrix"] = {"param_config": r["cfg"], "clock_config": r["clk"], "profile": r["prof"]}
        L.write_json(out / f"{r['id']}.json", d)
        return r, d

    results = []
    with cf.ThreadPoolExecutor(max_workers=a.jobs) as ex:
        for n, (r, d) in enumerate(ex.map(one, runs), 1):
            results.append((r, d))
            if d.get("result") != "PASS" or n % 100 == 0 or n == len(runs):
                print(f"[{n}/{len(runs)}] {r['id']}: {d.get('result')}", flush=True)

    # ------------------------------------------------------------- roll-up
    keys_counts = ("wr_attempted", "wr_accepted", "wr_rejected_full", "rd_attempted", "rd_accepted",
                   "rd_rejected_empty", "compared", "mismatches", "overflows", "underflows",
                   "missing", "flushed", "resets", "assert_failures", "check_failures", "deadlock",
                   "monitor_inconsistent")
    tot = {k: 0 for k in keys_counts}
    tot.update(runs=len(results), pass_=0, fail=0, wclk_cycles=0, rclk_cycles=0, sim_time_ns=0.0,
               sva_evaluations=0, gray_transitions=0, gray_src_transitions=0, gray_violations=0,
               gray_multistep=0, sim_wall_s=0.0)
    cov = {}  # config -> union of bins
    per_cfg = {}
    per_clk = {}
    failed = []
    props = {}
    for r, d in results:
        ok = d.get("result") == "PASS"
        tot["pass_" if ok else "fail"] += 1
        tot["sim_wall_s"] += d.get("wall_s", 0.0)
        c = d.get("counts", {})
        for k in keys_counts:
            tot[k] += int(c.get(k, 0))
        t = d.get("timing", {})
        tot["wclk_cycles"] += int(t.get("wclk_cycles", 0))
        tot["rclk_cycles"] += int(t.get("rclk_cycles", 0))
        tot["sim_time_ns"] += float(t.get("sim_time_ns", 0.0))
        s = d.get("sva", {})
        tot["sva_evaluations"] += int(s.get("evaluations", 0))
        for k in ("gray_transitions", "gray_src_transitions", "gray_violations", "gray_multistep"):
            tot[k] += int(s.get(k, 0))
        props[r["cfg"]] = int(s.get("properties", 0))
        for grp, key in ((per_cfg, r["cfg"]), (per_clk, r["clk"])):
            g = grp.setdefault(key, {"runs": 0, "pass": 0})
            g["runs"] += 1
            g["pass"] += int(ok)
        cv = d.get("coverage", {})
        u = cov.setdefault(r["cfg"], {"bins_defined": cv.get("bins_defined", 0), "scalar": set(),
                                      "occ": set()})
        for b in ("full_asserted", "empty_asserted", "write_while_full", "read_while_empty",
                  "simultaneous", "wrap_w", "wrap_r", "reset_during_traffic"):
            if cv.get(b, 0):
                u["scalar"].add(b)
        for lvl, n in enumerate(cv.get("occupancy_hist", [])):
            if n:
                u["occ"].add(lvl)
        if not ok:
            failed.append({"run_id": r["id"], "seed": r["seed"],
                           "first_failure": d.get("first_failure"), "error": d.get("error")})

    tot["pass"] = tot.pop("pass_")
    cov_out = {k: {"bins_hit": len(v["scalar"]) + len(v["occ"]), "bins_defined": v["bins_defined"]}
               for k, v in cov.items()}
    summary = {
        "schema": "rtl-regression-summary-v1",
        "project": "async_fifo",
        "suite": a.suite,
        "wall_s": round(time.time() - t_start, 1),
        "tools": L.tool_versions(),
        "totals": {**tot, "attempted_ops": tot["wr_attempted"] + tot["rd_attempted"],
                   "accepted_ops": tot["wr_accepted"] + tot["rd_accepted"],
                   "seeds": len(results), "seed_range": [runs[0]["seed"], runs[-1]["seed"]],
                   "param_configs": len(per_cfg), "clock_configs": len(per_clk)},
        "per_param_config": per_cfg,
        "per_clock_config": per_clk,
        "coverage": cov_out,
        "sva_properties_per_config": props,
        "failed_runs": failed,
    }
    L.write_json(L.RESULTS / "regression" / f"{a.suite}_summary.json", summary)
    print(f"{a.suite}: {tot['pass']}/{tot['runs']} passed, {tot['compared']} words compared, "
          f"{tot['mismatches']} mismatches, {tot['assert_failures']} assertion failures, "
          f"{summary['wall_s']} s")
    return 0 if tot["fail"] == 0 else 1


if __name__ == "__main__":
    raise SystemExit(main())
