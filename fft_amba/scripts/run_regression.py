#!/usr/bin/env python3
"""Regression runner: unit benches + full-accelerator matrix.

  python scripts/run_regression.py --suite unit
  python scripts/run_regression.py --suite smoke          (CI: a few minutes)
  python scripts/run_regression.py --suite full --jobs 12

Every run writes one JSON summary (schema "rtl-regression-v1": seed,
configuration, counts, PASS/FAIL) into results/regression/<suite>/, and the
suite writes <suite>_summary.json with the totals.  The schema is meant to
match Project 1's docs/interface.md once that file exists; until then it is
defined in docs/verification.md.

For full-accelerator runs the vector set is produced by
python/run_reference.py, the simulator compares bit-exactly on the fly,
and this script re-checks the RTL output dump independently in Python and
adds error statistics against the float FFT.
"""
from __future__ import annotations

import argparse
import concurrent.futures as cf
import json
import pathlib
import shutil
import sys
import time
import traceback

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import fftlib  # noqa: E402
from fftlib import ROOT  # noqa: E402

sys.path.insert(0, str(ROOT / "python"))
import generate_twiddles  # noqa: E402
import run_reference  # noqa: E402

DEFAULT = {"LOG2_N": 8, "W_INT": 22, "TW_W": 16, "ROUND_MODE": 2, "SCHEDULE": 0,
           "NATURAL_ORDER": 1}


# ---------------------------------------------------------------------------
# Test matrices
# ---------------------------------------------------------------------------
def unit_tests() -> list[dict]:
    t = [dict(bench="tb_fxp", params={}),
         dict(bench="tb_complex_mult", params={"A_W": 18, "B_W": 16}),
         dict(bench="tb_complex_mult", params={"A_W": 25, "B_W": 18}),
         dict(bench="tb_twiddle_rom", params={"TW_W": 16}, hex=16),
         dict(bench="tb_twiddle_rom", params={"TW_W": 12}, hex=12),
         dict(bench="tb_axis_register", params={}),
         dict(bench="tb_axi_lite_slave", params={})]
    for L, s, w, sc in [(6, 0, 17, 0), (6, 1, 18, 0), (6, 3, 20, 1), (6, 4, 20, 1), (6, 5, 20, 0),
                        (10, 0, 17, 0), (10, 9, 21, 1), (4, 2, 17, 1)]:
        for rm in ([2] if (L, s) != (6, 3) else [0, 1, 2, 3]):
            t.append(dict(bench="tb_fft_stage", params={"FFT_LOG2": L, "STAGE_INDEX": s, "IN_W": w,
                                                       "SCALE": sc, "ROUND_MODE": rm,
                                                       "BLOCKS": 40 if L == 10 else 200}))
    for L in (4, 6, 8, 10):
        t.append(dict(bench="tb_reorder_buffer", params={"LOG2_N": L, "FRAMES": 40 if L == 10 else 60}))
    for w, rm in [(20, 2), (24, 0), (24, 1), (24, 3), (16, 2), (26, 2)]:
        t.append(dict(bench="tb_output_scaler", params={"W_INT": w, "ROUND_MODE": rm}))
    for L, w, sch in [(4, 19, 0), (6, 20, 0), (8, 20, 0), (8, 25, 0), (8, 20, 1), (10, 20, 0)]:
        t.append(dict(bench="tb_fft_core", params={"LOG2_N": L, "W_INT": w, "SCHEDULE": sch},
                      vec=dict(test="random_mix", frames=12 if L < 10 else 6, seed=L)))
    return t


