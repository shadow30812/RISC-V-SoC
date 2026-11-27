#!/usr/bin/env python3
"""Throughput and latency from RTL simulation (Phase 8/10 metrics).

Definitions (docs/results.md):
  first-sample latency  cycles from the s_axis handshake of a frame's first
                        sample to m_axis_tvalid rising for that frame's
                        first output sample (X[0])
  frame latency         cycles from that first input handshake to the
                        handshake of the frame's last output sample
  input rate            accepted input samples per cycle between the first
                        and last input handshake (continuous source,
                        s_axis_tvalid always high)
  cycles per FFT        N / input rate in steady state

For every N the testbench streams FRAMES back-to-back frames with
s_axis_tvalid held high and m_axis_tready high with probability p
(p = 100, 90, 75, 50, 25 %).  Samples/s and FFTs/s use the post-route Fmax
from results/synthesis.json.  All runs are bit-exact checked as usual.
Outputs results/throughput_latency.json and docs/img/throughput_vs_ready.png.
"""
from __future__ import annotations

import concurrent.futures as cf
import json
import pathlib
import shutil
import sys

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import fftlib  # noqa: E402
from fftlib import ROOT  # noqa: E402

sys.path.insert(0, str(ROOT / "python"))
import run_reference  # noqa: E402

P_READY = [100, 90, 75, 50, 25]


def one(log2n: int, p_out: int) -> dict:
    params = {"LOG2_N": log2n, "W_INT": 22, "TW_W": 16, "ROUND_MODE": 2, "SCHEDULE": 0,
              "NATURAL_ORDER": 1}
    exe = fftlib.build("tb_fft", params, 4)
    cfg = fftlib.cfg_from_params(params)
    frames = 32 if log2n <= 8 else 12
    wd = ROOT / "sim" / "work_tl" / f"n{cfg.n}_p{p_out}"
    if wd.exists():
        shutil.rmtree(wd)
    wd.mkdir(parents=True)
    v = run_reference.build(cfg, "random", frames, 77 + log2n, "fixed:4")
    m = run_reference.write_set(wd / "vec", v)
    rc, _ = fftlib.run_sim(exe, ["+vec=vec", f"+n_stim={m['n_stim']}", f"+n_exp={m['n_exp']}",
                                 f"+n_frames={m['n_frames']}", f"+exp_sat={m['exp_sat_total']}",
                                 "+p_in=100", f"+p_out={p_out}", "+seed=5", "+json=r.json"], wd)
    r = json.loads((wd / "r.json").read_text())
    t = r["timing"]
    out = {"n": cfg.n, "p_ready": p_out, "result": r["result"], "frames": frames,
           "in_rate": t["in_rate"], "out_rate": t["out_rate"],
           "latency_first_min": t["latency_first_min"], "latency_first_max": t["latency_first_max"],
           "frame_latency_min": t["frame_latency_min"], "frame_latency_max": t["frame_latency_max"]}
    shutil.rmtree(wd / "vec", ignore_errors=True)
    return out


def single_frame(log2n: int) -> dict:
    """Isolated frame: latency without pipelining effects, and drain."""
    params = {"LOG2_N": log2n, "W_INT": 22, "TW_W": 16, "ROUND_MODE": 2, "SCHEDULE": 0,
              "NATURAL_ORDER": 1}
    exe = fftlib.build("tb_fft", params, 4)
    cfg = fftlib.cfg_from_params(params)
    wd = ROOT / "sim" / "work_tl" / f"n{cfg.n}_single"
    if wd.exists():
        shutil.rmtree(wd)
    wd.mkdir(parents=True)
    v = run_reference.build(cfg, "random", 1, 3, "fixed:4")
    m = run_reference.write_set(wd / "vec", v)
    fftlib.run_sim(exe, ["+vec=vec", f"+n_stim={m['n_stim']}", f"+n_exp={m['n_exp']}",
                         "+n_frames=1", f"+exp_sat={m['exp_sat_total']}", "+json=r.json"], wd)
    r = json.loads((wd / "r.json").read_text())
    shutil.rmtree(wd / "vec", ignore_errors=True)
    return {"n": cfg.n, "result": r["result"], "latency_first": r["timing"]["latency_first_min"],
            "frame_latency": r["timing"]["frame_latency_min"], "drain_cycles": r["timing"]["drain_cycles"]}


def main() -> int:
    syn = {}
    sj = ROOT / "results" / "synthesis.json"
    if sj.exists():
        for p in json.loads(sj.read_text())["points"]:
            if p["name"].startswith("n") and p["name"][1:].isdigit() and "fmax_mhz" in p.get("vivado", {}):
                syn[int(p["name"][1:])] = p["vivado"]["fmax_mhz"]
    jobs = [(L, p) for L in range(6, 11) for p in P_READY]
    with cf.ThreadPoolExecutor(max_workers=8) as ex:
        rows = list(ex.map(lambda a: one(*a), jobs))
        singles = list(ex.map(single_frame, range(6, 11)))
    for r in rows:
        f = syn.get(r["n"])
        r["fmax_mhz"] = f
        if f and r["in_rate"] > 0:
            r["msamples_per_s_at_fmax"] = r["in_rate"] * f
            r["cycles_per_fft"] = r["n"] / r["in_rate"]
            r["kffts_per_s_at_fmax"] = f * 1e3 * r["in_rate"] / r["n"]
    res = {"rows": rows, "single_frame": singles}
    (ROOT / "results" / "throughput_latency.json").write_text(json.dumps(res, indent=1) + "\n")
    for s in singles:
        print(s)
    for r in rows:
        if r["p_ready"] == 100:
            print(r)
    import matplotlib
    matplotlib.use("Agg")
    import matplotlib.pyplot as plt
    fig, ax = plt.subplots(figsize=(6, 4))
    for n in sorted({r["n"] for r in rows}):
        q = [r for r in rows if r["n"] == n]
        ax.plot([r["p_ready"] / 100 for r in q], [r["in_rate"] for r in q], "o-", label=f"N={n}")
    ax.plot([0.25, 1], [0.25, 1], "k:", lw=.8, label="rate = P(ready)")
    ax.set_xlabel("P(m_axis_tready = 1)"); ax.set_ylabel("accepted input samples / cycle")
    ax.set_title("Throughput under random output backpressure"); ax.grid(alpha=.3); ax.legend(fontsize=7)
    fig.tight_layout(); fig.savefig(ROOT / "docs" / "img" / "throughput_vs_ready.png", dpi=120)
    return 0 if all(r["result"] == "PASS" for r in rows + singles) else 1


if __name__ == "__main__":
    sys.exit(main())
