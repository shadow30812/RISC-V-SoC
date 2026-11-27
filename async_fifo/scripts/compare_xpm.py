#!/usr/bin/env python3
"""compare_xpm.py -- async_fifo versus Xilinx xpm_fifo_async.

Hardware: Vivado OOC runs of fpga/vivado/xpm_fifo_wrap.sv (xpm_fifo_async,
FWFT, distributed RAM, CDC_SYNC_STAGES 2) at the same width, depth, part and
clock target as the matching run_parameter_sweep.py points (d32_a4,
d33_a8), through the same run_vivado.tcl.

Latency and capacity: fpga/vivado/tb_latency_xsim.sv under Vivado xsim,
the same testbench and definitions for both designs, at three clock pairs.

Output: results/xpm_compare.json
"""

from __future__ import annotations

import json
import re
import subprocess

import afifo_lib as L
from run_parameter_sweep import PERIOD_NS, parse_kv, parse_util, pulse_width_bound

POINTS = {"d32_a4": (32, 4), "d33_a8": (33, 8)}
CLOCKS = ("w7_r13", "w5_r11", "w11_r7")
VIV = L.ROOT.parent / "tools_env.sh"


def vivado_xpm(name: str, dw: int, depth: int) -> dict:
    out = L.ROOT / "fpga" / "out" / f"xpm_{name}" / "vivado"
    if not (out / "summary.txt").exists():
        out.mkdir(parents=True, exist_ok=True)
        r = subprocess.run(["vivado", "-mode", "batch", "-nojournal", "-nolog", "-source",
                            "fpga/vivado/run_vivado.tcl", "-tclargs", str(out.relative_to(L.ROOT)),
                            "xpm_fifo_wrap", str(PERIOD_NS), str(PERIOD_NS), "maxdelay",
                            f"DATA_WIDTH={dw}", f"DEPTH={depth}"],
                           cwd=L.ROOT, capture_output=True, text=True, env=L.tool_env())
        (out / "vivado.log").write_text(r.stdout + r.stderr)
    s = parse_kv(out / "summary.txt")
    pw = pulse_width_bound(out / "timing_summary.txt")
    res = parse_util(out / "utilization.txt")
    for clk in ("wclk", "rclk"):
        wns = s.get(f"{clk}_wns_ns")
        setup = 1000.0 / (PERIOD_NS - wns) if isinstance(wns, float) else None
        pwb = 1000.0 / pw[clk]["min_period_ns"] if pw.get(clk, {}).get("min_period_ns") else None
        res[clk] = {"wns_ns": wns, "fmax_mhz": min(x for x in (setup, pwb) if x)}
    return res


def xsim(impl: int, dw: int, aw: int, wper: int, rper: int) -> dict:
    d = L.ROOT / "fpga" / "out" / "xsim"
    d.mkdir(parents=True, exist_ok=True)
    env = L.tool_env()
    rtl = [f"../../../rtl/{f}" for f in ("gray_pkg.sv", "cdc_sync.sv", "fifo_mem.sv", "wptr_full.sv",
                                         "rptr_empty.sv", "async_fifo.sv")]
    if not (d / "xsim.dir" / "work").exists():
        vivado_root = subprocess.run(["bash", "-c", "dirname $(dirname $(command -v vivado))"],
                                     capture_output=True, text=True, env=env).stdout.strip()
        subprocess.run(["xvlog", "-sv", *rtl, "../../vivado/xpm_fifo_wrap.sv",
                        "../../vivado/tb_latency_xsim.sv"], cwd=d, capture_output=True, env=env)
        subprocess.run(["xvlog", f"{vivado_root}/data/verilog/src/glbl.v"], cwd=d, capture_output=True,
                       env=env)
    snap = f"snap_i{impl}_d{dw}_a{aw}_{wper}_{rper}"
    gens = [f"IMPL={impl}", f"DATA_WIDTH={dw}", f"ADDR_WIDTH={aw}", f"WPER_PS={wper}", f"RPER_PS={rper}"]
    subprocess.run(["xelab", "-L", "xpm", "-L", "unisims_ver",
                    *sum((["-generic_top", g] for g in gens), []), "tb_latency_xsim", "glbl", "-s", snap],
                   cwd=d, capture_output=True, env=env)
    r = subprocess.run(["xsim", snap, "-R"], cwd=d, capture_output=True, text=True, env=env)
    m = re.search(r"RESULT (.*)", r.stdout)
    if not m:
        return {"error": r.stdout[-400:]}
    return {k: (float(v) if "." in v else int(v)) for k, v in (x.split("=") for x in m.group(1).split())}


def main() -> int:
    sweep = {p["name"]: p for p in json.loads((L.RESULTS / "param_sweep.json").read_text())["points"]}
    rows = []
    for name, (dw, aw) in POINTS.items():
        ours = sweep[name]["vivado"]
        xpm = vivado_xpm(name, dw, 1 << aw)
        lat = {}
        for clk in CLOCKS:
            wper, rper, _ = L.CLOCK_MATRIX[clk]
            lat[clk] = {"async_fifo": xsim(0, dw, aw, wper, rper), "xpm_fifo_async": xsim(1, dw, aw, wper, rper)}
        rows.append({
            "point": name, "data_width": dw, "depth": 1 << aw,
            "async_fifo": {k: ours[k] for k in ("lut", "lut_logic", "lut_mem", "ff", "bram_tiles")} |
                          {"fmax_wclk_mhz": ours["wclk"]["fmax_mhz"], "fmax_rclk_mhz": ours["rclk"]["fmax_mhz"]},
            "xpm_fifo_async": {k: xpm[k] for k in ("lut", "lut_logic", "lut_mem", "ff", "bram_tiles")} |
                              {"fmax_wclk_mhz": xpm["wclk"]["fmax_mhz"], "fmax_rclk_mhz": xpm["rclk"]["fmax_mhz"]},
            "latency_xsim": lat})
    L.write_json(L.RESULTS / "xpm_compare.json", {
        "schema": "rtl-vendor-compare-v1", "project": "async_fifo", "part": "xc7k325tffg900-2",
        "period_ns": PERIOD_NS,
        "xpm_config": "READ_MODE fwft, FIFO_READ_LATENCY 0, FIFO_MEMORY_TYPE distributed, CDC_SYNC_STAGES 2, "
                      "USE_ADV_FEATURES 0000", "rows": rows})
    for r in rows:
        print(r["point"], "ours", r["async_fifo"], "\n      xpm ", r["xpm_fifo_async"])
        for clk, v in r["latency_xsim"].items():
            print("   ", clk, v)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
