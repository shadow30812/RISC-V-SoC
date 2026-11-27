#!/usr/bin/env python3
"""verilator -Wall on the kf_accel RTL at every parameter set the regression uses.

    python3 scripts/lint.py        -> results/lint.json

kf_core.sv carries its own waivers (UNUSEDSIGNAL for field-by-field decoding, PINCONNECTEMPTY for the
divider's unused busy), each explained where it is. DECLFILENAME is off because kf_arith.sv holds
three modules. Any other warning fails.
"""

import json
import pathlib
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parents[1]
TARGETS = ([(f"kf_core@L{l}", "kf_core", ["rtl/kf_arith.sv", "rtl/kf_core.sv"], [f"-GLANES={l}", "-GDEPTH=256"])
            for l in (1, 2, 4, 8)]
           + [("kf_top@L4", "kf_top", ["../fft_amba/rtl/axi_lite_slave.sv", "rtl/kf_arith.sv", "rtl/kf_core.sv",
                                       "rtl/kf_top.sv"], [])]
           + [(f"{m}@W{w}", m, ["rtl/kf_arith.sv"], [f"-GW={w}"])
              for m in ("kf_writeback", "kf_recip") for w in (16, 18, 25, 32)])


def main():
    res, bad = [], 0
    for name, top, files, params in TARGETS:
        r = subprocess.run(["verilator", "--lint-only", "-Wall", "-Wno-DECLFILENAME", "--top-module", top, *params, *files],
                           cwd=ROOT, capture_output=True, text=True)
        warn = [l for l in r.stderr.splitlines() if l.startswith("%Warning") or l.startswith("%Error")]
        warn = [l for l in warn if not l.startswith("%Error: Exiting due to")]
        bad += bool(warn) or r.returncode != 0
        res.append({"target": name, "warnings": warn, "clean": not warn and r.returncode == 0})
        print(f"{'clean' if res[-1]['clean'] else 'WARN '}  {name}")
        for w in warn[:5]:
            print("   ", w[:160])
    (ROOT / "results" / "lint.json").write_text(json.dumps({"schema": "kf-lint-v1", "targets": res}, indent=1) + "\n")
    print(f"lint: {len(res) - bad}/{len(res)} clean")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
