#!/usr/bin/env python3
"""run_parameter_sweep.py -- synthesis and timing across the width x depth grid.

For every DATA_WIDTH in WIDTHS and ADDR_WIDTH in ADDRS (depth 4 .. 128), plus
the extra points in EXTRA (SYNC_STAGES = 3, the AXI4-Stream wrapper, the
Project 3 FIFO shapes), runs:

  Vivado  fpga/vivado/run_vivado.tcl  (Kintex-7 xc7k325tffg900-2, OOC,
          place + route, both clocks at PERIOD_NS)
  Yosys   asic/yosys/synth_sky130.tcl (Sky130 HD, tt_025C_1v80)
  OpenSTA asic/opensta/run_sta.tcl    (pre-layout: ideal clocks, no wire load,
          no buffering -- see the caveat in the README)

Fmax (FPGA) per clock = min(setup bound, pulse-width bound):
  setup bound        1 / (T - WNS), the usual estimate from one run at T
  pulse-width bound  1 / max over clocked cells of (min period, 2 x min low
                     pulse, 2 x min high pulse) at 50 % duty, from the
                     "Pulse Width Checks" section of the timing summary
The limiting term is recorded. Out of context there is no BUFG, so the
global-clock-buffer limit of the part is not included; it is quoted
separately in the README from the data sheet only if cited.

Output: results/param_sweep.json, docs/img/scaling_*.png
"""

from __future__ import annotations

import argparse
import concurrent.futures as cf
import json
import os
import pathlib
import re
import subprocess
import time

import afifo_lib as L

WIDTHS = (8, 16, 32, 64, 128)
ADDRS = (2, 3, 4, 5, 6, 7)
PERIOD_NS = 2.0
EXTRA = {
    "d32_a4_s3": ("async_fifo", {"DATA_WIDTH": 32, "ADDR_WIDTH": 4, "SYNC_STAGES": 3}),
    "d33_a8": ("async_fifo", {"DATA_WIDTH": 33, "ADDR_WIDTH": 8, "SYNC_STAGES": 2}),
    "d33_a2": ("async_fifo", {"DATA_WIDTH": 33, "ADDR_WIDTH": 2, "SYNC_STAGES": 2}),
    "d32_a4_lvl": ("async_fifo", {"DATA_WIDTH": 32, "ADDR_WIDTH": 4, "SYNC_STAGES": 2, "EN_LEVEL": 1}),
    "axis_d32_a8": ("axis_async_fifo", {"DATA_WIDTH": 32, "ADDR_WIDTH": 8, "SYNC_STAGES": 2}),
    "axis_d32_a2": ("axis_async_fifo", {"DATA_WIDTH": 32, "ADDR_WIDTH": 2, "SYNC_STAGES": 2}),
}


def points() -> dict:
    p = {}
    for w in WIDTHS:
        for a in ADDRS:
            p[f"d{w}_a{a}"] = ("async_fifo", {"DATA_WIDTH": w, "ADDR_WIDTH": a, "SYNC_STAGES": 2})
    p.update(EXTRA)
    return p


def parse_kv(path: pathlib.Path) -> dict:
    d = {}
    for ln in path.read_text().splitlines():
        k, _, v = ln.partition(" ")
        try:
            d[k] = float(v) if re.fullmatch(r"-?[0-9.eE+-]+", v) else v
        except ValueError:
            d[k] = v
    return d


def pulse_width_bound(ts: pathlib.Path) -> dict:
    """Per clock: limiting period (ns) and cell from the Pulse Width Checks."""
    txt = ts.read_text()
    sec = txt[txt.find("Pulse Width Checks"):]
    out = {}
    for blk in re.split(r"\nClock Name:\s+", sec)[1:]:
        clk = blk.split()[0]
        best = (0.0, "")
        for ln in blk.splitlines():
            m = re.match(r"(Min Period|Low Pulse Width|High Pulse Width)\s+\S+\s+(\S+)\s+\S+\s+([0-9.]+)\s+", ln)
            if not m:
                continue
            kind, cell, req = m.group(1), m.group(2), float(m.group(3))
            per = req if kind == "Min Period" else 2.0 * req
            if per > best[0]:
                best = (per, f"{cell} {kind.lower()} {req} ns")
        out[clk] = {"min_period_ns": best[0], "limiter": best[1]}
    return out


