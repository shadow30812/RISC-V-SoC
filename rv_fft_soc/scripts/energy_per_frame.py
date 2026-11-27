#!/usr/bin/env python3
"""Energy per FFT frame, software versus accelerator (Phase 9 / 10).

    python3 scripts/energy_per_frame.py [--run d_125_200]

Power: Vivado report_power of the implemented design (fpga/out/<run>/
power.txt, vectorless: default toggle rates, confidence as reported there).
Time: clk_cpu cycles per frame times the implemented clk_cpu period. The
accelerated frames are re-run at the implemented clock pair (run_system
ratio fpga_125_200); the software FFT uses only clk_cpu, so its cycle count
from results/bench/raw.json applies unchanged.
  P_accel = total on-chip power (everything active)
  P_sw    = total minus the dynamic power of the accelerator path (u_fft,
            u_tx_fifo, u_rx_fifo, u_cdc), which is idle while the CPU computes;
            their clock-tree power and the clk_dsp MMCM output stay in, so this
            overestimates P_sw (it favours the software side)
  E = P * t_frame
Writes results/bench/energy.json and results/bench/energy.md.
"""

import argparse
import json
import re
import sys

import soclib
import bench_speedup

ACCEL_BLOCKS = ("u_fft", "u_tx_fifo", "u_rx_fifo", "u_cdc")


def power(run):
    txt = (soclib.ROOT / "fpga" / "out" / run / "power.txt").read_text()
    tot = float(re.search(r"\| Total On-Chip Power \(W\)\s*\|\s*([0-9.]+)", txt).group(1))
    dyn = float(re.search(r"\| Dynamic \(W\)\s*\|\s*([0-9.]+)", txt).group(1))
    stat = float(re.search(r"\| Device Static \(W\)\s*\|\s*([0-9.]+)", txt).group(1))
    conf = re.search(r"\| Confidence Level\s*\|\s*(\w+)", txt).group(1)
    hier = txt.split("3.1 By Hierarchy", 2)[-1]
    blocks = {m.group(1): float(m.group(2)) for m in re.finditer(r"^\|\s{5}(u_\w+)\s*\|\s*([0-9.]+)\s*\|", hier, re.M)}
    return {"total_w": tot, "dynamic_w": dyn, "static_w": stat, "confidence": conf, "blocks_w": blocks}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--run", default="d_125_200")
    a = ap.parse_args()
    fpga = {i["run"]: i for i in json.loads((soclib.RESULTS / "fpga.json").read_text())}[a.run]
    t_cpu_ns = fpga["cpu"]["period_ns"]
    pw = power(a.run)
    accel_dyn = sum(pw["blocks_w"].get(b, 0.0) for b in ACCEL_BLOCKS)
    p_accel, p_sw = pw["total_w"], pw["total_w"] - accel_dyn
    raw = json.loads((soclib.RESULTS / "bench" / "raw.json").read_text())
    rows = []
    for log2n in bench_speedup.SIZES:
        n = 1 << log2n
        bench_speedup.PROGS[("accel_fft", n)] = bench_speedup.build_fw.build(f"bench/gen/accel_fft_n{n}")
        exe = soclib.build("tb_soc", {"LOG2_N": log2n}, tag=f"tb_soc_LOG2_N{log2n}")
        r = bench_speedup.one((exe, "accel_fft", log2n, "fpga_125_200"))
        if r["result"] != "PASS":
            sys.exit(f"accelerated run at the implemented clocks failed: {r['run_id']}")
        acc = r["frames"][-1]["cycles"]
        sw = next(x for x in raw if x["kind"] == "sw_fft" and x["n"] == n)["frames"][-1]["cycles"]
        t_acc, t_sw = acc * t_cpu_ns * 1e-9, sw * t_cpu_ns * 1e-9
        rows.append({"n": n, "accel_cycles": acc, "sw_cycles": sw, "t_accel_us": round(t_acc * 1e6, 3),
                     "t_sw_us": round(t_sw * 1e6, 1), "frames_per_s_accel": round(1 / t_acc, 1),
                     "e_accel_uj": round(p_accel * t_acc * 1e6, 3), "e_sw_uj": round(p_sw * t_sw * 1e6, 1),
                     "energy_ratio": round((p_sw * t_sw) / (p_accel * t_acc), 1),
                     "speedup": round(sw / acc, 1)})
    out = {"run": a.run, "clk_cpu_mhz": fpga["cpu"]["target_mhz"], "clk_dsp_mhz": fpga["dsp"]["target_mhz"],
           "power": pw, "p_accel_w": p_accel, "p_sw_w": round(p_sw, 3), "accel_blocks": ACCEL_BLOCKS,
           "rows": rows}
    (soclib.RESULTS / "bench" / "energy.json").write_text(json.dumps(out, indent=1) + "\n")
    md = [f"Implemented clocks {out['clk_cpu_mhz']} / {out['clk_dsp_mhz']} MHz (run {a.run}); Vivado power "
          f"{pw['total_w']} W total ({pw['dynamic_w']} dynamic, {pw['static_w']} static, vectorless, confidence "
          f"{pw['confidence']}); P_accel = {p_accel} W, P_sw = {p_sw:.3f} W.", "",
          "| N | Accelerated frame | Frames/s | Software frame | Speedup | Energy accel | Energy software | Energy ratio |",
          "| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |"]
    for r in rows:
        md.append(f"| {r['n']} | {r['t_accel_us']} us ({r['accel_cycles']} cyc) | {r['frames_per_s_accel']} | "
                  f"{r['t_sw_us']} us ({r['sw_cycles']} cyc) | {r['speedup']}x | {r['e_accel_uj']} uJ | "
                  f"{r['e_sw_uj']} uJ | {r['energy_ratio']}x |")
    (soclib.RESULTS / "bench" / "energy.md").write_text("\n".join(md) + "\n")
    print("\n".join(md))
    return 0


if __name__ == "__main__":
    sys.exit(main())
