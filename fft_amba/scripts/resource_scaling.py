#!/usr/bin/env python3
"""Synthesis / implementation sweep (Yosys + Vivado), Phase 10.

Grid (all on Kintex-7 xc7k325tffg900-2, out-of-context, one clock):
  * N = 64 .. 1024 at the default arithmetic (W_INT = 22, TW = 16)
  * N = 256 variants: W_INT 17 / 20 / 25, SCHEDULE = 1 (scale all),
    NATURAL_ORDER = 0 (no reorder buffer), FIXED_SHIFT = S_MAX - 2
    (hard-wired output shift -> cost of the run-time multiplexer)

For each point: Yosys word-level statistics (multipliers, memory bits,
flip-flop bits) and synth_xilinx cell counts; Vivado post-route LUT/FF/
BRAM/DSP, WNS at the target period, Fmax = 1 / (T - WNS), and a vectorless
power estimate (12.5 % toggle) at the target period.  Results go to
results/synthesis.json and docs/img/resource_*.png.  Every number comes
from a tool report saved under synth/out/<point>/.

  python scripts/resource_scaling.py [--jobs 3] [--period 3.0] [--only NAME]
"""
from __future__ import annotations

import argparse
import concurrent.futures as cf
import json
import math
import os
import pathlib
import re
import subprocess
import sys
import time

ROOT = pathlib.Path(__file__).resolve().parents[1]

POINTS = [
    ("n64",  {"LOG2_N": 6}),
    ("n128", {"LOG2_N": 7}),
    ("n256", {"LOG2_N": 8}),
    ("n512", {"LOG2_N": 9}),
    ("n1024", {"LOG2_N": 10}),
    ("n256_w17", {"LOG2_N": 8, "W_INT": 17}),
    ("n256_w20", {"LOG2_N": 8, "W_INT": 20}),
    ("n256_w25", {"LOG2_N": 8, "W_INT": 25}),
    ("n256_scale_all", {"LOG2_N": 8, "SCHEDULE": 1}),
    ("n256_bitrev", {"LOG2_N": 8, "NATURAL_ORDER": 0}),
    ("n256_fixed_shift", {"LOG2_N": 8, "FIXED_SHIFT": 4}),
]


def yosys(name: str, gen: dict) -> dict:
    out = ROOT / "synth" / "out" / name
    out.mkdir(parents=True, exist_ok=True)
    tmp = ROOT / "synth" / "out" / "abctmp"
    tmp.mkdir(parents=True, exist_ok=True)
    env = dict(os.environ, FFT_OUT=str(out.relative_to(ROOT)),
               FFT_GENERICS=" ".join(f"-G {k}={v}" for k, v in gen.items()),
               TMPDIR=str(tmp.relative_to(ROOT)))      # ABC cannot handle spaces
    r = subprocess.run(["yosys", "-m", "slang", "-c", "synth/synth.tcl"], cwd=ROOT, env=env,
                       capture_output=True, text=True)
    (out / "yosys.log").write_text(r.stdout + r.stderr)
    if r.returncode != 0:
        return {"error": "yosys failed"}
    coarse = (out / "yosys_coarse_stat.txt").read_text()
    xc7 = (out / "yosys_xc7_stat.txt").read_text()
    res = {"mul_count": 0, "mul_widths": [], "mem_count": 0, "ff_bits": 0}
    for m in re.finditer(r"^\s+(\d+)\s+\$mul_(\d+)", coarse, re.M):
        res["mul_count"] += int(m.group(1)); res["mul_widths"].append(int(m.group(2)))
    for m in re.finditer(r"^\s+(\d+)\s+\$mem_v2", coarse, re.M):
        res["mem_count"] += int(m.group(1))
    for m in re.finditer(r"^\s+(\d+)\s+\$(?:s?dff|dffe|sdffe|sdffce|adff|sdffre)\w*?_(\d+)", coarse, re.M):
        res["ff_bits"] += int(m.group(1)) * int(m.group(2))
    cells = {}
    for m in re.finditer(r"^\s+(\d+)\s+([A-Z][A-Z0-9_]+)\s*$", xc7, re.M):
        cells[m.group(2)] = int(m.group(1))
    res["xc7_cells"] = cells
    res["xc7_lut"] = sum(v for k, v in cells.items() if re.fullmatch(r"LUT[1-6]", k))
    res["xc7_ff"] = sum(v for k, v in cells.items() if k.startswith("FD"))
    res["xc7_dsp"] = cells.get("DSP48E1", 0)
    res["xc7_ramb18"] = cells.get("RAMB18E1", 0)
    res["xc7_ramb36"] = cells.get("RAMB36E1", 0)
    res["xc7_lutram"] = sum(v for k, v in cells.items() if k.startswith("RAM") and "RAMB" not in k)
    return res


def vivado(name: str, gen: dict, period: float) -> dict:
    out = ROOT / "synth" / "out" / name / "vivado"
    out.mkdir(parents=True, exist_ok=True)
    cmd = ["vivado", "-mode", "batch", "-nojournal", "-log", str(out.relative_to(ROOT) / "vivado.log"),
           "-source", "synth/run_vivado.tcl", "-tclargs", str(out.relative_to(ROOT)), str(period),
           *[f"{k}={v}" for k, v in gen.items()]]
    r = subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True)
    if r.returncode != 0 or not (out / "summary.txt").exists():
        return {"error": "vivado failed"}
    return parse_vivado(out)


