#!/usr/bin/env python3
"""Collect the Phase 6 FPGA runs (fpga/run_sweep.sh) into results/fpga.json and results/fpga.md.

    python3 scripts/fpga_report.py

Per point: generics, period, WNS / WHS, the achieved clock (1 / (period - WNS)), LUT, LUT-as-memory,
FF, DSP, block RAM, total on-chip power, and the cart-pole step time at the achieved clock from
kf_program.cost_rtl (the cycle count the block test checks).
"""

import json
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "python"))
import kf_program  # noqa: E402

ORDER = ("w18_l1", "w18_l2", "w18_l4", "w18_l8", "w22_l4")


def parse(d):
    s = {}
    for line in (d / "summary.txt").read_text().splitlines():
        k, _, v = line.partition(" ")
        s[k] = v.strip()
    gen = dict(g.split("=") for g in s["generics"].split())
    period, wns = float(s["period_ns"]), float(s["wns_ns"])
    power = re.search(r"Total On-Chip Power \(W\)\s*\|\s*([0-9.]+)", (d / "power.txt").read_text())
    lanes, w = int(gen["LANES"]), int(gen["W"])
    prog = kf_program.step_program(4, 2, 1, "standard", "upper")
    cyc = kf_program.cost_rtl(prog, 4, 2, 1, lanes, w=w)
    fmax = 1000.0 / (period - wns)
    return {"point": d.name, "W": w, "LANES": lanes, "DEPTH": int(gen["DEPTH"]), "period_ns": period, "wns_ns": wns,
            "whs_ns": float(s["whs_ns"]), "met": wns >= 0, "fmax_mhz": round(fmax, 1),
            "lut": int(float(s["lut"])), "lutram": int(float(s["lutram"])), "ff": int(float(s["ff"])),
            "dsp": int(float(s["dsp"])), "ramb36": float(s["ramb36"]), "ramb18": float(s["ramb18"]),
            "power_w": float(power.group(1)) if power else None, "cartpole_cycles": cyc,
            "cartpole_us_at_fmax": round(cyc / fmax, 2), "vivado": s.get("vivado")}


def main():
    rows = [parse(ROOT / "fpga" / "out" / p) for p in ORDER if (ROOT / "fpga" / "out" / p / "summary.txt").exists()]
    (ROOT / "results" / "fpga.json").write_text(json.dumps({"schema": "kf-fpga-v1", "part": "xc7k325tffg900-2",
                                                           "runs": rows}, indent=1) + "\n")
    md = ["| point | W | LANES | WNS at 8.0 ns | Fmax (MHz) | LUT | LUTRAM | FF | DSP | BRAM36/18 | power (W) | cart-pole step |",
          "| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- | ---: | ---: |"]
    for r in rows:
        md.append(f"| {r['point']} | {r['W']} | {r['LANES']} | {r['wns_ns']:+.3f} | {r['fmax_mhz']} | {r['lut']} | "
                  f"{r['lutram']} | {r['ff']} | {r['dsp']} | {r['ramb36']:g}/{r['ramb18']:g} | {r['power_w']} | "
                  f"{r['cartpole_cycles']} cycles, {r['cartpole_us_at_fmax']} µs |")
    (ROOT / "results" / "fpga.md").write_text("\n".join(md) + "\n")
    print("\n".join(md))


if __name__ == "__main__":
    main()
