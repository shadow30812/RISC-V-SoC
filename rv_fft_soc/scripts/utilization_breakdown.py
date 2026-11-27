#!/usr/bin/env python3
"""Per-block utilization and timing of the Kintex-7 runs (Phase 10).

    python3 scripts/utilization_breakdown.py [run ...]

Reads fpga/out/<run>/utilization_hier.txt and summary.txt (fpga/vivado/
run_vivado.tcl) for every run (default: all). Blocks: the CPU core, bridge,
interconnect, the local slaves, the stream FIFOs, the AXI4-Lite CDC and the
FFT. Fmax per domain = 1 / (T - WNS). Writes results/fpga.json and
results/fpga.md.
"""

import json
import re
import sys

import soclib

OUT = soclib.ROOT / "fpga" / "out"
BLOCKS = [("u_core", "rv32i_core"), ("u_bridge", "mmio2axil"), ("u_icn", "axil_interconnect"),
          ("u_spi", "axil_spi"), ("u_timer", "axil_timer"), ("u_tx", "axil2axis_tx"), ("u_rx", "axis2axil_rx"),
          ("u_tx_fifo", "TX axis_async_fifo"), ("u_rx_fifo", "RX axis_async_fifo"), ("u_cdc", "axil_cdc (5 FIFOs)"),
          ("u_fft", "fft_top")]
COLS = ["lut", "logic_lut", "lutram", "srl", "ff", "ramb36", "ramb18", "dsp"]


def hier(path):
    rows = {}
    for ln in path.read_text().splitlines():
        m = re.match(r"^\|(\s*)(\S+)\s*\|\s*(\S+)\s*\|((?:\s*\d+\s*\|){8})", ln)
        if m:
            depth = (len(m.group(1)) - 1) // 2
            vals = [int(v) for v in m.group(4).split("|") if v.strip()]
            rows.setdefault((depth, m.group(2)), dict(zip(COLS, vals), module=m.group(3)))
    return rows


def run_info(run):
    d = OUT / run
    s = dict(ln.split(" ", 1) for ln in (d / "summary.txt").read_text().splitlines() if " " in ln)
    h = hier(d / "utilization_hier.txt")
    top = h[(0, "fpga_top")]
    soc = h[(1, "u_soc")]
    blocks = {name: h[(2, inst)] for inst, name in BLOCKS if (2, inst) in h}
    info = {"run": run, "part": s["part"], "mmcm": s["mmcm"], "vivado": s["vivado"]}
    for dom in ("cpu", "dsp"):
        t = float(s[f"clk_{dom}_period_ns"])
        w = float(s[f"wns_{dom}_ns"])
        info[dom] = {"period_ns": t, "target_mhz": round(1000 / t, 2), "wns_ns": w, "whs_ns": float(s[f"whs_{dom}_ns"]),
                     "fmax_mhz": round(1000 / (t - w), 1), "met": w >= 0}
    info["total"] = top
    info["soc"] = soc
    info["blocks"] = blocks
    return info


def main():
    runs = sys.argv[1:] or sorted(p.name for p in OUT.iterdir() if (p / "summary.txt").exists())
    infos = [run_info(r) for r in runs]
    (soclib.RESULTS / "fpga.json").write_text(json.dumps(infos, indent=1) + "\n")
    md = ["| Run | clk_cpu target / WNS / Fmax | clk_dsp target / WNS / Fmax | Both met | LUT | FF | RAMB36 | RAMB18 | DSP |",
          "| --- | --- | --- | --- | ---: | ---: | ---: | ---: | ---: |"]
    for i in infos:
        c, d, t = i["cpu"], i["dsp"], i["total"]
        md.append(f"| {i['run']} | {c['target_mhz']} MHz / {c['wns_ns']:+.3f} ns / {c['fmax_mhz']} MHz | "
                  f"{d['target_mhz']} MHz / {d['wns_ns']:+.3f} ns / {d['fmax_mhz']} MHz | "
                  f"{'yes' if c['met'] and d['met'] else 'no'} | {t['lut']} | {t['ff']} | {t['ramb36']} | "
                  f"{t['ramb18']} | {t['dsp']} |")
    met = [i for i in infos if i["cpu"]["met"] and i["dsp"]["met"]]
    if met:
        best = max(met, key=lambda i: (i["cpu"]["target_mhz"], i["dsp"]["target_mhz"]))
        md += ["", f"Per-block utilization, run {best['run']}:", "",
               "| Block | LUT | logic LUT | LUTRAM | SRL | FF | RAMB36 | RAMB18 | DSP |",
               "| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |"]
        for name, b in best["blocks"].items():
            md.append(f"| {name} | " + " | ".join(str(b[k]) for k in COLS) + " |")
        md.append("| **soc_top total** | " + " | ".join(str(best["soc"][k]) for k in COLS) + " |")
    (soclib.RESULTS / "fpga.md").write_text("\n".join(md) + "\n")
    print("\n".join(md))
    return 0


if __name__ == "__main__":
    sys.exit(main())