def parse_vivado(out: pathlib.Path) -> dict:
    s = dict(l.split(" ", 1) for l in (out / "summary.txt").read_text().splitlines() if " " in l)
    u = (out / "utilization.txt").read_text()

    def util(label):
        m = re.search(r"^\|\s*" + re.escape(label) + r"\s*\|\s*([\d.]+)", u, re.M)
        return float(m.group(1)) if m else None
    period = float(s["period_ns"]); wns = float(s["wns_ns"])
    p = (out / "power.txt").read_text()

    def pw(label):
        m = re.search(r"^\|\s*" + re.escape(label) + r"\s*\|\s*([\d.]+)", p, re.M)
        return float(m.group(1)) if m else None
    res = {"period_ns": period, "wns_ns": wns, "fmax_mhz": 1000.0 / (period - wns),
           "lut": util("Slice LUTs"), "lut_as_memory": util("LUT as Memory"),
           "ff": util("Slice Registers"), "bram_tiles": util("Block RAM Tile"),
           "dsp": util("DSPs"), "power_total_w": pw("Total On-Chip Power (W)"),
           "power_dynamic_w": pw("Dynamic (W)"), "power_static_w": pw("Device Static (W)"),
           "vivado": s.get("vivado", "").strip()}
    # hierarchical utilisation of the output scaler (run-time shift cost)
    h = (out / "utilization_hier.txt").read_text()
    m = re.search(r"^\|\s+u_scaler\s+\|\s*output_scaler\S*\s*\|\s*(\d+)\s*\|\s*(\d+)\s*\|\s*(\d+)\s*\|\s*(\d+)\s*\|\s*(\d+)\s*\|",
                  h, re.M)
    if m:
        res["scaler_lut"] = int(m.group(1)); res["scaler_ff"] = int(m.group(5))
    cp = (out / "critical_path.txt").read_text()
    a = re.search(r"Source:\s+(\S+)", cp); b = re.search(r"Destination:\s+(\S+)", cp)
    lv = re.search(r"Logic Levels:\s+(\d+)", cp)
    res["critical_path"] = {"from": a.group(1) if a else None, "to": b.group(1) if b else None,
                            "logic_levels": int(lv.group(1)) if lv else None}
    return res


def run_point(name, gen, period):
    t0 = time.time()
    r = {"name": name, "generics": gen}
    r["yosys"] = yosys(name, gen)
    r["vivado"] = vivado(name, gen, period)
    r["wall_s"] = round(time.time() - t0)
    print(f"{name}: yosys dsp={r['yosys'].get('xc7_dsp')} vivado lut={r['vivado'].get('lut')} "
          f"fmax={r['vivado'].get('fmax_mhz')}", flush=True)
    return r


def plots(res):
    import matplotlib
    matplotlib.use("Agg")
    import matplotlib.pyplot as plt
    img = ROOT / "docs" / "img"; img.mkdir(parents=True, exist_ok=True)
    pts = [r for r in res["points"] if r["name"] in ("n64", "n128", "n256", "n512", "n1024")
           and "error" not in r["vivado"]]
    pts.sort(key=lambda r: r["generics"]["LOG2_N"])
    ns = [1 << r["generics"]["LOG2_N"] for r in pts]
    fig, axs = plt.subplots(1, 3, figsize=(13, 3.8))
    axs[0].plot(ns, [r["vivado"]["lut"] for r in pts], "o-", label="LUT")
    axs[0].plot(ns, [r["vivado"]["ff"] for r in pts], "s-", label="FF")
    axs[0].set_xscale("log", base=2); axs[0].set_xlabel("N"); axs[0].legend(); axs[0].set_title("Vivado LUT / FF")
    axs[1].plot(ns, [r["vivado"]["dsp"] for r in pts], "o-", label="DSP48E1")
    axs[1].plot(ns, [r["vivado"]["bram_tiles"] for r in pts], "s-", label="BRAM tiles")
    axs[1].set_xscale("log", base=2); axs[1].set_xlabel("N"); axs[1].legend(); axs[1].set_title("DSP / BRAM")
    axs[2].plot(ns, [r["vivado"]["fmax_mhz"] for r in pts], "o-")
    axs[2].set_xscale("log", base=2); axs[2].set_xlabel("N"); axs[2].set_title("Fmax (MHz)")
    for a in axs:
        a.grid(alpha=.3)
    fig.tight_layout(); fig.savefig(img / "resource_scaling.png", dpi=120)


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--jobs", type=int, default=3)
    ap.add_argument("--period", type=float, default=3.0)
    ap.add_argument("--only", default="")
    ap.add_argument("--reparse", action="store_true", help="only re-read existing reports")
    a = ap.parse_args()
    out = ROOT / "results" / "synthesis.json"
    old = json.loads(out.read_text()) if out.exists() else {"points": []}
    keep = {r["name"]: r for r in old["points"]}
    todo = [(n, g) for n, g in POINTS if a.only in n]
    if a.reparse:
        for n, g in todo:
            d = ROOT / "synth" / "out" / n / "vivado"
            if d.exists():
                keep.setdefault(n, {"name": n, "generics": g})["vivado"] = parse_vivado(d)
    else:
        with cf.ThreadPoolExecutor(max_workers=a.jobs) as ex:
            for r in ex.map(lambda p: run_point(p[0], p[1], a.period), todo):
                keep[r["name"]] = r
    res = {"part": "xc7k325tffg900-2", "target_period_ns": a.period,
           "method": "Vivado non-project OOC: synth_design, opt, place, phys_opt, route; "
                     "Fmax = 1/(T - WNS); power vectorless 12.5% toggle at T",
           "points": [keep[n] for n, _ in POINTS if n in keep]}
    out.write_text(json.dumps(res, indent=1) + "\n")
    plots(res)
    return 0


if __name__ == "__main__":
    sys.exit(main())
