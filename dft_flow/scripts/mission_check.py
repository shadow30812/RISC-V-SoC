#!/usr/bin/env python3
"""Mission mode unchanged (Project 9, spec 7): the routed scanned netlist, with scan_enable = 0 and test_mode = 0,
must behave exactly like the original synthesized netlist. Both run side by side in Icarus on the Sky130 cell
models, from the same random inputs, and every primary output is compared after every input change.

- Clocks: each clock port has its own period (10, 14, 18, ... ns), so multi-clock designs see edges that drift
  against each other. Every clock edge is on a whole nanosecond; inputs change and outputs are compared on half
  nanoseconds (x.5 ns), so nothing races a clock edge in the zero-delay simulation.
- Resets: active for the first 5 input changes, then released; afterwards each reset port is pulsed active for one
  input change with probability 1/500, so the reset paths are compared too.
- Other inputs: new random values every 3 ns; outputs compared 1 ns after each change.
- Outputs compared with !== (an X on one side and 0 / 1 on the other is a mismatch); scan-out ports are left out
  (a functional port shared as a scan-out is compared: it must behave as before).

    python3 mission_check.py <synth netlist.v> <final.v> <top> --resets rst_n=0,... --clocks clk,... [--changes N]
           [--seed S] [--out DIR] [--json out.json]
Prints MISSION changes=N outputs=K mismatches=M first_mismatch_ns=T active=A x_points=X: A = comparison points at
which the original's outputs differ from the previous point (the comparison saw activity), X = points at which any
of its outputs is X (before the first reset, or unwritten memory read out).
"""
import argparse
import json
import pathlib
import random
import re
import subprocess
import sys
import time

sys.path.insert(0, str(pathlib.Path(__file__).parent))
from netlist import Netlist, port_ref, tb_name, sky130_cells  # noqa: E402