def top_tests(suite: str) -> list[dict]:
    """Full-accelerator runs: params (build), ref (vector generation),
    sim (plusargs), seed."""
    T = []

    def add(params, test, frames, seed, shift="random", p_in=100, p_out=100, errors="none",
            amp=None, extra=None, tlast_ignore=0, label=None):
        p = dict(DEFAULT, **params)
        T.append(dict(params=p, ref=dict(test=test, frames=frames, seed=seed, shift=shift,
                                         errors=errors, amp=amp, tlast_ignore=tlast_ignore),
                      sim=dict(p_in=p_in, p_out=p_out, **(extra or {})),
                      label=label or test))

    if suite == "smoke":
        add({"LOG2_N": 6}, "random_mix", 8, 1, p_in=70, p_out=60, extra={"regs": 1})
        add({}, "tone", 3, 2, shift="sweep")
        add({}, "random", 1, 3, label="single_frame_drain")
        return T

    sizes = [6, 7, 8, 9, 10]
    bp = [(100, 100), (70, 50), (40, 90), (90, 30)]
    # --- every size: directed vectors, random mix under backpressure, errors
    for L in sizes:
        P = {"LOG2_N": L}
        nfr = 4 if L >= 9 else 6
        for i, kind in enumerate(run_reference.DIRECTED):
            add(P, kind, nfr, 100 * L + i, shift="sweep", p_in=100 if i % 2 else 80,
                p_out=100 if i % 3 else 60)
        for j, (pi, po) in enumerate(bp):
            add(P, "random_mix", 24 if L <= 8 else 10, 1000 * L + j, shift="random",
                p_in=pi, p_out=po, label=f"random_mix_bp{pi}_{po}")
        add(P, "random", 16 if L <= 8 else 8, 2000 * L, shift="random", errors="mixed",
            p_in=80, p_out=70, label="frame_errors")
        add(P, "random", 1, 3000 * L, shift="fixed:3", label="single_frame_drain")
        add(P, "random", 40 if L <= 8 else 12, 4000 * L, shift="fixed:3", label="throughput")
    # --- 256-point feature runs
    P = {}
    add(P, "random_mix", 10, 51, extra={"regs": 1}, label="registers")
    add(P, "random", 12, 52, shift="fixed:2", errors="early", tlast_ignore=0, label="early_tlast")
    add(P, "random", 12, 53, shift="fixed:2", errors="missing", label="missing_tlast")
    add(P, "random", 12, 54, shift="fixed:2", errors="extra", label="extra_samples")
    add(P, "random", 10, 55, shift="fixed:2", errors="mixed", tlast_ignore=1, label="tlast_ignore",
        extra={"tlast_ignore": 1})
    add(P, "random_mix", 20, 56, shift="random", p_in=90, p_out=70,
        extra={"enable_toggle": 1}, label="enable_toggle")
    for k, (fr, bt) in enumerate([(2, 10), (5, 200), (0, 3), (7, 255)]):
        add(P, "random", 10, 60 + k, shift="fixed:3", p_in=85, p_out=65,
            extra={"reset": "soft", "reset_frame": fr, "reset_beat": bt}, label="soft_reset")
        add(P, "random", 10, 70 + k, shift="fixed:3", p_in=85, p_out=65,
            extra={"reset": "hard", "reset_frame": fr, "reset_beat": bt}, label="hard_reset")
    for s in range(7):          # every OUT_SHIFT (S_MAX = 6), loud and quiet signals
        add(P, "random_mix", 6, 80 + s, shift=f"fixed:{s}", p_in=95, p_out=80,
            label=f"out_shift_{s}")
    add(P, "near_overflow", 10, 90, shift="sweep", p_in=90, p_out=50, label="saturation")
    # --- arithmetic / architecture variants (N = 256)
    variants = [{"W_INT": 17}, {"W_INT": 18}, {"W_INT": 22}, {"W_INT": 25},
                {"W_INT": 20}, {"SCHEDULE": 1}, {"SCHEDULE": 1, "W_INT": 24},
                {"NATURAL_ORDER": 0}, {"NATURAL_ORDER": 0, "LOG2_N": 6},
                {"ROUND_MODE": 0}, {"ROUND_MODE": 1}, {"ROUND_MODE": 3},
                {"TW_W": 12}, {"TW_W": 18}, {"LOG2_N": 10, "W_INT": 27},
                {"LOG2_N": 2, "W_INT": 19}, {"LOG2_N": 3, "W_INT": 18}]
    for v in variants:
        tag = "_".join(f"{k.lower()}{val}" for k, val in v.items())
        add(v, "random_mix", 12, 500 + len(T), shift="random", p_in=80, p_out=70,
            label=f"variant_{tag}")
        add(v, "random", 6, 600 + len(T), shift="random", errors="mixed", p_in=90, p_out=60,
            label=f"variant_{tag}_errors")
        add(v, "near_overflow", 4, 700 + len(T), shift="sweep", label=f"variant_{tag}_ovf")
    # --- additional random seeds at the 256-point baseline
    for s in range(12):
        pi, po = bp[s % 4]
        add({}, "random_mix", 16, 9000 + s, shift="random", p_in=pi, p_out=po,
            label="random_seed")
    return T


