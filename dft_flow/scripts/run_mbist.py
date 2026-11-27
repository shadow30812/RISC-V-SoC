#!/usr/bin/env python3
"""MBIST results (Project 9, docs/spec.md 6.2): the detection matrix, a mutation check of the controller, and
the Sky130 cost per memory geometry.

  1 matrix    builds mbist/tb/tb_mbist.sv with Verilator and runs it: for MATS+, March C- and March B, every
              fault subtype injected 50 times at seeded random positions (sram_fault_model.sv)
  2 mutation  each mutant of mbist_ctrl.sv must change the matrix (or fail a fault-free run)
  3 cost      the Sky130 area of the controller per geometry (runs/mbist/<memory>/stat.txt, synth_mbist.tcl)
Writes runs/mbist/mbist.json.

    python3 run_mbist.py [--skip-mutation]
"""
import argparse
import json
import pathlib
import re
import shutil
import subprocess
import sys

DFT = pathlib.Path(__file__).resolve().parent.parent
OUT = DFT / "runs" / "mbist"
SRC = ["mbist/march_pkg.sv", "mbist/mbist_ctrl.sv", "mbist/sram_fault_model.sv", "mbist/tb/tb_mbist.sv"]
ALG = {0: "MATS+", 1: "March C-", 2: "March B"}
# expected (van de Goor): which classes each algorithm detects fully. March B's list includes SOF (its first
# element reads 0, writes 1 and reads 1 on each cell, which a cell returning the previous read fails); the first
# version of this table left SOF out by mistake (docs/findings.md T6). CFst is not in March B's textbook list:
# a measured full detection is a property of this fault model (state coupling applied after writes), reported.
EXPECT = {"MATS+": {"SAF", "AF"}, "March C-": {"SAF", "TF", "AF", "CFin", "CFid", "CFst"},
          "March B": {"SAF", "TF", "AF", "CFin", "CFid", "SOF"}}
MUTANTS = {
    "order_always_up": ("assign cur = tbl.el[el];", "assign cur = '{down: 1'b0, nops: tbl.el[el].nops, ops: tbl.el[el].ops};",
                        "every element runs upward"),
    "read_not_compared": ("cmp_v <= run && !op[1];", "cmp_v <= run && !op[1] && opi != 3'd0;",
                          "the first read of each element is not compared"),
    "checkerboard_not_inverted": ("return chk ? (CHK ^ {DW{a[0]}}) : '0;", "return chk ? CHK : '0;",
                                  "the checkerboard background is the same on every address"),
    "expect_ignores_value": ("cmp_exp <= bgw(chk_bg, addr) ^ {DW{op[0]}};", "cmp_exp <= bgw(chk_bg, addr);",
                             "a read expects the background whatever the operation says"),
}


def build_run(srcdir, tag):
    mdir = f"build/mbist/{tag}"
    files = [str((srcdir / pathlib.Path(f).name) if srcdir else f) for f in SRC]
    files = [str(pathlib.Path(f).relative_to(DFT)) if pathlib.Path(f).is_absolute() else f for f in files]
    r = subprocess.run(["verilator", "--binary", "--timing", "--timescale", "1ns/1ps", "-Wno-fatal", "-Wno-lint",
                        "-Wno-style", "--top-module", "tb_mbist", "--Mdir", mdir, "-o", "tb_mbist", "-j", "4",
                        "-MAKEFLAGS", "CURDIR=obj", *files], cwd=DFT, capture_output=True, text=True)
    if r.returncode:
        sys.exit(f"build {tag} failed:\n{r.stdout[-2000:]}{r.stderr[-2000:]}")
    out = subprocess.run(["nice", "-n", "19", f"{mdir}/tb_mbist"], cwd=DFT, capture_output=True, text=True).stdout
    return out


