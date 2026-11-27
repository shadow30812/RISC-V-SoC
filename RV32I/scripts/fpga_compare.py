#!/usr/bin/env python3
"""Tabulate the Kintex-7 implementation runs of fpga/run_vivado.tcl.

    python3 scripts/fpga_compare.py

Reads every fpga/out/<run>/impl/ directory: summary.txt (timing, endpoints,
generics) plus utilization.txt and power.txt, which are the source of truth
for resources (Slice LUTs counts physical LUTs; summary.txt's `lut` counts LUT
cells, which differ when two functions share a LUT6_2). Writes
results/fpga_compare.json and results/fpga_compare.md.
"""

import json
import pathlib
import re

ROOT = pathlib.Path(__file__).resolve().parents[1]
OUT = ROOT / "fpga" / "out"

# run directory -> (version label, what it is)
RUNS = {
    "v1.0": ("v1.0", "pre-ISA RTL (fpga/out/v1.0/src), RAM 4 KB + 4 KB"),
    "v1.0_ffg": ("v1.0", "pre-ISA RTL, RAM 4 KB + 4 KB"),
    "v1.1": ("v1.1", "full RV32I, RAM 4 KB + 4 KB"),
    "v1.1_ffg": ("v1.1", "full RV32I, RAM 4 KB + 4 KB"),
    "v1.1_aw11": ("v1.1", "full RV32I, RAM 8 KB + 8 KB"),
    "v1.1_aw12": ("v1.1", "full RV32I, RAM 16 KB + 16 KB"),
    "v1.1_aw13": ("v1.1", "full RV32I, RAM 32 KB + 32 KB"),
    "v1.1_aw12_ffg": ("v1.1", "full RV32I, RAM 16 KB + 16 KB"),
    # Project 4 Phase H (fpga/phase_h.sh): RAM 16 KB + 16 KB, 150 MHz, fbv900-3
    "v2.0_rv32i": ("v2.0", "rv32i (halt mode)"),
    "v2.0_rv32im": ("v2.0", "rv32im (halt mode)"),
    "v2.0_zicsr": ("v2.0", "zicsr (precise: Zicsr, traps, interrupts, counters)"),
    "v2.0_zicsr_m": ("v2.0", "zicsr_m (precise + M)"),
    "v2.0_zicsr_mc": ("v2.0", "zicsr_mc (precise + M + C)"),
    "v2.0_zicsr_m_ic8_4": ("v2.0", "zicsr_m, I-cache 1 KB / 4-word lines"),
    "v2.0_zicsr_mc_ic8_4": ("v2.0", "zicsr_mc, I-cache 1 KB / 4-word lines"),
}

# Per-extension cost: (what is added, run with it, run without it, CoreMark config)
DELTAS = [
    ("M in halt mode", "v2.0_rv32im", "v2.0_rv32i"),
    ("Zicsr + precise traps + interrupts + 11 counters", "v2.0_zicsr", "v2.0_rv32i"),
    ("M on the precise core", "v2.0_zicsr_m", "v2.0_zicsr"),
    ("C (on zicsr_m)", "v2.0_zicsr_mc", "v2.0_zicsr_m"),
    ("I-cache 256 B / 1 word -> 1 KB / 4 words (zicsr_m)", "v2.0_zicsr_m_ic8_4", "v2.0_zicsr_m"),
    ("I-cache 256 B / 1 word -> 1 KB / 4 words (zicsr_mc)", "v2.0_zicsr_mc_ic8_4", "v2.0_zicsr_mc"),
    ("v1.1 -> v2.0 in halt mode (same configuration)", "v2.0_rv32i", "v1.1_aw12"),
]
# CoreMark/MHz and .text bytes (-O2) for the runs that have them
CM_CONFIG = {"v2.0_rv32i": "rv32i", "v2.0_rv32im": "rv32im", "v2.0_zicsr": "zicsr", "v2.0_zicsr_m": "zicsr_m",
             "v2.0_zicsr_mc": "zicsr_mc"}
CM_ICACHE = {"v2.0_zicsr_m_ic8_4": ("zicsr_m", 8, 4), "v2.0_zicsr_mc_ic8_4": ("zicsr_mc", 8, 4)}


def util(path, name):
    for ln in path.read_text().splitlines():
        f = [x.strip() for x in ln.split("|")]
        if len(f) > 2 and f[1] == name:
            return float(f[2]) if "." in f[2] else int(f[2])
    return None


def power(path, name):
    m = re.search(rf"\| {re.escape(name)}\s*\|\s*([0-9.]+)", path.read_text())
    return float(m.group(1)) if m else None