# ---------------------------------------------------------------------------
def run_unit(t: dict, outdir: pathlib.Path, jobs_build: int) -> dict:
    exe = fftlib.build(t["bench"], t["params"], jobs_build)
    rid = t["bench"] + "_" + "_".join(f"{k}{v}" for k, v in t["params"].items())
    rdir = outdir / "runs" / rid
    if rdir.exists():
        shutil.rmtree(rdir)
    rdir.mkdir(parents=True)
    plus = [f"+json=result.json"]
    if "hex" in t:
        generate_twiddles.write_hex_tables(rdir / "hex", t["hex"])
        plus.append("+hexdir=hex")
    if "vec" in t:
        cfg = fftlib.cfg_from_params({"LOG2_N": t["params"]["LOG2_N"], "W_INT": t["params"]["W_INT"],
                                      "SCHEDULE": t["params"].get("SCHEDULE", 0)})
        v = run_reference.build(cfg, t["vec"]["test"], t["vec"]["frames"], t["vec"]["seed"], "fixed:0")
        meta = run_reference.write_set(rdir / "vec", v)
        plus += [f"+vec=vec", f"+n_stim={meta['n_stim']}", f"+n_exp={meta['n_exp']}",
                 f"+n_frames={meta['n_frames']}"]
    rc, dt = fftlib.run_sim(exe, plus, rdir)
    res = json.loads((rdir / "result.json").read_text()) if (rdir / "result.json").exists() else {
        "result": "FAIL", "counts": {}}
    res.update(run_id=rid, params=t["params"], wall_s=round(dt, 2), returncode=rc)
    if rc != 0:
        res["result"] = "FAIL"
    return res


