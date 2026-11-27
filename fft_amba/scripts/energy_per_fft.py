#!/usr/bin/env python3
"""Energy per FFT (Phase 10).

Power estimates are only meaningful at a clock the design actually meets,
so each size is re-implemented at a closing period: the post-route Fmax of
results/synthesis.json converted to a period on a 0.1 ns grid plus
0.1 ns margin, stepped up by 0.1 ns until WNS >= 0 (at most 4 tries).  Then, for continuous
streaming (one sample per cycle, measured in results/throughput_latency.json):

  time per FFT   = N / f                 (cycles per FFT = N / input rate)
  energy per FFT = P_total * N / f       (and the dynamic-only share)
  energy/sample  = energy per FFT / N

Power: Vivado report_power, vectorless, default toggle rate 12.5 %, static
probability 0.5 (an estimate, not a measurement; documented as such).
Outputs results/energy.json.
"""
from __future__ import annotations

import concurrent.futures as cf
import json
import math
import pathlib
import subprocess
import sys

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from resource_scaling import parse_vivado  # noqa: E402

ROOT = pathlib.Path(__file__).resolve().parents[1]
SIZES = {"n64": 6, "n128": 7, "n256": 8, "n512": 9, "n1024": 10}


def run(name, log2n, fmax):
    period = math.ceil(10000.0 / fmax / 1.0) / 10.0 + 0.1        # 0.1 ns grid + margin
    for _ in range(4):           # step up 0.1 ns until timing is met (placement varies)
        r = run_at(name, log2n, period)
        if r["timing_met"]:
            return r
        period = round(period + 0.1, 1)
    return r


def run_at(name, log2n, period):
    out = ROOT / "synth" / "out" / name / f"vivado_close_{period:.1f}"
    if not (out / "summary.txt").exists():
        out.mkdir(parents=True, exist_ok=True)
        subprocess.run(["vivado", "-mode", "batch", "-nojournal", "-log",
                        str((out / "vivado.log").relative_to(ROOT)), "-source", "synth/run_vivado.tcl",
                        "-tclargs", str(out.relative_to(ROOT)), f"{period:.1f}", f"LOG2_N={log2n}"],
                       cwd=ROOT, capture_output=True, text=True)
    v = parse_vivado(out)
    n = 1 << log2n
    f_hz = 1e9 / period
    r = {"name": name, "n": n, "period_ns": period, "f_mhz": f_hz / 1e6, "wns_ns": v["wns_ns"],
         "timing_met": v["wns_ns"] >= 0, "power_total_w": v["power_total_w"],
         "power_dynamic_w": v["power_dynamic_w"]}
    if r["timing_met"]:
        t = n / f_hz
        r.update(time_per_fft_us=t * 1e6, energy_per_fft_nj=v["power_total_w"] * t * 1e9,
                 dyn_energy_per_fft_nj=v["power_dynamic_w"] * t * 1e9,
                 energy_per_sample_nj=v["power_total_w"] * t * 1e9 / n)
    print(r, flush=True)
    return r


def main() -> int:
    syn = json.loads((ROOT / "results" / "synthesis.json").read_text())
    pts = {p["name"]: p for p in syn["points"]}
    todo = [(n, l, pts[n]["vivado"]["fmax_mhz"]) for n, l in SIZES.items()
            if n in pts and "fmax_mhz" in pts[n].get("vivado", {})]
    with cf.ThreadPoolExecutor(max_workers=3) as ex:
        rows = list(ex.map(lambda a: run(*a), todo))
    (ROOT / "results" / "energy.json").write_text(json.dumps(
        {"method": "vectorless report_power (12.5% toggle) at a closing period; "
                   "continuous streaming, one FFT per N cycles", "rows": rows}, indent=1) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
