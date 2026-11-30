#!/usr/bin/env python3
"""Write the generated part of docs/results.md from the result files (nothing typed by hand).

    python3 scripts/write_results.py [--check]

Reads the suite summaries and per-run records that scripts/run_uvm.py wrote (results/uvm_<suite>_summary.json,
results/uvm/<run>.json), results/coverage.json (scripts/coverage_report.py) and results/mutation.json, and
replaces the text between <!-- results:begin --> and <!-- results:end --> in docs/results.md. Also writes
results/summary.json with the same totals. --check exits 1 if the document
is out of date.
"""

import argparse
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
RES = ROOT / "results"
DOC = ROOT / "docs" / "results.md"
SUITES = ["checker_selftest", "ram_port", "backend", "ctrl_full", "ctrl_micron", "ctrl_soak", "ctrl_mut"]


def load_suite(name):
    f = RES / f"uvm_{name}_summary.json"
    if not f.exists():
        return None, []
    summ = json.loads(f.read_text())
    recs = [json.loads((RES / "uvm" / f"{r}.json").read_text()) for r in summ["records"]]
    return summ, recs


def totals(recs):
    t = {"runs": len(recs), "passed": sum(r["result"] == "PASS" for r in recs), "reads": 0, "writes": 0,
         "read_beats": 0, "bytes_checked": 0, "bytes_alt": 0, "timing_commands": 0, "placement_bytes": 0,
         "predictor_exact": 0, "sim_cycles": 0}
    for r in recs:
        c = r["counts"]
        t["reads"] += c.get("reads", 0) or 0
        t["writes"] += c.get("writes", 0) or 0
        t["read_beats"] += c.get("beats", 0) or 0
        t["bytes_checked"] += c.get("bytes_checked", 0) or 0
        t["bytes_alt"] += c.get("bytes_alt", 0) or 0
        t["timing_commands"] += c.get("timing_commands", 0) or 0
        t["placement_bytes"] += (r.get("placement") or {}).get("bytes", 0)
        t["predictor_exact"] += (r.get("predictor") or {}).get("exact", 0)
        t["sim_cycles"] += (r.get("counters") or {}).get("EN_CYC", 0)
    t["transactions"] = t["reads"] + t["writes"]
    return t


def fmt(n):
    return f"{n:,}"


