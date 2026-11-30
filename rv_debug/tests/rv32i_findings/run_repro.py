#!/usr/bin/env python3
"""Runs bp_misaligned_wrong_path.s on RV32I tb_core (zicsr: precise traps, no C) in lockstep with the ISS.

    python3 run_repro.py [--rtl-dir DIR]     (default: RV32IMC_Zicsr/src, the v2.2 sources)

Prints the AUIPC result (x6) and the lockstep verdict; results/rv32i_findings/<tag>.json.
"""
import argparse
import json
import pathlib
import subprocess
import sys

HERE = pathlib.Path(__file__).resolve().parent
RV = HERE.parents[2] / "RV32IMC_Zicsr"
sys.path.insert(0, str(RV / "tests"))
import lockstep  # noqa: E402
import run_tests as rt  # noqa: E402

ap = argparse.ArgumentParser()
ap.add_argument("--rtl-dir", default=None)
ap.add_argument("--tag", default="v22")
a = ap.parse_args()
bdir = HERE.parents[1] / "build" / "rv32i_findings" / a.tag
out = HERE.parents[1] / "results" / "rv32i_findings" / a.tag
bdir.mkdir(parents=True, exist_ok=True)
out.mkdir(parents=True, exist_ok=True)
src, hexf = HERE / "bp_misaligned_wrong_path.s", bdir / "bp_misaligned_wrong_path.hex"
r = subprocess.run([sys.executable, str(RV / "asm.py"), str(src), str(hexf)], capture_output=True, text=True)
if r.returncode:
    sys.exit(r.stdout + r.stderr)
vvp = rt.compile_tb(rt.DEFAULT_RAM_AW, rtl_dir=a.rtl_dir, tag=f"_finding_{a.tag}", config="zicsr")
rows = lockstep.run_image(vvp, "bp_misaligned_wrong_path", hexf, None, rt.DEFAULT_RAM_AW, out, bdir,
                          modes=("wait0",), config="zicsr")
d = rows[0]
print(json.dumps({k: d.get(k) for k in ("result", "first_failure")}, indent=1))
print("trace mismatches", d["counts"].get("trace_mismatches"), "instret", d["counts"].get("instret"),
      "iss_instret", d["counts"].get("iss_instret"))