CELLS = sky130_cells()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("synth"); ap.add_argument("final"); ap.add_argument("top")
    ap.add_argument("--resets", default="", help="port=active_level,...")
    ap.add_argument("--clocks", required=True)
    ap.add_argument("--changes", type=int, default=20000)
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--out", required=True)
    ap.add_argument("--json")
    ap.add_argument("--negative", action="store_true",
                    help="also run the bench with each test control (scan_enable*, test_mode) forced to 1: must mismatch")
    a = ap.parse_args()
    out = pathlib.Path(a.out); out.mkdir(parents=True, exist_ok=True)
    clocks = a.clocks.split(",")
    resets = dict(kv.split("=") for kv in a.resets.split(",") if kv)
    ns, nf = Netlist(a.synth, a.top), Netlist(a.final, a.top)
    ref_top = a.top + "__ref"
    # the original netlist under another module name, so both can be elaborated together
    src = pathlib.Path(a.synth).read_text()
    src, k = re.subn(rf"^(\s*module\s+){re.escape(a.top)}\b", rf"\g<1>{ref_top}", src, count=1, flags=re.M)
    if k != 1:
        sys.exit("top module not found in the synthesized netlist")
    (out / "ref.v").write_text(src)

    tie0 = [p for p in nf.inputs if p.startswith("scan_") or p == "test_mode"]
    data_in = [p for p in ns.inputs if p not in clocks and p not in resets]
    outs = [p for p in ns.outputs]                               # the original's outputs, all in the final too
    missing = [p for p in ns.inputs if p not in nf.inputs] + [p for p in outs if p not in nf.outputs]
    if missing:
        sys.exit(f"ports of the original missing in the final netlist: {missing}")

    def width(nl, p, d):
        w, lo = (nl.inputs if d == "i" else nl.outputs)[p]
        return w, lo

    T = tb_name                                               # escaped port names (findings T14)
    rnd = random.Random(a.seed)
    lines = []
    decl = []
    for p in nf.inputs:
        w, lo = width(nf, p, "i")
        decl.append(f"  reg {'' if lo is None else f'[{lo + w - 1}:{lo}] '}{T(p)};")
    for p in outs:
        w, lo = width(ns, p, "o")
        r = '' if lo is None else f'[{lo + w - 1}:{lo}] '
        decl.append(f"  wire {r}{T(p)}_ref, {T(p)}_dut;")
    extra_out = [p for p in nf.outputs if p not in ns.outputs]  # scan-outs of the final netlist
    for p in extra_out:
        w, lo = width(nf, p, "o")
        decl.append(f"  wire {'' if lo is None else f'[{lo + w - 1}:{lo}] '}{T(p)}_dut;")
    conn_ref = ", ".join([f".{port_ref(p)}({T(p)})" for p in ns.inputs] + [f".{port_ref(p)}({T(p)}_ref)" for p in outs])
    conn_dut = ", ".join([f".{port_ref(p)}({T(p)})" for p in nf.inputs] + [f".{port_ref(p)}({T(p)}_dut)" for p in outs + extra_out])
    # stimulus: one line per input change, the data inputs' and reset ports' values
    stim = data_in + list(resets)
    tot = sum(width(ns, p, "i")[0] for p in stim)
    with open(out / "stim.mem", "w") as f:
        for i in range(a.changes):
            bits = []
            for p in stim:                                  # MSB first, as {stim...} = stim[i] assigns
                w, _ = width(ns, p, "i")
                if p in resets:
                    act = int(resets[p])
                    on = i < 5 or rnd.random() < 1 / 500
                    bits.append(str(act if on else 1 - act))
                else:
                    bits.append("".join(rnd.choice("01") for _ in range(w)))
            f.write("".join(bits) + "\n")
    cmp_terms = " || ".join(f"({T(p)}_ref !== {T(p)}_dut)" for p in outs) or "1'b0"
    per = [10 + 4 * k for k in range(len(clocks))]                 # 10, 14, 18, ... ns: whole-ns half periods
    tb = f"""`timescale 1ns/1ps
// generated by dft_flow/scripts/mission_check.py
module tb_mission;
{chr(10).join(decl)}
  {ref_top} ref_i ({conn_ref});
  {a.top} dut ({conn_dut});
  reg [{tot - 1}:0] stim [0:{a.changes - 1}];
  integer i, err, first, act, xs;
  reg [{max(1, sum(width(ns, p, "o")[0] for p in outs)) - 1}:0] prev;
{chr(10).join(f"  initial begin {c} = 1'b0; forever #{per[k] // 2} {c} = !{c}; end" for k, c in enumerate(clocks))}
  initial begin
    $readmemb("stim.mem", stim);
    err = 0; first = -1; act = 0; xs = 0; prev = 0;
{"".join(f"    {T(p)} = 1'b0;{chr(10)}" for p in tie0)}    #0.5;
    for (i = 0; i < {a.changes}; i = i + 1) begin
      {{{", ".join(T(p) for p in stim)}}} = stim[i];
      #1;
      if ({cmp_terms}) begin err = err + 1; if (first < 0) first = $time; end
      if ({{{", ".join(f"{T(p)}_ref" for p in outs)}}} !== prev) act = act + 1;
      if (^{{{", ".join(f"{T(p)}_ref" for p in outs)}}} === 1'bx) xs = xs + 1;
      prev = {{{", ".join(f"{T(p)}_ref" for p in outs)}}};
      #2;
    end
    $display("MISSION changes=%0d outputs={len(outs)} mismatches=%0d first_mismatch_ns=%0d active=%0d x_points=%0d", {a.changes}, err, first, act, xs);
    $finish;
  end
endmodule
"""
    (out / "tb_mission.sv").write_text(tb)
    q = lambda x: "'" + str(pathlib.Path(x).resolve()) + "'"
    cmd = (f"iverilog -g2012 -DFUNCTIONAL -DUNIT_DELAY= -o {q(out / 'sim.vvp')} {CELLS}/primitives.v "
           f"{CELLS}/sky130_fd_sc_hd.v {q(out / 'ref.v')} {q(a.final)} {q(out / 'tb_mission.sv')} && cd {q(out)} && "
           f"nice -n 19 vvp -n sim.vvp")
    (out / "run.sh").write_text("#!/bin/bash\n" + cmd + "\n")
    t0 = time.time()
    r = subprocess.run(["bash", str(out / "run.sh")], capture_output=True, text=True)
    m = re.search(r"MISSION changes=(\d+) outputs=(\d+) mismatches=(\d+) first_mismatch_ns=(-?\d+) active=(\d+) "
                  r"x_points=(\d+)", r.stdout)
    if not m:
        sys.exit(f"no result:\n{(r.stdout + r.stderr)[-3000:]}")
    res = {"changes": int(m.group(1)), "outputs": int(m.group(2)), "mismatches": int(m.group(3)),
           "first_mismatch_ns": int(m.group(4)), "active_points": int(m.group(5)), "x_points": int(m.group(6)), "clocks": dict(zip(clocks, per)), "resets": resets,
           "tied_to_0": tie0, "seed": a.seed, "sim_s": round(time.time() - t0, 1)}
    print(m.group(0))
    if a.negative:                    # the comparison must notice a test control left on
        res["negative"] = {}
        for ctl in tie0:
            if not (ctl.startswith("scan_enable") or ctl == "test_mode"):
                continue
            tbn = (out / "tb_mission.sv").read_text().replace(f"    {ctl} = 1'b0;", f"    {ctl} = 1'b1;")
            (out / f"tb_neg_{ctl}.sv").write_text(tbn)
            cmdn = cmd.replace("tb_mission.sv", f"tb_neg_{ctl}.sv").replace("sim.vvp", f"neg_{ctl}.vvp")
            rn = subprocess.run(["bash", "-c", cmdn], capture_output=True, text=True)
            mn = re.search(r"mismatches=(\d+)", rn.stdout)
            res["negative"][f"{ctl}=1"] = int(mn.group(1)) if mn else None
            print(f"  negative control {ctl}=1: {res['negative'][f'{ctl}=1']} mismatching points")
    if a.json:
        pathlib.Path(a.json).write_text(json.dumps(res, indent=1) + "\n")
    return 1 if res["mismatches"] else 0


if __name__ == "__main__":
    sys.exit(main())
