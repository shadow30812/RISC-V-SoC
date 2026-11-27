#!/usr/bin/env python3
"""Yosys synthesizability check of soc_top (the shared CI convention).

    python3 scripts/yosys_synth.py

yosys-slang elaborates the whole SoC (every upstream file unchanged) and runs
`synth -flatten` with small parameters (RAM_ADDR_WIDTH 6, LOG2_N 6) to keep the
generic memory mapping fast. It proves the RTL elaborates and synthesizes
without errors; it is NOT a resource estimate: with an empty instruction RAM
much of the CPU folds to constants. Resource and timing figures come from
Vivado (fpga/vivado/run_vivado.tcl). Writes results/yosys.json.
"""

import json
import re
import subprocess
import sys

import soclib


def main():
    sv = soclib.AFIFO_RTL + soclib.FFT_RTL + soclib.SOC_RTL
    v = soclib.RV32I_CORE + soclib.SPI_MASTER
    log = soclib.BUILD / "yosys.log"
    soclib.BUILD.mkdir(parents=True, exist_ok=True)
    script = (f"read_slang {' '.join(sv + v)} --top soc_top --unroll-limit=100000 -G RAM_ADDR_WIDTH=6 "
              f"-G LOG2_N=6; synth -top soc_top -flatten; stat")
    r = subprocess.run(["yosys", "-q", "-m", "slang", "-p", script, "-l", str(log)], cwd=soclib.ROOT,
                       capture_output=True, text=True, timeout=3600)
    txt = log.read_text() if log.exists() else r.stdout + r.stderr
    m = re.search(r"Build succeeded: (\d+) errors, (\d+) warnings", txt)
    ver = subprocess.run(["yosys", "-V"], capture_output=True, text=True).stdout.strip()
    res = {"tool": ver, "returncode": r.returncode, "elaboration": m.group(0) if m else None,
           "ok": r.returncode == 0, "params": {"RAM_ADDR_WIDTH": 6, "LOG2_N": 6}}
    (soclib.RESULTS / "yosys.json").write_text(json.dumps(res, indent=1) + "\n")
    print(f"yosys synth: {'OK' if res['ok'] else 'FAILED'} ({res['elaboration']})")
    return 0 if res["ok"] else 1


if __name__ == "__main__":
    sys.exit(main())