def run(name):
    d = OUT / name / "impl"
    if not (d / "summary.txt").exists():
        return None
    s = dict(ln.split(" ", 1) for ln in (d / "summary.txt").read_text().splitlines() if " " in ln)
    u, p = d / "utilization.txt", d / "power.txt"
    period = float(s["period_ns"])
    wns = float(s["wns_ns"])
    return {
        "run": name, "version": RUNS[name][0], "config": RUNS[name][1], "part": s["part"],
        "generics": s.get("generics", "none"), "vivado": s["vivado"],
        "period_ns": period, "wns_ns": wns, "whs_ns": float(s["whs_ns"]),
        "fmax_mhz": round(1000 / (period - wns), 1), "logic_levels": int(s["logic_levels"]),
        "critical_start": s["startpoint"], "critical_end": s["endpoint"],
        "slice_luts": util(u, "Slice LUTs"), "lut_logic": util(u, "LUT as Logic"),
        "lut_memory": util(u, "LUT as Memory"), "ff": util(u, "Slice Registers"),
        "bram_tiles": util(u, "Block RAM Tile"), "ramb36": util(u, "RAMB36/FIFO*"), "ramb18": util(u, "RAMB18"),
        "dsp": util(u, "DSPs"),
        "power_total_w": power(p, "Total On-Chip Power (W)"), "power_dynamic_w": power(p, "Dynamic (W)"),
    }


def coremark():
    """run name -> (CoreMark/MHz, .text bytes) at -O2, from the CoreMark and I-cache study results"""
    out = {}
    cm = ROOT / "tests" / "results" / "coremark.json"
    if cm.exists():
        for r in json.loads(cm.read_text())["runs"]:
            for run_name, cfg in CM_CONFIG.items():
                if r["config"] == cfg and r["opt"] == "O2" and r["run"] == "performance":
                    out[run_name] = (r["coremark_per_mhz"], r["size"]["text"])
    st = ROOT / "tests" / "results" / "icache_study.json"
    if st.exists():
        pts = json.loads(st.read_text())["points"]
        for run_name, (cfg, ab, lw) in CM_ICACHE.items():
            for p in pts:
                if p["config"] == cfg and p["size_words"] == 1 << ab and p["line_words"] == lw:
                    base = out.get("v2.0_" + cfg)  # same program, so the same .text
                    out[run_name] = (p["coremark_per_mhz"], base[1] if base else None)
    return out


def delta_table(rows):
    by = {r["run"]: r for r in rows}
    cm = coremark()
    hdr = ("| Added | Slice LUTs | FF | DSP | BRAM tiles | Fmax (MHz) | CoreMark/MHz (-O2) | .text (-O2, B) |\n"
           "|---|---|---|---|---|---|---|---|\n")
    lines = []
    for what, a, b in DELTAS:
        if a not in by or b not in by:
            continue
        x, y = by[a], by[b]

        def d(k):
            return f"{x[k] - y[k]:+}" if isinstance(x[k], (int, float)) and isinstance(y[k], (int, float)) else "?"
        ca, cb = cm.get(a), cm.get(b)
        cms = f"{cb[0]} -> {ca[0]}" if ca and cb else ""
        txt = f"{cb[1]} -> {ca[1]}" if ca and cb and ca[1] and cb[1] and ca[1] != cb[1] else ""
        lines.append(f"| {what} | {d('slice_luts')} ({x['slice_luts']}) | {d('ff')} ({x['ff']}) | {d('dsp')} | "
                     f"{d('bram_tiles')} | {y['fmax_mhz']} -> {x['fmax_mhz']} | {cms} | {txt} |")
    return hdr + "\n".join(lines) + "\n"


def main():
    rows = [r for r in (run(n) for n in RUNS) if r]
    (ROOT / "results").mkdir(exist_ok=True)
    (ROOT / "results" / "fpga_compare.json").write_text(json.dumps(rows, indent=1) + "\n")
    hdr = ("| Run | Part | Config | WNS @ 150 MHz (ns) | Fmax (MHz) | Levels | Slice LUTs (logic / mem) | FF "
           "| DSP | BRAM tiles | Power total / dyn (W) |\n|---|---|---|---|---|---|---|---|---|---|---|\n")
    lines = [f"| {r['run']} | {r['part']} | {r['config']} | {r['wns_ns']:+.3f} | {r['fmax_mhz']} | "
             f"{r['logic_levels']} | {r['slice_luts']} ({r['lut_logic']} / {r['lut_memory']}) | {r['ff']} | "
             f"{r['dsp']} | {r['bram_tiles']} | {r['power_total_w']} / {r['power_dynamic_w']} |" for r in rows]
    crit = [f"- `{r['run']}`: `{r['critical_start']}` -> `{r['critical_end']}`" for r in rows]
    md = (hdr + "\n".join(lines) + "\n\n## Cost of each v2.0 feature\n\nDifference between the two runs "
          "(value with the feature in brackets); Fmax without -> with; CoreMark from tests/results/coremark.json "
          "and icache_study.json. One place-and-route run per point: differences of about +-0.2 ns in WNS are "
          "placement noise (the v1.1 RAM sweep, README 7.2).\n\n" + delta_table(rows) +
          "\nCritical paths:\n\n" + "\n".join(crit) + "\n")
    (ROOT / "results" / "fpga_compare.md").write_text(md)
    print(md)


if __name__ == "__main__":
    main()