def run_top(t: dict, idx: int, outdir: pathlib.Path, jobs_build: int, keep: bool) -> dict:
    p = t["params"]
    exe = fftlib.build("tb_fft", p, jobs_build)
    cfg = fftlib.cfg_from_params(p)
    rid = f"{idx:04d}_{t['label']}_n{cfg.n}_s{t['ref']['seed']}"
    rdir = outdir / "runs" / rid
    if rdir.exists():
        shutil.rmtree(rdir)
    rdir.mkdir(parents=True)
    r = t["ref"]
    v = run_reference.build(cfg, r["test"], r["frames"], r["seed"], r["shift"], r["amp"],
                            r["errors"], bool(r["tlast_ignore"]))
    meta = run_reference.write_set(rdir / "vec", v)
    s = t["sim"]
    plus = [f"+vec=vec", f"+n_stim={meta['n_stim']}", f"+n_exp={meta['n_exp']}",
            f"+n_frames={meta['n_frames']}", f"+exp_early={meta['exp_early_tlast']}",
            f"+exp_missing={meta['exp_missing_tlast']}", f"+exp_sat={meta['exp_sat_total']}",
            f"+seed={r['seed']}", f"+test={t['label']}", "+json=result.json",
            "+out=rtl_out.hex"] + [f"+{k}={val}" for k, val in s.items()]
    rc, dt = fftlib.run_sim(exe, plus, rdir)
    res = json.loads((rdir / "result.json").read_text()) if (rdir / "result.json").exists() else {
        "result": "FAIL", "counts": {}}
    res.update(run_id=rid, params=p, wall_s=round(dt, 2), returncode=rc,
               stimulus=dict(test=r["test"], shift_policy=r["shift"], errors=r["errors"],
                             shifts=meta["shifts"]))
    skipped = res.get("counts", {}).get("skipped", 0)
    res["numerical"] = fftlib.numerical_metrics(rdir, cfg, n_skipped_frames=int(skipped > 0 or
                                                                                "reset" in s))
    if rc != 0:
        res["result"] = "FAIL"
    if res["numerical"].get("python_bitexact") is False:
        res["result"] = "FAIL"
    if res["result"] == "PASS" and not keep:
        shutil.rmtree(rdir / "vec", ignore_errors=True)
        (rdir / "rtl_out.hex").unlink(missing_ok=True)
    return res


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--suite", default="smoke", choices=["unit", "smoke", "full"])
    ap.add_argument("--jobs", type=int, default=8)
    ap.add_argument("--keep", action="store_true", help="keep vectors of passing runs")
    ap.add_argument("--filter", default="", help="only runs whose label contains this")
    a = ap.parse_args(argv)

    outdir = ROOT / "results" / "regression" / a.suite
    if outdir.exists():
        shutil.rmtree(outdir)
    outdir.mkdir(parents=True)
    log = lambda m: print(m, flush=True)  # noqa: E731
    t0 = time.time()

    if a.suite == "unit":
        tests = [("unit", t) for t in unit_tests()]
    else:
        tests = [("top", t) for t in top_tests(a.suite) if a.filter in t["label"]]

    # build distinct configurations first (parallel builds, few threads each)
    keys = {}
    for kind, t in tests:
        bench = t["bench"] if kind == "unit" else "tb_fft"
        keys[(bench, tuple(sorted(t["params"].items())))] = (bench, t["params"])
    log(f"{len(tests)} runs, {len(keys)} builds")
    with cf.ThreadPoolExecutor(max_workers=max(1, a.jobs // 3)) as ex:
        futs = [ex.submit(fftlib.build, b, p, 4, log) for b, p in keys.values()]
        for f in futs:
            try:
                f.result()
            except RuntimeError as e:       # reported again as a failed run below
                log(f"BUILD FAIL: {e}")

    results = []
    with cf.ThreadPoolExecutor(max_workers=a.jobs) as ex:
        futs = {}
        for i, (kind, t) in enumerate(tests):
            if kind == "unit":
                futs[ex.submit(run_unit, t, outdir, 2)] = t
            else:
                futs[ex.submit(run_top, t, i, outdir, 2, a.keep)] = t
        for f in cf.as_completed(futs):
            try:
                r = f.result()
            except Exception:  # noqa: BLE001
                r = {"result": "FAIL", "run_id": str(futs[f].get("label", futs[f].get("bench"))),
                     "error": traceback.format_exc()}
            results.append(r)
            (outdir / f"{r['run_id']}.json").write_text(json.dumps(r, indent=1) + "\n")
            c = r.get("counts", {})
            log(f"{r['result']:4s} {r['run_id']}  "
                + " ".join(f"{k}={c[k]}" for k in ("frames_out", "compared", "mismatches",
                                                  "checks", "errors", "assert_failures") if k in c))

    # roll-up
    tot = {"runs": len(results), "pass": sum(r["result"] == "PASS" for r in results)}
    tot["fail"] = tot["runs"] - tot["pass"]
    agg_keys = ["frames_out", "samples_in", "samples_out", "compared", "mismatches", "unexpected",
                "missing", "stat_checks", "stat_mismatches", "assert_failures", "check_failures",
                "checks", "errors", "scale_writes", "axil_writes", "axil_reads"]
    for k in agg_keys:
        vals = [r.get("counts", {}).get(k) for r in results]
        if any(v is not None for v in vals):
            tot[k] = int(sum(v for v in vals if v is not None))
    tot["seeds"] = sorted({r.get("seed") for r in results if r.get("seed") is not None})
    tot["configs"] = sorted({json.dumps(r.get("params", {}), sort_keys=True) for r in results})
    tot["backpressure_runs"] = sum(1 for r in results
                                   if r.get("config", {}).get("p_out", 100) < 100)
    summary = {"schema": "rtl-regression-summary-v1", "project": "fft_amba", "suite": a.suite,
               "wall_s": round(time.time() - t0, 1), "tools": fftlib.tool_versions(),
               "totals": tot, "failed_runs": [r["run_id"] for r in results if r["result"] != "PASS"]}
    (ROOT / "results" / "regression" / f"{a.suite}_summary.json").write_text(
        json.dumps(summary, indent=1) + "\n")
    log(f"\n{a.suite}: {tot['pass']}/{tot['runs']} passed in {summary['wall_s']} s")
    return 0 if tot["fail"] == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
