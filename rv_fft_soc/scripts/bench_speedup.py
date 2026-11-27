#!/usr/bin/env python3
"""Accelerator speedup over the software FFT on the same core (Phase 9).

    python3 scripts/bench_speedup.py [--jobs 4]

For N = 64, 256, 1024 (tb_soc built with LOG2_N): the software baseline
(sw/bench/sw_fft_body.h, bit-exact port of Project 2's model) once per N, and
the accelerated frame (sw/bench/accel_fft_body.h) at five clock ratios. Both
check the same expected CRC, so they compute the same outputs. Timing comes
from the SoC's own cycle counter (clk_cpu cycles, frame 1 of 2: caches warm).
The software FFT touches no clk_dsp logic, so its cycle count does not depend
on the ratio; it runs at the first ratio only.

Writes results/bench/raw.json (every run's console numbers and MMIO latency
histogram, read by cycle_breakdown.py and mmio_latency.py),
results/bench/speedup.json, docs/img/speedup_vs_n.png and
docs/img/speedup_vs_ratio.png.
"""

import argparse
import concurrent.futures as cf
import json
import re
import sys

import soclib

sys.path.insert(0, str(soclib.ROOT / "sw"))
import build_fw  # noqa: E402
from run_system import RATIOS  # noqa: E402

SIZES = (6, 8, 10)
BENCH_RATIOS = ["dsp_faster", "near_equal", "cpu_faster", "dsp_10x_slower", "dsp_10x_faster"]


def parse_console(log):
    out = []
    for m in re.finditer(r"^BENCH (\w+) (.*)$", log, re.M):
        d = {"kind": m.group(1)}
        for kv in m.group(2).split():
            k, v = kv.split("=")
            d[k] = int(v)
        out.append(d)
    return out


def parse_mmiolat(log):
    h = {}
    for m in re.finditer(r"^MMIOLAT slave=(\d) dir=(\w) latency=(\d+) count=(\d+)$", log, re.M):
        h.setdefault(f"{m.group(1)}{m.group(2)}", {})[int(m.group(3))] = int(m.group(4))
    return h


PROGS = {}