def parse_util(path: pathlib.Path) -> dict:
    txt = path.read_text()
    def grab(name):
        m = re.search(r"\|\s*" + re.escape(name) + r"\s*\|\s*([0-9.]+)", txt)
        return float(m.group(1)) if m else 0.0
    return {"lut": grab("Slice LUTs"), "lut_logic": grab("LUT as Logic"),
            "lut_mem": grab("LUT as Memory"), "ff": grab("Slice Registers"),
            "bram_tiles": grab("Block RAM Tile"), "dsp": grab("DSPs")}


def parse_power(path: pathlib.Path) -> dict:
    txt = path.read_text()
    def grab(name):
        m = re.search(r"\|\s*" + re.escape(name) + r"\s*\|\s*([0-9.]+)", txt)
        return float(m.group(1)) if m else None
    return {"total_w": grab("Total On-Chip Power (W)"), "dynamic_w": grab("Dynamic (W)"),
            "static_w": grab("Device Static (W)")}


def run_vivado(name, top, gen, out_root):
    out = out_root / name / "vivado"
    if (out / "summary.txt").exists():
        return out
    out.mkdir(parents=True, exist_ok=True)
    cmd = ["vivado", "-mode", "batch", "-nojournal", "-nolog", "-source", "fpga/vivado/run_vivado.tcl",
           "-tclargs", str(out.relative_to(L.ROOT)), top, str(PERIOD_NS), str(PERIOD_NS), "maxdelay",
           *[f"{k}={v}" for k, v in gen.items()]]
    r = subprocess.run(cmd, cwd=L.ROOT, capture_output=True, text=True, env=L.tool_env())
    (out / "vivado.log").write_text(r.stdout + r.stderr)
    if not (out / "summary.txt").exists():
        raise RuntimeError(f"vivado failed for {name}")
    return out


def run_asic(name, top, gen, out_root):
    out = out_root / name / "sky130"
    out.mkdir(parents=True, exist_ok=True)
    env = L.tool_env()
    env.update(AFIFO_TOP=top, AFIFO_OUT=str(out.relative_to(L.ROOT)),
               AFIFO_GENERICS=" ".join(f"-G {k}={v}" for k, v in gen.items()),
               AFIFO_PERIOD_PS=str(int(PERIOD_NS * 1000)), AFIFO_WCLK_NS=str(PERIOD_NS),
               AFIFO_RCLK_NS=str(PERIOD_NS))
    r = subprocess.run(["yosys", "-m", "slang", "-q", "-l", str(out / "yosys.log"), "-c",
                        "asic/yosys/synth_sky130.tcl"], cwd=L.ROOT, capture_output=True, text=True, env=env)
    if r.returncode != 0:
        raise RuntimeError(f"yosys failed for {name}: {r.stderr[-400:]}")
    if top == "async_fifo":
        subprocess.run(["sta", "-no_init", "-exit", "asic/opensta/run_sta.tcl"], cwd=L.ROOT,
                       capture_output=True, text=True, env=env)
    return out