def parse(out):
    rows, clean = [], {}
    for m in re.finditer(r"^MBIST alg=(\d) class=(\w+) sub=(\w+) injected=(\d+) detected=(\d+) addr_ok=(\d+) cycles=(\d+)",
                         out, re.M):
        rows.append({"alg": ALG[int(m.group(1))], "class": m.group(2), "sub": m.group(3), "injected": int(m.group(4)),
                     "detected": int(m.group(5)), "addr_ok": int(m.group(6)), "cycles": int(m.group(7))})
    for m in re.finditer(r"^MBIST_CLEAN(2?) alg=(\d) fail=(\d) cycles=(\d+)", out, re.M):
        clean[f"{ALG[int(m.group(2))]}{' (2 backgrounds)' if m.group(1) else ''}"] = {"fail": int(m.group(3)),
                                                                                       "cycles": int(m.group(4))}
    for m in re.finditer(r"^MBIST_SEQ alg=(\d) bg=(\d) ops=(\d+) expected=(\d+) mismatches=(\d+)", out, re.M):
        bg = {1: "solid", 2: "checkerboard", 3: "both"}[int(m.group(2))]
        clean[f"{ALG[int(m.group(1))]} port sequence, {bg}"] = {"fail": int(int(m.group(5)) > 0),
                                                                 "ops": int(m.group(3)), "mismatches": int(m.group(5))}
    return rows, clean


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--skip-mutation", action="store_true")
    a = ap.parse_args()
    OUT.mkdir(parents=True, exist_ok=True)
    out = build_run(None, "ref")
    (OUT / "matrix.log").write_text(out)
    rows, clean = parse(out)
    classes = []
    for r in rows:
        if r["class"] not in classes:
            classes.append(r["class"])
    matrix = {}
    for alg in ALG.values():
        matrix[alg] = {}
        for c in classes:
            rr = [r for r in rows if r["alg"] == alg and r["class"] == c]
            matrix[alg][c] = {"injected": sum(r["injected"] for r in rr), "detected": sum(r["detected"] for r in rr),
                              "addr_ok": sum(r["addr_ok"] for r in rr),
                              "missed_subtypes": [r["sub"] for r in rr if r["detected"] < r["injected"]]}
    diffs = []
    for alg, exp in EXPECT.items():
        for c, v in matrix[alg].items():
            full = v["detected"] == v["injected"]
            if (c in exp) != full:
                diffs.append(f"{alg} {c}: expected {'full' if c in exp else 'partial / none'}, measured "
                             f"{v['detected']}/{v['injected']}")
    if any(v["fail"] for v in clean.values()):
        sys.exit(f"a fault-free run failed: {clean}")
    res = {"memory_model": "64 words x 8 bits, one fault per run, solid background", "rows": rows,
           "clean": clean, "matrix": matrix, "differences_from_textbook": diffs}
    print("fault-free runs:", clean)
    for alg in ALG.values():
        print(f"{alg:9s} " + "  ".join(f"{c} {v['detected']}/{v['injected']}" for c, v in matrix[alg].items()))
    print("differences from the textbook expectation:", diffs or "none")
    if not a.skip_mutation:
        mres = {}
        for name, (old, new, what) in MUTANTS.items():
            d = DFT / "build" / "mbist" / f"src_{name}"
            if d.exists():
                shutil.rmtree(d)
            d.mkdir(parents=True)
            for f in SRC:
                shutil.copy(DFT / f, d / pathlib.Path(f).name)
            t = (d / "mbist_ctrl.sv").read_text()
            if t.count(old) != 1:
                sys.exit(f"mutant {name}: text not found once")
            (d / "mbist_ctrl.sv").write_text(t.replace(old, new))
            mo = build_run(d, f"mut_{name}")
            mr, mc = parse(mo)
            changed = [f"{x['alg']} {x['class']} {x['sub']}: {y['detected']} -> {x['detected']}"
                       for x, y in zip(mr, rows) if x["detected"] != y["detected"]]
            clean_fail = [k for k, v in mc.items() if v["fail"]]
            det = bool(changed or clean_fail or len(mr) != len(rows))
            mres[name] = {"breaks": what, "detected": det, "clean_runs_failing": clean_fail,
                          "matrix_entries_changed": len(changed), "examples": changed[:4]}
            print(f"{'DETECTED' if det else 'MISSED  '} {name:28s} clean fails {clean_fail}, {len(changed)} entries changed")
        res["mutation"] = mres
    cost = {}
    for g in sorted(OUT.glob("*/stat.txt")):
        t = g.read_text()
        area = float(re.search(r"Chip area for module '\\mbist_ctrl': ([\d.]+)", t).group(1))
        cells = int(re.search(r"^\s+(\d+)\s+[\d.E+]+\s+cells$", t, re.M).group(1))
        cost[g.parent.name] = {"area_um2": round(area, 1), "cells": cells}
    res["cost"] = cost
    (OUT / "mbist.json").write_text(json.dumps(res, indent=1) + "\n")


if __name__ == "__main__":
    main()