def one(job):
    exe, kind, log2n, ratio = job
    n = 1 << log2n
    prog = PROGS[(kind, n)]  # built once, before the parallel runs
    tc, td = RATIOS[ratio]
    run_id = f"bench_{kind}_n{n}@{ratio}"
    rec = soclib.run(exe, run_id, "tb_soc", {"hex": prog["hex"], "dhex": prog["data_hex"], "t_cpu": tc, "t_dsp": td,
                                             "max_cycles": 40000000, "seed": 1},
                     {"program": kind, "LOG2_N": log2n, "ratio": ratio, "t_cpu": tc, "t_dsp": td}, 1,
                     soclib.RESULTS / "bench", timeout=7200)
    log = (soclib.RESULTS / "bench" / "logs" / f"{run_id}.log").read_text()
    frames = parse_console(log)
    return {"run_id": run_id, "kind": kind, "n": n, "ratio": ratio, "t_cpu_ps": tc, "t_dsp_ps": td,
            "result": rec["result"], "frames": frames, "mmio_latency": parse_mmiolat(log)}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--jobs", type=int, default=4)
    a = ap.parse_args()
    (soclib.RESULTS / "bench").mkdir(parents=True, exist_ok=True)
    jobs = []
    for log2n in SIZES:
        for kind in ("sw_fft", "accel_fft"):
            PROGS[(kind, 1 << log2n)] = build_fw.build(f"bench/gen/{kind}_n{1 << log2n}")
        exe = soclib.build("tb_soc", {"LOG2_N": log2n}, tag=f"tb_soc_LOG2_N{log2n}")
        jobs.append((exe, "sw_fft", log2n, BENCH_RATIOS[0]))
        for r in BENCH_RATIOS:
            jobs.append((exe, "accel_fft", log2n, r))
    with cf.ThreadPoolExecutor(max_workers=a.jobs) as ex:
        raw = list(ex.map(one, jobs))
    (soclib.RESULTS / "bench" / "raw.json").write_text(json.dumps(raw, indent=1) + "\n")
    bad = [r["run_id"] for r in raw if r["result"] != "PASS"]
    if bad:
        print("FAILED runs:", bad)
    rows = []
    for log2n in SIZES:
        n = 1 << log2n
        sw = next(r for r in raw if r["kind"] == "sw_fft" and r["n"] == n)
        sw_cyc = sw["frames"][-1]["cycles"]
        for r in raw:
            if r["kind"] != "accel_fft" or r["n"] != n:
                continue
            acc = r["frames"][-1]["cycles"]
            rows.append({"n": n, "ratio": r["ratio"], "t_cpu_ps": r["t_cpu_ps"], "t_dsp_ps": r["t_dsp_ps"],
                         "dsp_over_cpu_freq": round(r["t_cpu_ps"] / r["t_dsp_ps"], 4),
                         "sw_cycles": sw_cyc, "accel_cycles": acc, "speedup": round(sw_cyc / acc, 1),
                         "sw_frame_us": round(sw_cyc * r["t_cpu_ps"] / 1e6, 2),
                         "accel_frame_us": round(acc * r["t_cpu_ps"] / 1e6, 3),
                         "accel_frames_per_s": round(1e12 / (acc * r["t_cpu_ps"]), 1)})
    out = {"schema": "rv_fft_soc-speedup-v1", "core": soclib.CORE, "march": soclib.CORES[soclib.CORE]["march"],
           "note": "clk_cpu cycles, frame 1 of 2 (warm); simulation clock "
           "periods as given (the FPGA frequencies come from Phase 10)", "rows": rows,
           "upstream": soclib.upstream_state()}
    (soclib.RESULTS / "bench" / "speedup.json").write_text(json.dumps(out, indent=1) + "\n")
    print(f"{'N':>5s} {'ratio':15s} {'f_dsp/f_cpu':>11s} {'sw cycles':>10s} {'accel':>8s} {'speedup':>8s}")
    for r in rows:
        print(f"{r['n']:5d} {r['ratio']:15s} {r['dsp_over_cpu_freq']:11.3f} {r['sw_cycles']:10d} "
              f"{r['accel_cycles']:8d} {r['speedup']:8.1f}")
    plot(rows)
    return 1 if bad else 0


def plot(rows):
    try:
        import matplotlib
        matplotlib.use("Agg")
        import matplotlib.pyplot as plt
    except ImportError:
        return
    img = soclib.ROOT / "docs" / "img" / ("" if soclib.CORE == "v1" else f"core_{soclib.CORE}")
    img.mkdir(parents=True, exist_ok=True)
    fig, ax = plt.subplots(figsize=(6, 4))
    for ratio in BENCH_RATIOS:
        pts = sorted((r["n"], r["speedup"]) for r in rows if r["ratio"] == ratio)
        ax.plot([p[0] for p in pts], [p[1] for p in pts], marker="o", label=ratio)
    ax.set_xscale("log", base=2)
    ax.set_yscale("log")
    ax.set_xlabel("FFT size N")
    ax.set_ylabel("speedup (software / accelerated, clk_cpu cycles)")
    ax.legend(fontsize=8)
    ax.grid(True, which="both", alpha=0.3)
    fig.tight_layout()
    fig.savefig(img / "speedup_vs_n.png", dpi=120)
    fig, ax = plt.subplots(figsize=(6, 4))
    for n in sorted({r["n"] for r in rows}):
        pts = sorted((r["dsp_over_cpu_freq"], r["speedup"]) for r in rows if r["n"] == n)
        ax.plot([p[0] for p in pts], [p[1] for p in pts], marker="o", label=f"N = {n}")
    ax.set_xscale("log")
    ax.set_xlabel("f_dsp / f_cpu")
    ax.set_ylabel("speedup")
    ax.legend(fontsize=8)
    ax.grid(True, which="both", alpha=0.3)
    fig.tight_layout()
    fig.savefig(img / "speedup_vs_ratio.png", dpi=120)


if __name__ == "__main__":
    sys.exit(main())
