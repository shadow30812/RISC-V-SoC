#!/usr/bin/env python3
"""Lint gate: verilator --lint-only -Wall on sdram_ctrl_top at both data widths (x16 and x32).

    python3 scripts/lint.py

Waivers are in rtl/lint.vlt, each with its reason. Project 2's axi_lite_slave (the CSR block's front end) is
compiled as a dependency. Runs at nice 19 on at most 12 cores (SDRAM_CPUS) in a memory-limited scope (scripts/xsimlib.py).
Result: results/lint.json; exit status 1 on any warning.
"""

import json
import re
import subprocess
import sys

import xsimlib

ROOT = xsimlib.ROOT
RTL = ["rtl/sdram_pkg.sv", "../fft_amba/rtl/axi_lite_slave.sv", "rtl/addr_map.sv", "rtl/sdram_timing.sv",
       "rtl/init_seq.sv", "rtl/refresh_ctrl.sv", "rtl/sdram_phy.sv", "rtl/sdram_backend.sv", "rtl/sdram_front.sv",
       "rtl/sdram_sched.sv", "rtl/perf_counters.sv", "rtl/sdram_csr.sv", "rtl/sdram_ctrl_top.sv"]


def main():
    rows = {}
    for dq in (16, 32):
        log = ROOT / "build" / f"lint_x{dq}.out"
        log.parent.mkdir(parents=True, exist_ok=True)
        xsimlib.run(["verilator", "--lint-only", "-Wall", "rtl/lint.vlt", "--top-module", "sdram_ctrl_top",
                     f"-GDQ_WIDTH={dq}", *RTL], ROOT, log.relative_to(ROOT))
        msgs = [ln for ln in log.read_text().splitlines() if re.match(r"%(Warning|Error)", ln)
                and "Exiting due to" not in ln]
        rows[f"x{dq}"] = {"warnings": len(msgs), "messages": msgs}
        print(f"{'clean' if not msgs else 'WARN '}  sdram_ctrl_top x{dq}" + "".join(f"\n      {m}" for m in msgs))
    ver = subprocess.run(["verilator", "--version"], capture_output=True, text=True).stdout.strip()
    s = {"tool": ver, "flags": "--lint-only -Wall rtl/lint.vlt", "targets": rows,
         "clean": all(v["warnings"] == 0 for v in rows.values())}
    (ROOT / "results" / "lint.json").write_text(json.dumps(s, indent=1) + "\n")
    print("lint clean" if s["clean"] else "lint WARNINGS")
    return 0 if s["clean"] else 1


if __name__ == "__main__":
    sys.exit(main())