def parse_sky130(out: pathlib.Path) -> dict:
    st = (out / "sky130_stat.txt").read_text()
    area = float(re.search(r"Chip area for module .*?:\s*([0-9.]+)", st).group(1))
    seq = re.search(r"sequential elements:\s*([0-9.]+)", st)
    cells = re.search(r"([0-9]+)\s+[0-9.E+]*\s*cells", st)
    ff = sum(int(m.group(1)) for m in re.finditer(r"^\s*([0-9]+)\s+\S+\s+sky130_fd_sc_hd__(df|edf|sdf)\w*", st, re.M))
    total = sum(int(m.group(1)) for m in re.finditer(r"^\s*([0-9]+)\s+\S+\s+sky130_fd_sc_hd__\w+", st, re.M))
    pre = (out / "pre_map_stat.txt").read_text()
    latches = re.search(r"([0-9]+) objects\.", pre)
    mems = len(re.findall(r"\$mem", pre))
    d = {"area_um2": area, "seq_area_um2": float(seq.group(1)) if seq else None,
         "cells": total, "ff": ff, "comb_cells": total - ff,
         "latches": int(latches.group(1)) if latches else None, "pre_map_mem_cells": mems}
    if (out / "sta_summary.txt").exists():
        s = parse_kv(out / "sta_summary.txt")
        d["sta"] = {k: s[k] for k in s if k.startswith(("wclk", "rclk"))}
    return d


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--jobs", type=int, default=4)
    ap.add_argument("--only", default="", help="comma-separated point names")
    a = ap.parse_args()
    out_root = L.ROOT / "fpga" / "out"
    pts = points()
    if a.only:
        pts = {k: v for k, v in pts.items() if k in a.only.split(",")}

    def one(item):
        name, (top, gen) = item
        t0 = time.time()
        vo = run_vivado(name, top, gen, out_root)
        so = run_asic(name, top, gen, out_root)
        s = parse_kv(vo / "summary.txt")
        pw = pulse_width_bound(vo / "timing_summary.txt")
        res = {"name": name, "top": top, "generics": gen, "period_ns": PERIOD_NS,
               "vivado": {**parse_util(vo / "utilization.txt"), "power": parse_power(vo / "power.txt"),
                          "ff_replicated": s.get("ff_replicated"), "version": s.get("vivado")},
               "sky130": parse_sky130(so), "wall_s": round(time.time() - t0, 1)}
        for clk in ("wclk", "rclk"):
            wns = s.get(f"{clk}_wns_ns")
            setup = 1000.0 / (PERIOD_NS - wns) if isinstance(wns, float) else None
            pwb = 1000.0 / pw[clk]["min_period_ns"] if pw.get(clk, {}).get("min_period_ns") else None
            fmax = min(x for x in (setup, pwb) if x) if (setup or pwb) else None
            res["vivado"][clk] = {"wns_ns": wns, "fmax_setup_mhz": setup, "fmax_pulse_mhz": pwb,
                                  "fmax_mhz": fmax,
                                  "limited_by": "setup" if setup and (not pwb or setup <= pwb) else "pulse width",
                                  "pulse_limiter": pw.get(clk, {}).get("limiter"),
                                  "startpoint": s.get(f"{clk}_startpoint"),
                                  "endpoint": s.get(f"{clk}_endpoint"),
                                  "logic_levels": s.get(f"{clk}_logic_levels")}
        # B3 guard: the derived CDC constraint cell lists must cover every pointer bit
        pw_bits = gen["ADDR_WIDTH"] + 1
        cc = {}
        for ln in (vo / "cdc_constraint_cells.txt").read_text().splitlines():
            k, n, *_ = ln.split()
            cc[k] = int(n)
        res["vivado"]["cdc_constraint_cells"] = cc
        res["vivado"]["cdc_constraints_complete"] = all(v == pw_bits for v in cc.values())
        if not res["vivado"]["cdc_constraints_complete"]:
            print(f"WARNING {name}: CDC constraint cell lists {cc} != {pw_bits} bits", flush=True)
        cdc = (vo / "cdc.txt").read_text()
        rows = re.findall(r"^\S+\s+(\w+)\s+(\w+)\s+.*?\s(\d+)\s+(\d+)\s+(\d+)\s+(\d+)\s+(\d+)\s*$", cdc, re.M)
        res["vivado"]["report_cdc"] = [{"src": r[0], "dst": r[1], "endpoints": int(r[2]), "safe": int(r[3]),
                                        "unsafe": int(r[4]), "unknown": int(r[5]), "no_async_reg": int(r[6])}
                                       for r in rows]
        print(f"{name}: LUT {res['vivado']['lut']:.0f} FF {res['vivado']['ff']:.0f} "
              f"LUTRAM {res['vivado']['lut_mem']:.0f}  Fmax w/r "
              f"{res['vivado']['wclk']['fmax_mhz']:.1f}/{res['vivado']['rclk']['fmax_mhz']:.1f} MHz  "
              f"sky130 {res['sky130']['area_um2']:.0f} um2 ({res['wall_s']} s)", flush=True)
        return res

    results = []
    with cf.ThreadPoolExecutor(max_workers=a.jobs) as ex:
        for r in ex.map(one, sorted(pts.items())):
            results.append(r)

    path = L.RESULTS / "param_sweep.json"
    old = json.loads(path.read_text()).get("points", []) if (path.exists() and a.only) else []
    merged = {p["name"]: p for p in old}
    merged.update({p["name"]: p for p in results})
    L.write_json(path, {"schema": "rtl-synth-sweep-v1", "project": "async_fifo",
                        "part": "xc7k325tffg900-2", "period_ns": PERIOD_NS,
                        "sky130_lib": os.path.basename(L.tool_env().get("SKY130_LIB", "sky130_fd_sc_hd__tt_025C_1v80.lib")),
                        "tools": L.tool_versions(), "points": sorted(merged.values(), key=lambda p: p["name"])})
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
