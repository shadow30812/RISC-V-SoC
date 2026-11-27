#!/usr/bin/env python3
"""Vivado report_cdc summary and the SoC CDC inventory check (Phase 10).

    python3 scripts/cdc_report_parse.py [run]

Reads fpga/out/<run>/cdc.txt, cdc_details.txt and cdc_constraint_cells.txt
(default run: the fastest run that met timing in both domains). Checks the
sign-off criteria of docs/cdc_analysis.md: 0 unsafe and 0 unknown endpoints
(after the documented CDC-1 waiver for FIFO memory reads), every crossing
carries the Max Delay Datapath Only exception, no synchronizer without
ASYNC_REG, and the pointer-crossing constraints found all 14 Gray-pointer
buses of the 7 FIFOs. Writes results/cdc.json and results/cdc.md.
"""

import json
import re
import sys

import soclib

OUT = soclib.ROOT / "fpga" / "out"


def pick_run():
    best = None
    for i in json.loads((soclib.RESULTS / "fpga.json").read_text()):
        if i["cpu"]["met"] and i["dsp"]["met"]:
            key = (i["cpu"]["target_mhz"], i["dsp"]["target_mhz"])
            if best is None or key > best[0]:
                best = (key, i["run"])
    return best[1]


def main():
    run = sys.argv[1] if len(sys.argv) > 1 else pick_run()
    d = OUT / run
    rows = []
    for ln in (d / "cdc.txt").read_text().splitlines():
        m = re.match(r"^(Critical|Warning|Info)\s+(.+?)\s{2,}(\S+)\s{2,}(.+?)\s{2,}(.+?)\s{2,}(\d+)\s+(\d+)\s+(\d+)\s+(\d+)\s+(\d+)\s*$",
                     ln)
        if m:
            rows.append({"severity": m.group(1), "source": m.group(2), "destination": m.group(3),
                         "type": m.group(4), "exception": m.group(5), "endpoints": int(m.group(6)),
                         "safe": int(m.group(7)), "unsafe": int(m.group(8)), "unknown": int(m.group(9)),
                         "no_async_reg": int(m.group(10))})
    rules = {}
    det = (d / "cdc_details.txt").read_text()
    for m in re.finditer(r"^(CDC-\d+)\s+(Critical|Warning|Info)\s+(\d+)\s+(.+?)\s*$", det, re.M):
        rules[m.group(1)] = {"severity": m.group(2), "count": int(m.group(3)), "description": m.group(4)}
    waived = {m.group(1): int(m.group(2)) for m in re.finditer(r"^(CDC-\d+)\s+(\d+)\s*$",
                                                                det.split("Waived Endpoints", 1)[1].split("Source Clock", 1)[0], re.M)} \
        if "Waived Endpoints" in det else {}
    cells = (d / "cdc_constraint_cells.txt").read_text().splitlines()
    inter = [r for r in rows if r["source"].startswith("clk_") and r["destination"].startswith("clk_")]
    s = {"run": run, "rows": rows, "rules": rules, "waived": waived, "constraint_cells": cells,
         "unsafe": sum(r["unsafe"] for r in rows), "unknown": sum(r["unknown"] for r in rows),
         "no_async_reg": sum(r["no_async_reg"] for r in rows),
         "endpoints_between_clocks": sum(r["endpoints"] for r in inter),
         "all_max_delay": all(r["exception"] == "Max Delay Datapath Only" for r in inter),
         "pointer_buses_constrained": len(cells)}
    s["signed_off"] = (s["unsafe"] == 0 and s["unknown"] == 0 and s["no_async_reg"] == 0 and s["all_max_delay"]
                       and s["pointer_buses_constrained"] == 14)
    (soclib.RESULTS / "cdc.json").write_text(json.dumps(s, indent=1) + "\n")
    md = [f"report_cdc, run {run}:", "",
          "| Source | Destination | Type | Exception | Endpoints | Safe | Unsafe | Unknown | No ASYNC_REG |",
          "| --- | --- | --- | --- | ---: | ---: | ---: | ---: | ---: |"]
    for r in rows:
        md.append(f"| {r['source']} | {r['destination']} | {r['type']} | {r['exception']} | {r['endpoints']} | "
                  f"{r['safe']} | {r['unsafe']} | {r['unknown']} | {r['no_async_reg']} |")
    md += ["", "| Rule | Severity | Count | Description |", "| --- | --- | ---: | --- |"]
    for k, v in rules.items():
        md.append(f"| {k} | {v['severity']} | {v['count']} | {v['description']} |")
    md += ["", f"Waived: {waived or 'none'} (CDC-1 on FIFO memory reads, fpga/vivado/constraints.xdc). "
           f"Pointer buses constrained: {len(cells)} of 14. Signed off: {'yes' if s['signed_off'] else 'NO'}."]
    (soclib.RESULTS / "cdc.md").write_text("\n".join(md) + "\n")
    print("\n".join(md))
    return 0 if s["signed_off"] else 1


if __name__ == "__main__":
    sys.exit(main())
