#!/usr/bin/env python3
"""Cross-check cellsim.py against fault injection in the replay (docs/spec.md 7, "faults detected in the real
netlist").

A seeded random sample of cell-pin faults (clock / reset faults excluded; scan-path faults included) on cell
instances that still exist in the routed netlist is injected one at a time into the scan replay of the first K
patterns (Icarus, Sky130 cell models, a `force` on the cell pin). For each, the replay verdict (any mismatch at a
primary output or in an unload) must equal cellsim's verdict for the same K patterns; a scan-path fault must show
up as an unload mismatch.

    python3 inject_check.py <design> <top> <scan run dir> <atpg dir> <synth netlist> --count K --sample N --seed S
            [--resets ...] [--clocks ...] [--jobs J]
Writes <scan run dir>/inject_check/inject.json.
"""
import argparse
import concurrent.futures as cf
import json
import pathlib
import random
import re
import subprocess
import sys

HERE = pathlib.Path(__file__).parent
sys.path.insert(0, str(HERE))
import cellsim  # noqa: E402
from netlist import Netlist, sky130_cells  # noqa: E402


def main():
    ap = argparse.ArgumentParser()
    for n in ("design", "top", "run", "atpg", "synth"):
        ap.add_argument(n)
    ap.add_argument("--count", type=int, default=100)
    ap.add_argument("--sample", type=int, default=40)
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--resets", default=""); ap.add_argument("--clocks", default="")
    ap.add_argument("--jobs", type=int, default=4)
    ap.add_argument("--final", default="", help="the netlist to inject into (default <run>/final.v; run_design passes final_sim.v, findings T15)")
    a = ap.parse_args()
    run = pathlib.Path(a.run)
    out = run / "inject_check"
    out.mkdir(exist_ok=True)
    test = pathlib.Path(a.atpg) / f"{a.design}.test"
    mp = pathlib.Path(a.atpg) / f"{a.design}.map.json"
    circ = cellsim.Circuit(a.synth, a.top)
    pi_v, iq_v, _, _, _, P = cellsim.read_patterns(test, mp, circ)
    K = min(P, a.count)
    M = (1 << K) - 1
    circ.load({k: v & M for k, v in pi_v.items()}, {k: v & M for k, v in iq_v.items()}, M)
    circ.prepare()
    fv = pathlib.Path(a.final) if a.final else run / "final.v"
    final = Netlist(str(fv), a.top)
    pool = [f for f in circ.faults() if f[3] != "clock / reset" and f[0] in final.cells
            and f[1] in final.cells[f[0]][1]]
    pick = random.Random(a.seed).sample(pool, min(a.sample, len(pool)))
    expect = [True if f[3] == "scan path" else circ.simulate_fault(f[0], f[1], f[2], M) for f in pick]
    # Output-pin faults: a force on the pin (the whole net, which is that fault). Input-pin faults: a force on an
    # instance's input port would force the outer net too (Icarus collapses ports), so instead the pin is rewired
    # in a copy of the netlist to (tb_scan.fault_id == k) ? <stuck value> : <net>, a true branch fault.
    text = fv.read_text()
    forced, extra = [], []
    for k, f in enumerate(pick, 1):
        inst, pin, sa = f[0], f[1], f[2]
        ct, pins = final.cells[inst]
        lib_dir = circ.lib.get(ct, {}).get("pins", {}).get(pin, {}).get("dir")
        if lib_dir is None:
            lib_dir = "output" if pin in ("X", "Y", "Q", "Q_N", "HI", "LO", "COUT", "SUM") else "input"
        if lib_dir == "output":
            forced.append(f"{inst}/{pin}/{sa}"); continue
        net = pins[pin].strip()
        esc = inst if re.match(r"^[A-Za-z_]\w*$", inst) else "\\" + inst + " "
        pat = re.compile(r"(\b%s\s+%s\s*\((?:(?!\);).)*?\.%s\()\s*%s\s*\)" % (
            re.escape(ct), re.escape(esc), pin, re.escape(net)), re.S)
        text, n = pat.subn(lambda m: m.group(1) + f"dft_fw_{k})", text, count=1)
        if n != 1:
            sys.exit(f"could not rewire {inst}.{pin}")
        # the space ends an escaped identifier (\u_dm.dmactive): without it the ';' would be part of the name
        extra.append(f" assign dft_fw_{k} = (tb_scan.fault_id == {k}) ? 1'b{sa} : {net} ;")
        forced.append("")
    i = text.rindex("endmodule")
    text = text[:i] + "\n".join(extra) + "\n" + text[i:]
    decl = "".join(f" wire dft_fw_{k};\n" for k, x in enumerate(forced, 1) if not x)
    hdr = re.search(r"\bmodule\s+%s\s*\(.*?\);\n" % re.escape(a.top), text, re.S)
    text = text[:hdr.end()] + decl + text[hdr.end():]
    (out / "final_inj.v").write_text(text)
    (out / "faults.txt").write_text("".join(f"{x if x else 'none/none/0'}\n" for x in forced))
    (out / "sample.txt").write_text("".join(f"{f[0]}/{f[1]}/{f[2]} {f[3]}\n" for f in pick))
    r = subprocess.run([sys.executable, str(HERE / "pattern2tb.py"), str(fv), a.top,
                        str(run / "chains.json"), str(test), str(mp), a.synth, str(out), "--count", str(K),
                        "--faults-file", str(out / "faults.txt"), "--resets", a.resets, "--clocks", a.clocks],
                       capture_output=True, text=True)
    if r.returncode:
        sys.exit(r.stdout + r.stderr)
    cells = sky130_cells()
    comp = subprocess.run(["iverilog", "-g2012", "-DFUNCTIONAL", "-DUNIT_DELAY=", "-o", str(out / "sim.vvp"),
                           f"{cells}/primitives.v", f"{cells}/sky130_fd_sc_hd.v", str(out / "final_inj.v"),
                           str(out / "tb_scan.sv")], capture_output=True, text=True)
    if comp.returncode:
        sys.exit(comp.stderr[-3000:])

    def sim(k):
        o = subprocess.run(["nice", "-n", "19", "vvp", "-n", "sim.vvp", f"+fault={k}"], cwd=out, capture_output=True,
                           text=True).stdout
        m = re.search(r"unload_mismatch_cycles=(\d+) po_mismatch_patterns=(\d+)", o)
        return (int(m.group(1)), int(m.group(2))) if m else None

    with cf.ThreadPoolExecutor(a.jobs) as ex:
        base, *got = ex.map(sim, range(0, len(pick) + 1))   # fault-free run in the same pool
    rows, agree = [], 0
    for f, e, g in zip(pick, expect, got):
        det = g is not None and (g[0] > 0 or g[1] > 0)
        ok = det == e and (f[3] != "scan path" or (g and g[0] > 0))
        agree += ok
        rows.append({"fault": f"{f[0]}/{f[1]} sa{f[2]}", "cell": final.cells[f[0]][0].replace("sky130_fd_sc_hd__", ""),
                     "class": f[3], "cellsim_detected": e, "replay": g, "agree": ok})
    res = {"design": a.design, "patterns": K, "fault_free": base, "sampled": len(pick), "seed": a.seed,
           "agree": agree, "cellsim_detected": sum(expect), "rows": rows}
    json.dump(res, open(out / "inject.json", "w"), indent=1)
    print(f"{a.design}: fault-free replay {base}; {len(pick)} injected faults, cellsim says {sum(expect)} detected "
          f"by the first {K} patterns; replay agrees on {agree}/{len(pick)}")
    for r_ in rows:
        if not r_["agree"]:
            print("  DISAGREE", r_)
    return 0 if agree == len(pick) and base == (0, 0) else 1


if __name__ == "__main__":
    sys.exit(main())
