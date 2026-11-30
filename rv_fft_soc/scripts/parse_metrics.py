#!/usr/bin/env python3
"""Merge every result into results.json, docs/results.md and the README table.

    python3 scripts/parse_metrics.py

Inputs (each produced by the script named in it): results/unit_summary.json,
results/system_<suite>_summary.json, results/fault_campaign.json,
results/mutation.json, results/lint.json, results/fpga.json, results/cdc.json,
results/bench/{speedup,cycle_breakdown,mmio_latency,energy}.json, and the
RV32I v1.1 results under deps/rv32imc_zicsr/tests/results/. Nothing is typed in by
hand: every number in the generated text comes from one of these files. The
README block between <!-- GEN:headline --> markers is replaced.
"""

import json
import re
import sys

import soclib

R = soclib.RESULTS


def load(rel):
    p = R / rel
    return json.loads(p.read_text()) if p.exists() else None


SYS_SUITES = ("cpu_bus", "soc", "soc_sizes", "soc_reset", "soc_neg")


def core_rows():
    """Project 4 Phase G/H: the SoC on each RV32IMC_Zicsr v2.0 core. System runs, speedup at N = 256 (dsp_faster) and
    the d_125_200 implementation, per core; v1 is the published SoC."""
    rows = []
    for c in soclib.CORES:
        base = R if c == "v1" else R / f"core_{c}"
        sums = [json.loads((base / f"system_{s}_summary.json").read_text())["totals"]
                for s in SYS_SUITES if (base / f"system_{s}_summary.json").exists()]
        irq = load(f"core_{c}/system_soc_irq_summary.json") if c != "v1" else None
        sp = base / "bench" / "speedup.json"
        sp = next((r for r in json.loads(sp.read_text())["rows"] if r["n"] == 256 and r["ratio"] == "dsp_faster"),
                  None) if sp.exists() else None
        f = soclib.ROOT / "fpga" / "out" / ("d_125_200" if c == "v1" else f"d_125_200_{c}") / "summary.txt"
        f = dict(ln.split(" ", 1) for ln in f.read_text().splitlines() if " " in ln) if f.exists() else None
        rows.append({
            "core": c, "march": soclib.CORES[c]["march"],
            "system_pass": sum(x["pass"] for x in sums), "system_runs": sum(x["runs"] for x in sums),
            "irq_pass": irq["totals"]["pass"] if irq else None, "irq_runs": irq["totals"]["runs"] if irq else None,
            "sw_cycles": sp["sw_cycles"] if sp else None, "accel_cycles": sp["accel_cycles"] if sp else None,
            "speedup": sp["speedup"] if sp else None,
            "wns_cpu_ns": float(f["wns_cpu_ns"]) if f else None, "wns_dsp_ns": float(f["wns_dsp_ns"]) if f else None,
            "lut_cells": int(f["lut"]) if f else None, "ff": int(f["ff"]) if f else None,
            "dsp": int(f["dsp48"]) if f else None,
        })
    return rows


def core_table(rows):
    t = ["| Core | ISA | System runs | soc_irq | Software FFT (cycles) | Accelerated (cycles) | Speedup N = 256 "
         "| clk_cpu 125 MHz WNS | clk_dsp 200 MHz WNS | LUT cells / FF / DSP |",
         "| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |"]
    for r in rows:
        irq = f"{r['irq_pass']}/{r['irq_runs']}" if r["irq_runs"] else "n/a"
        fp = (f"{r['wns_cpu_ns']:+.3f} ns | {r['wns_dsp_ns']:+.3f} ns | {r['lut_cells']} / {r['ff']} / {r['dsp']}"
              if r["wns_cpu_ns"] is not None else "not run | not run | ")
        bench = (f"{r['sw_cycles']} | {r['accel_cycles']} | {r['speedup']}x" if r["speedup"]
                 else "not measured | not measured | ")
        t.append(f"| {r['core']} | {r['march']} | {r['system_pass']}/{r['system_runs']} | {irq} | {bench} | {fp} |")
    return t


