#!/usr/bin/env python3
"""Benchmark against the Xilinx FFT LogiCORE (xfft v9.1), Phase 10.

Implements xfft in pipelined-streaming mode at N = 256 (16-bit input and
phase factors, convergent rounding, natural order; unscaled and scaled
variants) with the same out-of-context flow, part and target period as
fft_top (synth/run_vivado.tcl), and tabulates LUT/FF/BRAM/DSP, Fmax and
power next to fft_top's results/synthesis.json point "n256".

Latency of the vendor core is not measured here (it needs a mixed-language
simulation of the IP's VHDL model); it is therefore not compared.
Outputs results/vendor_compare.json.
"""
from __future__ import annotations

import json
import pathlib
import subprocess
import sys

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from resource_scaling import parse_vivado  # noqa: E402

ROOT = pathlib.Path(__file__).resolve().parents[1]


def main() -> int:
    period = float(sys.argv[1]) if len(sys.argv) > 1 else 3.0
    res = {"period_ns": period, "vendor": {}}
    for scaling in ("unscaled", "scaled"):
        out = ROOT / "synth" / "out" / f"xfft_n256_{scaling}"
        if not (out / "summary.txt").exists():
            out.mkdir(parents=True, exist_ok=True)
            r = subprocess.run(["vivado", "-mode", "batch", "-nojournal", "-log",
                                str((out / "vivado.log").relative_to(ROOT)), "-source",
                                "synth/vendor_fft.tcl", "-tclargs", str(out.relative_to(ROOT)),
                                str(period), "256", scaling], cwd=ROOT, capture_output=True, text=True)
            if r.returncode != 0:
                res["vendor"][scaling] = {"error": "vivado failed; see " + str(out / "vivado.log")}
                continue
        v = parse_vivado(out)
        v.pop("scaler_lut", None); v.pop("scaler_ff", None)
        res["vendor"][scaling] = v
    syn = json.loads((ROOT / "results" / "synthesis.json").read_text())
    ours = next(p for p in syn["points"] if p["name"] == "n256")
    res["fft_top"] = ours["vivado"]
    (ROOT / "results" / "vendor_compare.json").write_text(json.dumps(res, indent=1) + "\n")
    print(json.dumps(res, indent=1))
    return 0


if __name__ == "__main__":
    sys.exit(main())