def build():
    out, md = {}, []
    full, full_recs = load_suite("ctrl_full")
    soak, soak_recs = load_suite("ctrl_soak")
    be, be_recs = load_suite("backend")
    mut, mut_recs = load_suite("ctrl_mut")
    if full is None:
        sys.exit("results/uvm_ctrl_full_summary.json missing: run scripts/run_uvm.py --suite ctrl_full first")
    tf = totals(full_recs)
    ts = totals(soak_recs) if soak else None
    out["ctrl_full"] = tf
    out["ctrl_soak"] = ts
    out["suites"] = {}
    for name in SUITES:
        s, _ = load_suite(name)
        if s:
            out["suites"][name] = {"runs": s["runs"], "passed": s["passed"], "wall_s": s["wall_s"]}
    tools = full.get("tools", {})
    md += ["### Block regression", "",
           f"Simulator: Vivado xsim {tools.get('simulator', '?').split()[-1]}, UVM {tools.get('uvm', '?')}. "
           "A run passes only with 0 UVM errors, 0 scoreboard mismatches, order and response errors, 0 timing-checker "
           "violations, 0 SVA and RTL-assertion failures, 0 counter-predictor mismatches or bound failures, and 0 "
           "placement mismatches.", "",
           "| Suite | What | Runs | Passed | Wall time |", "| --- | --- | --- | --- | --- |"]
    what = {"checker_selftest": "the timing checker on legal and illegal command streams",
            "ram_port": "the VIP on RV32IMC_Zicsr's RAM port: 3 clean seeds, 3 planted bugs to catch",
            "backend": "Phase 4: the back end alone", "ctrl_full": "the block regression",
            "ctrl_micron": "with Micron's device model as a second timing checker",
            "ctrl_soak": "72 dense short runs for the scale target", "ctrl_mut": "the mutation campaign (13 x 12 runs)"}
    for name in SUITES:
        s = out["suites"].get(name)
        if s:
            wall = f"{s['wall_s'] / 60:.0f} min" if s["wall_s"] >= 90 else f"{s['wall_s']:.0f} s"
            md.append(f"| `{name}` | {what[name]} | {s['runs']} | {s['passed']} | {wall} |")
    md += ["", "Wall times are with at most four simulations at once, each reserving its measured peak memory "
           "(`scripts/xsimlib.py`)."]
    md += ["", "| Checked over `ctrl_full`" + (" + `ctrl_soak`" if ts else "") + " | Count |", "| --- | --- |"]
    keys = [("transactions", "AXI transactions completed and checked (reads + writes)"),
            ("read_beats", "read data beats compared"),
            ("bytes_checked", "read bytes compared against the contract's legal values"),
            ("bytes_alt", "... of which matched a legal value other than the latest (concurrent writes)"),
            ("timing_commands", "SDRAM commands checked by the timing checker"),
            ("placement_bytes", "bytes found in the device at the place the address map gives"),
            ("predictor_exact", "counter values the predictor matched exactly"),
            ("sim_cycles", "controller clock cycles simulated after initialisation")]
    both = {k: tf[k] + (ts[k] if ts else 0) for k, _ in keys}
    out["combined"] = both
    for k, label in keys:
        md.append(f"| {label} | {fmt(both[k])} |")
    md += ["", f"Plan §5 scale target: at least 1,000,000 transactions and 10,000,000 data beats compared. "
           f"Reached: {fmt(both['transactions'])} transactions "
           f"({'met' if both['transactions'] >= 1_000_000 else 'NOT met'}) and {fmt(both['read_beats'])} read beats "
           f"({'met' if both['read_beats'] >= 10_000_000 else 'NOT met'}).", ""]
    # Micron's model
    mic, mic_recs = load_suite("ctrl_micron")
    if mic:
        dev_err = sum((r["counts"].get("device_model_errors") or 0) for r in mic_recs)
        setup_hold = sum((r["counts"].get("device_setup_hold") or 0) for r in mic_recs)
        tm = totals(mic_recs)
        out["micron"] = {"runs": mic["runs"], "passed": mic["passed"], "device_model_errors": dev_err,
                         "device_setup_hold": setup_hold,
                         "timing_commands": tm["timing_commands"], "transactions": tm["transactions"],
                         "reruns": mic.get("reruns", [])}
        md += ["### Against Micron's device model", "",
               f"`ctrl_micron`: {mic['passed']} of {mic['runs']} runs pass with Micron's MT48LC16M16A2 Verilog model as "
               f"the device (both widths, -6A and -7E), {fmt(tm['transactions'])} AXI transactions and "
               f"{fmt(tm['timing_commands'])} SDRAM commands; the model reported {dev_err} timing violations and "
               f"{setup_hold} setup or hold warnings (the device clock is delayed 6.5 ns to stand in for the board, "
               "postmortem T18). The model checks timing independently of this project's checker, which runs "
               "alongside it."
               + (f" {len(mic['reruns'])} runs were rerun after the simulator's licence check failed at start-up "
                  "(the simulation never began; `licence_retries` in each record)." if mic.get("reruns") else ""), ""]
    # latency
    sm = [r for r in full_recs if r["test"] == "ctrl_smoke_test"]
    if sm:
        md += ["### Read latency on an idle open row (smoke test)", "",
               "| Width | Fastest read, AR handshake to first R beat (cycles) |", "| --- | --- |"]
        for r in sm:
            md.append(f"| {r['bench']} | {(r.get('smoke') or {}).get('min_read_latency', '?')} |")
        md.append("")
    # mutation
    mf = RES / "mutation.json"
    if mf.exists():
        m = json.loads(mf.read_text())
        out["mutation"] = {k: {"killed": v["killed"], "layers": v["layers"]} for k, v in m.items()}
        md += ["### Mutation campaign", "",
               f"{sum(v['killed'] for v in m.values())} of {len(m)} planted bugs killed. Each mutant is built and run "
               "against the same fixed set of runs (`scripts/run_uvm.py`, suite `ctrl_mut`); a mutant is killed when "
               "a run fails, and the table names the layer whose failure came first in each failing run.", "",
               "| Mutant | Killed | Runs that failed | First failing layer (runs) |", "| --- | --- | --- | --- |"]
        for k, v in m.items():
            layers = ", ".join(f"{l} ({n})" for l, n in v["layers"].items()) or "none"
            md.append(f"| `{k}` | {'yes' if v['killed'] else '**no**'} | {v['detected_by_runs']} of {v['runs']} | {layers} |")
        md.append("")
    cf = RES / "coverage.json"
    if cf.exists():
        c = json.loads(cf.read_text())
        d = sum(g["defined"] for g in c["groups"].values())
        h = sum(g["hit"] for g in c["groups"].values())
        out["coverage"] = {"runs": c["runs"], "defined": d, "hit": h}
        md += ["### Functional coverage", "",
               f"{h} of {d} defined bins hit over {c['runs']} runs ({100.0 * h / max(d, 1):.1f} %); "
               "per group, holes and exclusions in `docs/coverage.md`.", ""]
    return "\n".join(md), out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--check", action="store_true")
    a = ap.parse_args()
    md, out = build()
    text = DOC.read_text()
    new = re.sub(r"(<!-- results:begin -->\n).*?(<!-- results:end -->)", lambda m: m.group(1) + md + "\n" + m.group(2),
                 text, flags=re.S)
    if a.check:
        sys.exit(0 if new == text else 1)
    DOC.write_text(new)
    (RES / "summary.json").write_text(json.dumps(out, indent=1) + "\n")
    print(md)


if __name__ == "__main__":
    main()
