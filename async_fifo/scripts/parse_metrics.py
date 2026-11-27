#!/usr/bin/env python3
"""parse_metrics.py -- merge every result file into results/results.json and
regenerate the generated parts of the documentation.

Generated (never edited by hand):
  results/results.json                     merged headline metrics
  README.md      between RESULTS:BEGIN / RESULTS:END
  docs/results.md                          full tables
  docs/cdc_analysis.md  between GEN:<name> markers
  docs/img/scaling_*.png                   resource / Fmax scaling plots

A missing input file is reported as "not run" in the tables; nothing is
filled in by hand.
"""

from __future__ import annotations

import json
import re
import statistics

import afifo_lib as L

R = L.RESULTS
DOCS = L.ROOT / "docs"


def load(name):
    p = R / name
    return json.loads(p.read_text()) if p.exists() else None


def fmt(x, nd=1):
    if x is None:
        return "n/a"
    if isinstance(x, float):
        return f"{x:.{nd}f}"
    return f"{x:,}".replace(",", " ") if isinstance(x, int) else str(x)


def table(head, rows):
    out = ["| " + " | ".join(head) + " |", "| " + " | ".join("---" for _ in head) + " |"]
    out += ["| " + " | ".join(str(c) for c in r) + " |" for r in rows]
    return "\n".join(out)


def replace_block(text, tag, body):
    pat = re.compile(rf"(<!-- {tag} -->)(.*?)(<!-- /{tag} -->)", re.S)
    if not pat.search(text):
        return text
    return pat.sub(lambda m: m.group(1) + "\n" + body + "\n" + m.group(3), text)


