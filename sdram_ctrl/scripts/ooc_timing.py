#!/usr/bin/env python3
"""Out-of-context timing of sdram_ctrl_top at 125 MHz (8 ns), x16 and x32 (bug_postmortem.md #8).

    python3 scripts/ooc_timing.py            # both widths, one after the other (about 10 minutes each)
    python3 scripts/ooc_timing.py --parse    # only re-read build/ooc/x*/

The controller alone, implemented (synthesis, placement, routing) on the SoC's part, xc7k325tffg900-2, with
only its clock constrained: whether its own logic fits one 8 ns cycle, separately from the SoC around it and
from the SDRAM pins (both are rv_fft_soc's fpga/ flow). Writes build/ooc/x<DQ>/ (Vivado's reports) and
results/ooc_timing.json; the earlier, failing versions' reports are kept in results/timing_history/.
"""

import json
import os
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
TMP = ROOT.parent
VIVADO = os.environ.get("VIVADO", os.path.expanduser("~/Vivado/2026.1/Vivado/bin/vivado"))


def run(dq):
    out = ROOT / "build" / "ooc" / f"x{dq}"
    out.mkdir(parents=True, exist_ok=True)
    (out / "wns.txt").unlink(missing_ok=True)
    with open(out / "vivado.log", "w") as log:
        subprocess.run(["nice", "-n", "19", VIVADO, "-mode", "batch", "-nojournal", "-nolog", "-source",
                        str(ROOT / "scripts" / "ooc_timing.tcl"), "-tclargs", str(TMP), str(out), str(dq)],
                       cwd=out, stdout=log, stderr=subprocess.STDOUT, check=False)


def parse(dq):
    out = ROOT / "build" / "ooc" / f"x{dq}"
    w = dict(ln.split(" ", 1) for ln in (out / "wns.txt").read_text().splitlines())
    # utilization by block: Instance | Module | Total LUTs | Logic LUTs | LUTRAMs | SRLs | FFs | RAMB36 | RAMB18 | DSP
    util = {}
    for ln in (out / "util.txt").read_text().splitlines():
        c = [x.strip() for x in ln.strip().strip("|").split("|")]
        if len(c) == 10 and c[2].isdigit() and not c[0].startswith("("):
            util[c[0]] = {"lut": int(c[2]), "ff": int(c[6]), "ramb36": int(c[7]), "ramb18": int(c[8])}
    return {"wns_ns": float(w["wns"]), "whs_ns": float(w["whs"]), "levels": int(w["levels"]), "from": w["from"],
            "to": w["to"], "met": float(w["wns"]) >= 0 and float(w["whs"]) >= 0,
            "fmax_mhz": round(1000 / (8.0 - float(w["wns"])), 1),
            "util": util}


def main():
    if "--parse" not in sys.argv:
        for dq in (16, 32):
            run(dq)
    res = {"part": "xc7k325tffg900-2", "period_ns": 8.0, "runs": {f"x{dq}": parse(dq) for dq in (16, 32)}}
    (ROOT / "results" / "ooc_timing.json").write_text(json.dumps(res, indent=1) + "\n")
    for k, v in res["runs"].items():
        print(f"{k}: WNS {v['wns_ns']:+.3f} ns, WHS {v['whs_ns']:+.3f} ns, {v['levels']} levels, Fmax {v['fmax_mhz']} MHz, "
              f"{'met' if v['met'] else 'NOT met'} ({v['from']} -> {v['to']})")
    sys.exit(0 if all(v["met"] for v in res["runs"].values()) else 1)


if __name__ == "__main__":
    main()
