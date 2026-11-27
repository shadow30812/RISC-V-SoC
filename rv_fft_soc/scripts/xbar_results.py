#!/usr/bin/env python3
"""Write the generated results section of docs/xbar.md (nothing typed by hand).

    python3 scripts/xbar_results.py [--check]

Reads results/uvm_xbar_summary.json, the per-run records in results/xbar/uvm/ and
results/mutation_xbar_mut.json (all written by scripts/run_xbar.py), replaces the text between
<!-- xbar:begin --> and <!-- xbar:end --> in docs/xbar.md, and writes results/xbar/summary.json with the
same totals. --check exits 1 if the document is out of date.
"""

import argparse
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
RES = ROOT / "results"
DOC = ROOT / "docs" / "xbar.md"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--check", action="store_true")
    a = ap.parse_args()
    summ = json.loads((RES / "uvm_xbar_summary.json").read_text())
    recs = [json.loads((RES / "xbar" / "uvm" / f"{r}.json").read_text()) for r in summ["records"]]
    out = {"runs": len(recs), "passed": sum(r["result"] == "PASS" for r in recs), "wall_s": summ["wall_s"],
           "xbar": {"runs": 0, "bursts": 0, "decerr": 0, "routes": [0, 0, 0, 0]},
           "bridge": {"runs": 0, "accesses": 0, "slverr": 0, "decerr": 0}}
    for r in recs:
        ex = r.get("extra") or {}
        if "XBARSTATS" in ex:
            x = ex["XBARSTATS"]
            out["xbar"]["runs"] += 1
            out["xbar"]["bursts"] += x["matched"] + x["decerr"]
            out["xbar"]["decerr"] += x["decerr"]
            for i, k in enumerate(("m0_s0", "m0_s1", "m1_s0", "m1_s1")):
                out["xbar"]["routes"][i] += x[k]
        if "BRIDGESTATS" in ex:
            b = ex["BRIDGESTATS"]
            out["bridge"]["runs"] += 1
            out["bridge"]["accesses"] += b["matched"]
            out["bridge"]["slverr"] += b["slverr"]
            out["bridge"]["decerr"] += b["decerr"]
    mf = RES / "mutation_xbar_mut.json"
    mut = json.loads(mf.read_text()) if mf.exists() else {}
    out["mutants"] = len(mut)
    out["killed"] = sum(1 for v in mut.values() if v.get("killed"))
    cov = RES / "xbar" / "coverage.json"
    if cov.exists():
        c = json.loads(cov.read_text())
        out["cov_hit"] = sum(g["hit"] for g in c["groups"].values())
        out["cov_defined"] = sum(g["defined"] for g in c["groups"].values())

    x, b = out["xbar"], out["bridge"]
    build = (f"{summ['build_s']} s of it building" if summ.get("build_s") else "builds reused from an earlier run")
    lines = [f"Regression (`--suite xbar`): **{out['passed']} of {out['runs']} runs pass**, {summ['wall_s']} s wall "
             f"({build}, 4 simulations at a time).", "",
             "| Bench | Runs | Checked | Error responses checked |", "| --- | --- | --- | --- |",
             f"| crossbar | {x['runs']} | {x['bursts']} bursts (m0→s0 {x['routes'][0]}, m0→s1 {x['routes'][1]}, "
             f"m1→s0 {x['routes'][2]}, m1→s1 {x['routes'][3]}) | {x['decerr']} unmapped (DECERR) |",
             f"| bridge | {b['runs']} | {b['accesses']} AXI4-Lite accesses | {b['slverr']} SLVERR, {b['decerr']} DECERR |",
             ""]
    if mut:
        lines += [f"Mutation (`--suite xbar_mut`): **{out['killed']} of {out['mutants']} planted bugs caught.**", "",
                  "| Mutant | Runs | Runs that failed | First failing layer(s) |", "| --- | --- | --- | --- |"]
        for m, v in mut.items():
            layers = ", ".join(f"{k} ({n})" for k, n in v.get("layers", {}).items()) or "none: **survived**"
            lines.append(f"| `{m}` | {v['runs']} | {v['detected_by_runs']} | {layers} |")
    else:
        lines.append("Mutation: not run yet.")
    md = "\n".join(lines) + "\n"
    (RES / "xbar" / "summary.json").write_text(json.dumps(out, indent=1) + "\n")
    text = DOC.read_text()
    new = re.sub(r"(<!-- xbar:begin -->\n).*?(<!-- xbar:end -->)", lambda m: m.group(1) + md + m.group(2), text, flags=re.S)
    if a.check:
        sys.exit(0 if new == text else 1)
    DOC.write_text(new)
    print(md)


if __name__ == "__main__":
    main()