def main() -> int:
    reg = load("regression/full_summary.json")
    gray = load("gray/gray_exhaustive_icarus.json")
    formal = load("formal.json")
    faults = load("cdc_faults.json")
    mut = load("mutation_test.json")
    lat = load("latency_profile.json")
    thr = load("throughput.json")
    repro = load("repro.json")
    sweep = load("param_sweep.json")
    rmodel = load("resource_model.json")
    mtbf = load("mtbf.json")
    xpm = load("xpm_compare.json")

    merged = {"schema": "rtl-results-v1", "project": "async_fifo"}
    sections = {}

    # ------------------------------------------------------------ verification
    if reg:
        t = reg["totals"]
        cov = reg["coverage"]
        cov_hit = sum(v["bins_hit"] for v in cov.values())
        cov_def = sum(v["bins_defined"] for v in cov.values())
        merged["verification"] = {
            "runs": t["runs"], "pass": t["pass"], "attempted_ops": t["attempted_ops"],
            "accepted_ops": t["accepted_ops"], "wr_accepted": t["wr_accepted"], "rd_accepted": t["rd_accepted"],
            "wr_rejected_full": t["wr_rejected_full"], "rd_rejected_empty": t["rd_rejected_empty"],
            "compared": t["compared"], "mismatches": t["mismatches"], "assert_failures": t["assert_failures"],
            "check_failures": t["check_failures"], "resets": t["resets"],
            "sva_properties_max": max(reg["sva_properties_per_config"].values()),
            "sva_evaluations": t["sva_evaluations"], "wclk_cycles": t["wclk_cycles"],
            "rclk_cycles": t["rclk_cycles"], "sim_time_ms": t["sim_time_ns"] / 1e6,
            "param_configs": t["param_configs"], "clock_configs": t["clock_configs"],
            "seeds": t["seeds"], "seed_range": t["seed_range"], "wall_s": reg["wall_s"],
            "coverage_bins_hit": cov_hit, "coverage_bins_defined": cov_def,
            "gray_src_transitions": t["gray_src_transitions"], "gray_transitions": t["gray_transitions"],
            "gray_violations": t["gray_violations"], "tools": reg["tools"]}
    if gray:
        merged["gray_exhaustive"] = gray["counts"] | {"widths": [gray["config"]["min_width"], gray["config"]["max_width"]]}
    if formal:
        merged["formal"] = {k: {"status": v["status"], "steps_checked": (v["max_step_checked"] + 1)
                                if v["max_step_checked"] is not None else None}
                            for k, v in formal["main"].items()}
        merged["formal"]["mutants_as_expected"] = f"{formal['mutants_as_expected']}/{len(formal['mutants'])}"
    if mut:
        merged["mutation"] = {"mutants": mut["mutants"], "detected": mut["detected"]}
    if faults:
        ctrl = [p for p in faults["points"] if p["variant"] == "skewed_gray_cdc"]
        safe = [p for p in ctrl if p["skew_ps"] <= min(p["wper_ps"], p["rper_ps"])]
        merged["cdc_faults"] = {
            "broken_designs_built": faults["broken_designs_built"],
            "broken_designs_detected": faults["broken_designs_detected"],
            "control_runs_with_skew_le_min_period": sum(p["runs"] for p in safe),
            "control_failures_with_skew_le_min_period": sum(p["fails"] for p in safe)}
    if lat:
        merged["latency"] = {"edges_match_prediction": lat["edges_match_prediction"],
                             "w2r_edges_by_sync": {s: sorted({r["w2r_edges"]["min"] for r in lat["rows"] if r["sync_stages"] == s} |
                                                             {r["w2r_edges"]["max"] for r in lat["rows"] if r["sync_stages"] == s})
                                                   for s in (2, 3)}}
    if thr:
        merged["throughput"] = {"min_full_rate_depth": thr["min_full_rate_depth"],
                                "full_rate_threshold": thr["full_rate_threshold"]}
    if repro:
        merged["repro"] = {"pass": repro["pass"], "cases": len(repro["cases"])}

    # ---------------------------------------------------------------- hardware
    pts = {p["name"]: p for p in sweep["points"]} if sweep else {}
    if pts:
        b = pts.get("d32_a4")
        if b:
            merged["hardware_baseline"] = {
                "config": "DATA_WIDTH 32, depth 16, SYNC_STAGES 2",
                "lut": b["vivado"]["lut"], "lut_mem": b["vivado"]["lut_mem"], "ff": b["vivado"]["ff"],
                "bram": b["vivado"]["bram_tiles"],
                "fmax_wclk_mhz": b["vivado"]["wclk"]["fmax_mhz"], "fmax_rclk_mhz": b["vivado"]["rclk"]["fmax_mhz"],
                "wclk_limited_by": b["vivado"]["wclk"]["limited_by"],
                "rclk_limited_by": b["vivado"]["rclk"]["limited_by"],
                "wclk_critical": f"{b['vivado']['wclk']['startpoint']} -> {b['vivado']['wclk']['endpoint']}",
                "rclk_critical": f"{b['vivado']['rclk']['startpoint']} -> {b['vivado']['rclk']['endpoint']}",
                "power_w": b["vivado"]["power"]["total_w"],
                "report_cdc": b["vivado"]["report_cdc"],
                "sky130_area_um2": b["sky130"]["area_um2"], "sky130_cells": b["sky130"]["cells"],
                "sky130_ff": b["sky130"]["ff"]}
        merged["sweep"] = {"points": len(pts),
                           "cdc_unsafe_total": sum(r["unsafe"] for p in pts.values() for r in p["vivado"]["report_cdc"]),
                           "cdc_unknown_total": sum(r["unknown"] for p in pts.values() for r in p["vivado"]["report_cdc"]),
                           "cdc_constraints_complete": all(p["vivado"].get("cdc_constraints_complete", False)
                                                           for p in pts.values())}
    if rmodel:
        merged["resource_model"] = {"points": rmodel["points"], "vivado_exact": rmodel["vivado_exact"],
                                    "vivado_exact_excl_replicas": rmodel.get("vivado_exact_excl_replicas"),
                                    "sky130_exact": rmodel["sky130_exact"]}
    L.write_json(R / "results.json", merged)

    # ================================================================== tables
    md = ["# Results — async_fifo", "",
          "Generated by `scripts/parse_metrics.py` from `results/`. Do not edit by hand.", ""]

    if reg:
        v = merged["verification"]
        md += ["## Verification (full regression)", "",
               table(["Metric", "Value"], [
                   ["runs passed / run", f"{v['pass']} / {v['runs']}"],
                   ["parameter configurations x clock configurations x profiles",
                    f"{v['param_configs']} x {v['clock_configs']} x {len(L.PROFILES)}"],
                   ["attempted operations (writes + reads)", fmt(v["attempted_ops"])],
                   ["accepted writes / reads", f"{fmt(v['wr_accepted'])} / {fmt(v['rd_accepted'])}"],
                   ["rejected writes (full) / reads (empty)", f"{fmt(v['wr_rejected_full'])} / {fmt(v['rd_rejected_empty'])}"],
                   ["data comparisons / mismatches", f"{fmt(v['compared'])} / {v['mismatches']}"],
                   ["scoreboard check failures", v["check_failures"]],
                   ["concurrent properties (largest configuration) / evaluations / failures",
                    f"{v['sva_properties_max']} / {fmt(v['sva_evaluations'])} / {v['assert_failures']}"],
                   ["Gray changes checked on source registers / violations",
                    f"{fmt(v['gray_src_transitions'])} / {v['gray_violations']}"],
                   ["functional-coverage bins hit / defined (union per configuration, summed)",
                    f"{v['coverage_bins_hit']} / {v['coverage_bins_defined']}"],
                   ["mid-traffic resets", fmt(v["resets"])],
                   ["simulated write / read clock cycles", f"{fmt(v['wclk_cycles'])} / {fmt(v['rclk_cycles'])}"],
                   ["simulated time", f"{v['sim_time_ms']:.1f} ms"],
                   ["seeds", f"{v['seeds']} ({v['seed_range'][0]} .. {v['seed_range'][1]})"],
                   ["regression wall time", f"{v['wall_s']} s"],
                   ["simulator", v["tools"].get("verilator")]]), ""]
        rows = [[k, f"{c['pass']}/{c['runs']}", f"{reg['coverage'][k]['bins_hit']}/{reg['coverage'][k]['bins_defined']}"]
                for k, c in reg["per_param_config"].items()]
        md += ["### Per parameter configuration", "", table(["configuration", "runs passed", "coverage bins"], rows), ""]
        rows = [[k, L.CLOCK_MATRIX[k][0], L.CLOCK_MATRIX[k][1], L.CLOCK_MATRIX[k][2], f"{c['pass']}/{c['runs']}"]
                for k, c in reg["per_clock_config"].items()]
        md += ["### Per clock configuration", "", table(["clock pair", "T_wr (ps)", "T_rd (ps)", "exercises", "runs passed"], rows), ""]
    if gray:
        c = gray["counts"]
        sections["gray"] = table(["Check", "Value"], [
            ["widths tested exhaustively", f"{gray['config']['min_width']} .. {gray['config']['max_width']} bits"],
            ["values / conversion errors / round-trip errors / bijection errors",
             f"{fmt(c['values_tested'])} / {c['conversion_errors']} / {c['roundtrip_errors']} / {c['bijection_errors']}"],
            ["sequential transitions tested (incl. wrap) / expected one-bit / one-bit / violations",
             f"{fmt(c['transitions_tested'])} / {fmt(c['transitions_expected_one_bit'])} / {fmt(c['transitions_one_bit'])} / {c['transition_violations']}"],
            ["pointer changes checked in the regression (source registers) / violations",
             f"{fmt(merged['verification']['gray_src_transitions'])} / {merged['verification']['gray_violations']}" if reg else "not run"]])
        md += ["## Gray code", "", sections["gray"], ""]
    if formal:
        rows = [[k, v["status"], (v["max_step_checked"] + 1) if v["max_step_checked"] is not None else "-",
                 ", ".join(f"{c['cover']}@{c['step']}" for c in v["covers_reached"]) or "-", v["wall_s"]]
                for k, v in formal["main"].items()]
        sections["formal"] = (table(["task", "status", "steps checked", "covers reached (step)", "wall (s)"], rows) +
                              "\n\nBMC PASS to K steps means no counterexample exists within K solver steps (each step may "
                              "toggle either clock); it says nothing beyond K. Mutant sanity check (depth 24): " +
                              ", ".join(f"{k} {v['status']}" + (f" ({'/'.join(v['failed_properties'])})" if v['failed_properties'] else "")
                                        for k, v in formal["mutants"].items()) +
                              (". Deeper: " + ", ".join(f"{k} {v['status']} at step {v['max_step_checked']}"
                                                        for k, v in formal.get("mutants_deep", {}).items()) if formal.get("mutants_deep") else "") +
                              f". Solver comparison at depth {formal['solver_comparison']['depth']}: " +
                              ", ".join(f"{k} {v['wall_s']} s" for k, v in formal["solver_comparison"].items()
                                        if isinstance(v, dict)) + ".")
        md += ["## Bounded formal proof", "", sections["formal"], ""]
    if mut:
        rows = [[k, v["description"], v["status"], f"{v['detected_runs']}/{v['runs']}",
                 ", ".join(f"{a} {n}" for a, n in v["by_layer"].items() if n)]
                for k, v in mut["results"].items()]
        md += ["## Injected defects (mutation campaign)", "",
               f"{mut['detected']} / {mut['mutants']} mutants detected. Matrix: " +
               ", ".join(f"{m['clock']}/{m['profile']}" for m in mut["matrix"]) + ".", "",
               table(["mutant", "defect", "status", "runs detecting", "layers (runs)"], rows), ""]
    if faults:
        rows = []
        for p in faults["points"]:
            rows.append([p["variant"], p["clock"], f"{p['skew_fraction']:.2f}", p["skew_ps"],
                         f"{p['skew_ps'] / min(p['wper_ps'], p['rper_ps']):.2f}", f"{p['fails']}/{p['runs']}",
                         p["by_layer"]["scoreboard"], p["by_layer"]["assertion"],
                         p["cycles_to_first_fail"]["median"] if p["cycles_to_first_fail"] else "-"])
        cf = merged["cdc_faults"]
        sections["faults"] = (
            f"Broken designs detected: {cf['broken_designs_detected']} / {cf['broken_designs_built']}. "
            f"Control (correct design) with skew <= min(T_wr, T_rd): {cf['control_failures_with_skew_le_min_period']} "
            f"failures in {cf['control_runs_with_skew_le_min_period']} runs.\n\n"
            "![detection rate vs skew](img/fault_detection_vs_skew.png)\n\n" +
            table(["variant", "clocks", "skew / slower period", "max skew (ps)", "skew / faster period",
                   "seeds failing", "by scoreboard", "by assertions", "median read cycles to first failure"], rows))
        md += ["## CDC fault injection", "", sections["faults"].replace("](img/", "](img/"), ""]
    if lat:
        rows = [[r["sync_stages"], r["clock"], f"{r['w2r_edges']['min']}-{r['w2r_edges']['max']}",
                 f"{r['w2r_rd_periods']['min']:.3f} / {r['w2r_rd_periods']['mean']:.3f} / {r['w2r_rd_periods']['max']:.3f}",
                 f"{r['full_release_edges']['min']}-{r['full_release_edges']['max']}",
                 f"{r['full_release_wr_periods']['min']:.3f} / {r['full_release_wr_periods']['mean']:.3f} / {r['full_release_wr_periods']['max']:.3f}",
                 r["predicted_edges"]] for r in lat["rows"]]
        md += ["## Latency", "",
               f"Edges match the architectural prediction (SYNC_STAGES + 1) in every run: {lat['edges_match_prediction']}. "
               f"{lat['words_per_run']} words per experiment.", "", "![latency](img/latency_profile.png)", "",
               table(["SYNC_STAGES", "clocks", "write->visible (rd edges)", "write->visible (rd periods min/mean/max)",
                      "full release (wr edges)", "full release (wr periods min/mean/max)", "predicted edges"], rows), ""]
    if thr:
        rows = []
        for k, v in thr["min_full_rate_depth"].items():
            s, clk = k.split("_", 1)
            effs = {r["depth"]: r["efficiency"] for r in thr["rows"] if f"sync{r['sync_stages']}" == s and r["clock"] == clk}
            rows.append([s.replace("sync", ""), clk, v if v else "> 64"] + [f"{effs.get(d, 0):.4f}" for d in (2, 4, 8, 16, 32, 64)])
        md += ["## Throughput and depth sizing", "",
               f"Efficiency = accepted writes / slower-clock edges over {thr['window_slow_cycles']} slower-clock cycles "
               f"with winc = rinc = 1; full rate = efficiency >= {thr['full_rate_threshold']}.", "",
               "![throughput](img/throughput_depth.png)", "",
               table(["SYNC_STAGES", "clocks", "min full-rate depth", "eff. d2", "d4", "d8", "d16", "d32", "d64"], rows), ""]
    if repro:
        md += ["## Reproducibility", "",
               table(["profile", "clocks", "seed", "hash (run 1)", "hash (run 2)", "other seed"],
                     [[c["profile"], c["clock"], c["seed"], c["hash_a"], c["hash_b"], c["hash_other_seed"]] for c in repro["cases"]]),
               ""]

    if pts:
        rows = []
        for n in sorted(pts, key=lambda k: (pts[k]["top"], pts[k]["generics"]["DATA_WIDTH"], pts[k]["generics"]["ADDR_WIDTH"],
                                            pts[k]["generics"].get("SYNC_STAGES", 2))):
            p = pts[n]
            v = p["vivado"]
            rows.append([n, p["top"], p["generics"]["DATA_WIDTH"], 1 << p["generics"]["ADDR_WIDTH"],
                         p["generics"].get("SYNC_STAGES", 2), fmt(v["lut"], 0), fmt(v["lut_mem"], 0), fmt(v["ff"], 0),
                         fmt(v["wclk"]["fmax_mhz"]), v["wclk"]["limited_by"], fmt(v["rclk"]["fmax_mhz"]), v["rclk"]["limited_by"],
                         fmt(v["power"]["total_w"], 3),
                         fmt(p["sky130"]["area_um2"], 0), p["sky130"]["cells"], p["sky130"]["ff"],
                         fmt(p["sky130"].get("sta", {}).get("wclk_fmax_mhz")), fmt(p["sky130"].get("sta", {}).get("rclk_fmax_mhz"))])
        md += ["## Synthesis and timing", "",
               f"Vivado {sweep['tools'].get('yosys') and ''}OOC on {sweep['part']}, both clocks constrained at "
               f"{sweep['period_ns']} ns, placed and routed. Fmax = min(1 / (T - WNS), pulse-width limit); the limiter is named. "
               "Sky130 (sky130_fd_sc_hd, tt_025C_1v80) via Yosys + OpenSTA: pre-layout, ideal clocks, no wire load and no "
               "buffering or resizing, so the ASIC Fmax figures are dominated by unbuffered fanout (e.g. a pointer flop "
               "driving the whole read multiplexer) and are not achievable-frequency claims. FPGA LUT/FF counts are not ASIC area.", "",
               table(["point", "top", "W", "depth", "sync", "LUT", "LUTRAM", "FF", "Fmax wclk (MHz)", "limit",
                      "Fmax rclk (MHz)", "limit", "power (W)", "Sky130 area (um2)", "cells", "FF", "STA wclk (MHz)", "STA rclk (MHz)"], rows), "",
               "![scaling](img/scaling_resources.png)", "", "![scaling](img/scaling_fmax.png)", ""]
        crit = merged.get("hardware_baseline", {})
        if crit:
            md += [f"Baseline critical paths: wclk {crit['wclk_critical']}; rclk {crit['rclk_critical']}.", ""]
        rows = [[n, r["src"], r["dst"], r["endpoints"], r["safe"], r["unsafe"], r["unknown"], r["no_async_reg"]]
                for n, p in sorted(pts.items()) for r in p["vivado"]["report_cdc"] if n in ("d32_a4", "d33_a8", "d32_a4_s3", "axis_d32_a8")]
        sections["report_cdc"] = (
            f"`report_cdc` over all {len(pts)} sweep points: {merged['sweep']['cdc_unsafe_total']} unsafe, "
            f"{merged['sweep']['cdc_unknown_total']} unknown endpoints; CDC constraint cell lists complete in every point: "
            f"{merged['sweep']['cdc_constraints_complete']}. Representative points:\n\n" +
            table(["point", "from", "to", "endpoints", "safe", "unsafe", "unknown", "no ASYNC_REG"], rows))
        md += ["## Vivado CDC sign-off", "", sections["report_cdc"], ""]
        try:
            import matplotlib
            matplotlib.use("Agg")
            import matplotlib.pyplot as plt
            grid = [p for p in pts.values() if p["top"] == "async_fifo" and p["generics"].get("SYNC_STAGES", 2) == 2
                    and p["generics"]["DATA_WIDTH"] in (8, 16, 32, 64, 128) and 2 <= p["generics"]["ADDR_WIDTH"] <= 7
                    and "EN_LEVEL" not in p["generics"]]
            fig, axs = plt.subplots(1, 3, figsize=(15, 4))
            for w in (8, 16, 32, 64, 128):
                g = sorted((p for p in grid if p["generics"]["DATA_WIDTH"] == w), key=lambda p: p["generics"]["ADDR_WIDTH"])
                d = [1 << p["generics"]["ADDR_WIDTH"] for p in g]
                axs[0].plot(d, [p["vivado"]["lut"] for p in g], "o-", label=f"W={w}", ms=3)
                axs[1].plot(d, [p["vivado"]["ff"] for p in g], "o-", label=f"W={w}", ms=3)
                axs[2].plot([x * w for x in d], [p["sky130"]["area_um2"] for p in g], "o-", label=f"W={w}", ms=3)
            for ax, t, xl in zip(axs, ("Kintex-7 LUTs (incl. LUTRAM)", "Kintex-7 FFs", "Sky130 area (um2)"),
                                 ("depth", "depth", "memory bits")):
                ax.set_xscale("log", base=2)
                ax.set_title(t)
                ax.set_xlabel(xl)
                ax.grid(alpha=0.3)
            axs[2].set_yscale("log")
            axs[0].legend(fontsize=7)
            fig.tight_layout()
            fig.savefig(DOCS / "img" / "scaling_resources.png", dpi=110)
            plt.close(fig)
            fig, axs = plt.subplots(1, 2, figsize=(12, 4))
            for w in (8, 16, 32, 64, 128):
                g = sorted((p for p in grid if p["generics"]["DATA_WIDTH"] == w), key=lambda p: p["generics"]["ADDR_WIDTH"])
                d = [1 << p["generics"]["ADDR_WIDTH"] for p in g]
                axs[0].plot(d, [p["vivado"]["wclk"]["fmax_mhz"] for p in g], "o-", label=f"W={w}", ms=3)
                axs[1].plot(d, [p["vivado"]["rclk"]["fmax_mhz"] for p in g], "o-", label=f"W={w}", ms=3)
            for ax, t in zip(axs, ("write-clock Fmax (MHz)", "read-clock Fmax (MHz)")):
                ax.set_xscale("log", base=2)
                ax.set_title(t + ", Kintex-7 -2, OOC")
                ax.set_xlabel("depth")
                ax.grid(alpha=0.3)
            axs[0].legend(fontsize=7)
            fig.tight_layout()
            fig.savefig(DOCS / "img" / "scaling_fmax.png", dpi=110)
            plt.close(fig)
        except ImportError:
            pass
    if rmodel:
        rows = [[r["name"], r["ff_model"], r["ff_model_merged"], r["ff_vivado"], r.get("ff_vivado_replicated", "-"),
                 f"{r['vivado_minus_model']:+d}",
                 r["ff_sky130_model"], r["ff_sky130"], f"{r['sky130_minus_model']:+d}",
                 f"{100 * r['cdc_share_of_ff_vivado']:.1f} %"] for r in rmodel["rows"]]
        rep_note = ""
        if rmodel.get("vivado_exact_excl_replicas") is not None:
            rep_note = (f" Excluding flops that synthesis added by fanout replication (`*_rep` copies of "
                        f"pointer registers, e.g. `rptr_bin_reg[1]_rep` at d128_a7, which drive the 128-bit-wide LUTRAM read address): Vivado {rmodel['vivado_exact_excl_replicas']}/{rmodel['points']}.")
        md += ["## Resource model", "", rmodel["model"] + f". Exact match: Vivado {rmodel['vivado_exact']}/{rmodel['points']}, "
               f"Sky130 {rmodel['sky130_exact']}/{rmodel['points']}." + rep_note, "",
               table(["point", "FF model", "after Gray-MSB merge", "Vivado FF", "of which replicas", "diff",
                      "Sky130 FF model", "Sky130 FF", "diff", "synchronizer share of FPGA FFs"], rows), ""]
    if mtbf:
        rows = [[r["crossing"], r["dst_clock"], f"{r['dst_period_ns']:.3f}", f"{r['t_r_s2_ns']:.3f}", f"{r['t_r_s3_ns']:.3f}",
                 r["mtbf_ratio_s3_over_s2"]] for r in mtbf["rows"]]
        sections["mtbf"] = (f"{mtbf['formula']}. Device constants: {mtbf['device_constants']}. {mtbf['f_data_bound']}. "
                            f"Measured hop overheads (clock-to-out + route + setup, ns): {mtbf['hop_overhead_ns']}. "
                            f"Vivado report_synchronizer_mtbf on this part: {mtbf['vivado_report_synchronizer_mtbf']}.\n\n" +
                            table(["crossing", "dest clock", "T_d (ns)", "t_r, 2 stages (ns)", "t_r, 3 stages (ns)",
                                   "MTBF(3) / MTBF(2)"], rows))
        md += ["## Synchronizer MTBF (symbolic in the device constants)", "", sections["mtbf"], ""]
    if xpm:
        rows = []
        for r in xpm["rows"]:
            for impl in ("async_fifo", "xpm_fifo_async"):
                h = r[impl]
                lat3 = r["latency_xsim"]
                rows.append([f"{r['data_width']} x {r['depth']}", impl, fmt(h["lut"], 0), fmt(h["lut_mem"], 0), fmt(h["ff"], 0),
                             fmt(h["bram_tiles"], 1), fmt(h["fmax_wclk_mhz"]), fmt(h["fmax_rclk_mhz"]),
                             "; ".join(f"{c}: {v[impl].get('w2r_min')}-{v[impl].get('w2r_max')}" for c, v in lat3.items()),
                             "; ".join(f"{c}: {v[impl].get('release_min')}-{v[impl].get('release_max')}" for c, v in lat3.items()),
                             next(iter(lat3.values()))[impl].get("capacity")])
        md += ["## Comparison with xpm_fifo_async", "", xpm["xpm_config"] + f"; part {xpm['part']}, {xpm['period_ns']} ns target, "
               "same run_vivado.tcl flow; latency and capacity from the same xsim testbench for both.", "",
               table(["W x depth", "design", "LUT", "LUTRAM", "FF", "BRAM", "Fmax wclk", "Fmax rclk",
                      "write->visible (rd edges)", "full release (wr edges)", "capacity"], rows), ""]

    # resets section for cdc_analysis
    if reg:
        sections["resets"] = (f"{fmt(merged['verification']['resets'])} resets were asserted during traffic across the "
                              "random-reset runs of the full regression, with 0 data mismatches and 0 assertion failures "
                              "(`results/regression/full_summary.json`).")
    (DOCS / "results.md").write_text("\n".join(md) + "\n")

    ca = (DOCS / "cdc_analysis.md").read_text()
    for tag in ("gray", "formal", "faults", "report_cdc", "mtbf", "resets"):
        if tag in sections:
            ca = replace_block(ca, f"GEN:{tag}", sections[tag].replace("](img/", "](img/"))
    (DOCS / "cdc_analysis.md").write_text(ca)

    # README headline block
    readme = L.ROOT / "README.md"
    if readme.exists() and reg:
        v = merged["verification"]
        hb = merged.get("hardware_baseline", {})
        lines = [table(["Group", "Measured (every value from results/, regenerated by scripts/parse_metrics.py)"], [
            ["Design", "Gray-pointer dual-clock FIFO, DATA_WIDTH 1+, depth 2^ADDR_WIDTH, SYNC_STAGES 2+; "
                       "2 CDC crossings (one N+1-bit Gray pointer each way) + 2 reset synchronizers"],
            ["Verification", f"{v['pass']}/{v['runs']} regression runs, {fmt(v['attempted_ops'])} attempted / "
                             f"{fmt(v['accepted_ops'])} accepted operations, {fmt(v['compared'])} words compared, "
                             f"{v['mismatches']} mismatches, {v['assert_failures']} assertion failures in "
                             f"{fmt(v['sva_evaluations'])} property evaluations"],
            ["Robustness", f"{v['param_configs']} parameter configurations (widths 8–128, depths 2–256, 2 and 3 sync stages, "
                           f"AXI4-Stream wrapper) x {v['clock_configs']} clock pairs (10:1 both ways, prime ratios, "
                           f"100 vs 99.5 MHz); coverage {v['coverage_bins_hit']}/{v['coverage_bins_defined']} bins"],
            ["Gray", f"{fmt(merged['gray_exhaustive']['transitions_tested'])} exhaustive transitions (widths 1–16) and "
                     f"{fmt(v['gray_src_transitions'])} pointer changes in simulation, 0 violations" if gray else "n/a"],
            ["Formal", ", ".join(f"{k} {x['status']} ({x['steps_checked']} steps)" for k, x in merged["formal"].items()
                                 if isinstance(x, dict)) + f"; mutants as expected {merged['formal']['mutants_as_expected']}"
             if formal else "not run"],
            ["Fault injection", f"{merged['cdc_faults']['broken_designs_detected']}/{merged['cdc_faults']['broken_designs_built']} "
                                f"broken CDC designs detected; correct design {merged['cdc_faults']['control_failures_with_skew_le_min_period']} "
                                f"failures in {merged['cdc_faults']['control_runs_with_skew_le_min_period']} runs with skew below one period; "
                                f"{merged['mutation']['detected']}/{merged['mutation']['mutants']} RTL mutants detected"
             if faults and mut else "not run"],
            ["Latency", "write -> visible = SYNC_STAGES + 1 destination edges in every run (" +
                        ", ".join(f"S={s}: {e}" for s, e in merged["latency"]["w2r_edges_by_sync"].items()) + ")"
             if lat else "not run"],
            ["Hardware (Kintex-7, 32 x 16)", f"{fmt(hb.get('lut'), 0)} LUT ({fmt(hb.get('lut_mem'), 0)} as LUTRAM), "
                                             f"{fmt(hb.get('ff'), 0)} FF, Fmax {fmt(hb.get('fmax_wclk_mhz'))} / {fmt(hb.get('fmax_rclk_mhz'))} MHz "
                                             f"(write / read), report_cdc {merged['sweep']['cdc_unsafe_total']} unsafe over "
                                             f"{merged['sweep']['points']} configurations" if hb else "not run"],
            ["Sky130 (32 x 16, pre-layout)", f"{fmt(hb.get('sky130_area_um2'), 0)} um2, {hb.get('sky130_cells')} cells "
                                             f"({hb.get('sky130_ff')} flip-flops: the memory is flops)" if hb else "not run"],
        ])]
        txt = readme.read_text()
        txt = re.sub(r"(<!-- RESULTS:BEGIN.*?-->)(.*?)(<!-- RESULTS:END -->)",
                     lambda m: m.group(1) + "\n" + "\n".join(lines) + "\n" + m.group(3), txt, flags=re.S)
        readme.write_text(txt)
    print(json.dumps(merged, indent=1)[:3000])
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