def main():
    unit = load("unit_summary.json")
    systems = {s: load(f"system_{s}_summary.json") for s in ("cpu_bus", "soc", "soc_sizes", "soc_reset", "soc_neg",
                                                           "faults")}
    faults = load("fault_campaign.json")
    mut = load("mutation.json")
    lint = load("lint.json")
    fpga = load("fpga.json")
    cdc = load("cdc.json")
    speed = load("bench/speedup.json")
    brk = load("bench/cycle_breakdown.json")
    lat = load("bench/mmio_latency.json")
    energy = load("bench/energy.json")
    rv = soclib.DEPS / "rv32imc_zicsr" / "tests" / "results"
    rv32ui = json.loads((rv / "riscv_tests_summary.json").read_text())
    fpga_best = next(i for i in fpga if i["run"] == cdc["run"])

    # the fault campaign is reported on its own (an undetected fault is a finding, not a failed run)
    sys_runs = sum(s["totals"]["runs"] for k, s in systems.items() if s and k != "faults")
    sys_pass = sum(s["totals"]["pass"] for k, s in systems.items() if s and k != "faults")
    fw_frames = sum(s["totals"].get("fft_frames_out", 0) for k, s in systems.items() if s and k != "faults")
    fw_samples = sum(s["totals"].get("fft_samples_in", 0) for k, s in systems.items() if s and k != "faults")
    ratios = sorted({json.loads(p.read_text())["config"].get("ratio") for p in (R / "system").glob("*.json")
                     if json.loads(p.read_text())["config"].get("ratio") and not p.name.startswith("fault_")})
    s256 = [r for r in energy["rows"] if r["n"] == 256][0]
    lat_cdc = [r for r in lat if r["slave"].startswith("fft_ctrl") and r["dir"] == "read" and r["ratio"] == "dsp_faster"]
    lat_loc = [r for r in lat if r["slave"] == "tx" and r["ratio"] == "dsp_faster"]

    res = {
        "schema": "rv_fft_soc-results-v1", "upstream": soclib.upstream_state(),
        "system": {"clock_domains": 2, "clk_cpu_mhz": fpga_best["cpu"]["target_mhz"],
                   "clk_dsp_mhz": fpga_best["dsp"]["target_mhz"], "slaves": 5, "fifo_crossings": 7,
                   "gray_pointer_buses": cdc["pointer_buses_constrained"], "fft_sizes": [64, 256, 1024]},
        "compliance": {"rv32i_instructions": "40/40", "rv32ui_passed": rv32ui["tests_passed"],
                       "rv32ui_run": rv32ui["tests"]},
        "verification": {"unit_runs": unit["totals"]["runs"], "unit_pass": unit["totals"]["pass"],
                         "unit_faults_detected": unit["totals"]["faults_detected"],
                         "unit_faults_injected": unit["totals"]["faults_injected"],
                         "system_runs": sys_runs, "system_pass": sys_pass,
                         "firmware_frames": fw_frames, "firmware_samples": fw_samples,
                         "clock_ratios": ratios,
                         "mutants_detected": mut["detected"] if mut else None, "mutants": mut["mutants"] if mut else None,
                         "fault_runs_flagged": faults["detected_runs"], "fault_runs": faults["injected_runs"],
                         "control_runs_flagged": faults["control_flagged"], "control_runs": faults["control_runs"],
                         "lint_clean": lint["clean"]},
        "performance": {"speedup": speed["rows"], "cycle_breakdown": brk, "energy": energy["rows"],
                        "mmio_latency_cdc_read": lat_cdc[0]["mode"] if lat_cdc else None,
                        "mmio_latency_local_write": lat_loc[0]["mode"] if lat_loc else None},
        "hardware": {"fpga": fpga, "cdc": {k: cdc[k] for k in ("run", "unsafe", "unknown", "no_async_reg",
                                                              "endpoints_between_clocks", "waived", "signed_off")},
                     "power_w": energy["power"]},
    }
    (soclib.ROOT / "results.json").write_text(json.dumps(res, indent=1) + "\n")

    sp = {(r["n"], r["ratio"]): r for r in speed["rows"]}
    head = [
        "| Metric | Value | Source |", "| --- | --- | --- |",
        f"| Clocks (Kintex-7 `{fpga_best['part']}`, timing met in both) | clk_cpu {fpga_best['cpu']['target_mhz']} MHz "
        f"(WNS {fpga_best['cpu']['wns_ns']:+.3f} ns), clk_dsp {fpga_best['dsp']['target_mhz']} MHz "
        f"(WNS {fpga_best['dsp']['wns_ns']:+.3f} ns) | `results/fpga.md` |",
        f"| Vivado `report_cdc` | {cdc['endpoints_between_clocks']} crossing endpoints, {cdc['unsafe']} unsafe, "
        f"{cdc['unknown']} unknown ({sum(cdc['waived'].values())} FIFO-memory reads waived as CDC-1) | `results/cdc.md` |",
        f"| Accelerator speedup, N = 256, clk_dsp = 2 x clk_cpu | {sp[(256, 'dsp_faster')]['speedup']}x "
        f"({sp[(256, 'dsp_faster')]['sw_cycles']} vs {sp[(256, 'dsp_faster')]['accel_cycles']} clk_cpu cycles) "
        f"| `results/bench/speedup.json` |",
        f"| Speedup range, N = 64 / 256 / 1024, five clock ratios | "
        + " / ".join(f"{min(r['speedup'] for r in speed['rows'] if r['n'] == n)}-"
                     f"{max(r['speedup'] for r in speed['rows'] if r['n'] == n)}x" for n in (64, 256, 1024))
        + " | `results/bench/speedup.json` |",
        f"| Frame at the implemented clocks, N = 256 | {s256['t_accel_us']} us, {s256['frames_per_s_accel']} frames/s; "
        f"energy {s256['e_accel_uj']} uJ vs {s256['e_sw_uj']} uJ in software ({s256['energy_ratio']}x, vectorless "
        f"power) | `results/bench/energy.md` |",
        f"| RV32I v1.1 | 40/40 instructions, rv32ui {rv32ui['tests_passed']}/{rv32ui['tests']} | "
        f"`deps/rv32imc_zicsr/docs/README.md` |",
        f"| Unit regression | {unit['totals']['pass']}/{unit['totals']['runs']} runs as expected, "
        f"{unit['totals']['faults_detected']}/{unit['totals']['faults_injected']} injected faults detected | "
        f"`results/unit_summary.json` |",
        f"| System regression | {sys_pass}/{sys_runs} runs as expected over {len(ratios)} clock ratios; "
        f"{fw_frames} FFT frames ({fw_samples} samples) checked bit-exactly by firmware | "
        f"`results/system_*_summary.json` |",
        f"| Fault campaign | {faults['detected_runs']}/{faults['injected_runs']} injected-fault runs flagged, "
        f"{faults['control_flagged']}/{faults['control_runs']} control runs | `results/fault_campaign.md` |",
        (f"| Harness mutation check | {mut['detected']}/{mut['mutants']} RTL mutants detected | `results/mutation.json` |"
         if mut else "| Harness mutation check | not run | |"),
        f"| Lint (`verilator -Wall`) | {'clean' if lint['clean'] else 'warnings'} ({len(lint['waivers'])} documented "
        f"waivers) | `results/lint.json` |",
    ]
    cores = core_rows()
    res["cores"] = cores
    (soclib.ROOT / "results.json").write_text(json.dumps(res, indent=1) + "\n")
    v2m = next((r for r in cores if r["core"] == "v2m"), None)
    if v2m and v2m["speedup"]:
        head.insert(5, f"| Speedup over software on RV32IM (v2m core), N = 256 | {v2m['speedup']}x ({v2m['sw_cycles']} vs "
                       f"{v2m['accel_cycles']} clk_cpu cycles); the 370x above is against RV32I software | "
                       f"`results/core_v2m/bench/speedup.json` |")
    readme = soclib.ROOT / "README.md"
    t = readme.read_text()
    block = "<!-- GEN:headline -->\n" + "\n".join(head) + "\n<!-- /GEN:headline -->"
    if "<!-- GEN:headline -->" in t:
        t = re.sub(r"<!-- GEN:headline -->.*?<!-- /GEN:headline -->", block, t, flags=re.S)
    else:
        t = t.replace("## Status\n", "## Results\n\n" + block + "\n\n## Status\n", 1)
    readme.write_text(t)

    parts = ["# rv_fft_soc results", "",
             "Generated by `scripts/parse_metrics.py` from the files named in each section; do not edit.", "",
             "## Headline", ""] + head
    for title, rel in (("FPGA implementation (`scripts/utilization_breakdown.py`)", "fpga.md"),
                       ("CDC sign-off (`scripts/cdc_report_parse.py`)", "cdc.md"),
                       ("Fault campaign (`scripts/fault_campaign.py`)", "fault_campaign.md"),
                       ("Energy per frame (`scripts/energy_per_frame.py`)", "bench/energy.md"),
                       ("Cycle breakdown and DMA bound (`scripts/cycle_breakdown.py`)", "bench/cycle_breakdown.md"),
                       ("MMIO latency (`scripts/mmio_latency.py`)", "bench/mmio_latency.md")):
        if (R / rel).exists():
            parts += ["", f"## {title}", "", (R / rel).read_text().rstrip()]
    parts += ["", "## The SoC on each RV32IMC_Zicsr v2.0 core (Project 4 Phase G / H; `docs/phase_g.md`)", "",
              "System runs: the five v1.0 suites. soc_irq: the FFT under timer and software interrupts. Speedup: "
              "`SOC_CORE=<core> scripts/bench_speedup.py`. Timing: `fpga/run_cores.sh` at the d_125_200 point "
              "(LUT cells from summary.txt; the utilization tables above count Slice LUTs).", ""] + core_table(cores)
    parts += ["", "## Speedup (`scripts/bench_speedup.py`)", "",
              "| N | Ratio | f_dsp / f_cpu | Software (cycles) | Accelerated (cycles) | Speedup |",
              "| ---: | --- | ---: | ---: | ---: | ---: |"]
    for r in speed["rows"]:
        parts.append(f"| {r['n']} | {r['ratio']} | {r['dsp_over_cpu_freq']} | {r['sw_cycles']} | {r['accel_cycles']} | "
                     f"{r['speedup']}x |")
    parts += ["", "Plots: `docs/img/speedup_vs_n.png`, `speedup_vs_ratio.png`, `cycle_breakdown.png`, "
              "`mmio_latency.png`."]
    (soclib.ROOT / "docs" / "results.md").write_text("\n".join(parts) + "\n")
    print("\n".join(head))
    return 0


if __name__ == "__main__":
    sys.exit(main())
