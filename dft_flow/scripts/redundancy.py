#!/usr/bin/env python3
"""Prove cell-pin faults redundant with a SAT miter (Project 9; docs/spec.md 5.2).

For each fault, the capture model (flip-flop Q values and primary inputs free; primary outputs and every
flip-flop's captured value observed) is written as combinational Verilog twice from the liberty functions:
fault-free, and with the fault (an output pin stuck: the net; an input pin stuck: that pin only). Yosys `sat`
then asks whether any input makes an observed value differ. UNSAT = no pattern can ever detect the fault, so it
is redundant; SAT = testable (the patterns missed it), and the witness is reported.

Only the fault's fanout cone and that cone's fan-in are written, so each check stays small.

    python3 redundancy.py <netlist.v> <top> <cellsim json with undetected_list> [--json out.json] [--max N]
"""
import argparse
import json
import os
import pathlib
import re
import subprocess
import sys
import tempfile

sys.path.insert(0, str(pathlib.Path(__file__).parent))
import cellsim  # noqa: E402

OSS = pathlib.Path.home() / "eda" / "oss-cad-suite" / "bin"


def vexpr(src):
    """cellsim's compiled Python expression -> a 1-bit Verilog expression."""
    s = src.replace("(M ^ ", "(1'b1 ^ ")
    s = re.sub(r"\bM\b", "1'b1", s)
    s = re.sub(r"(?<![\w'])0(?![\w'])", "1'b0", s)
    return s


def build(circ, inst, pin, sa):
    rec = circ._by[inst]
    # fanout cone of the fault site (cells whose value can change), then the fan-in of that cone
    if pin in rec["outs"]:
        start = [rec["outs"][pin]]; site_cells = []
    else:
        start = []; site_cells = [rec]
    cone, nets, front = set(), set(start), list(start)
    for c in site_cells:
        if "rank" in c:
            cone.add(id(c)); nets |= set(c["outs"].values()); front += list(c["outs"].values())
    obs_flops = [rec] if ("q" in rec and pin not in rec["outs"]) else []
    while front:
        n = front.pop()
        for (c, p) in circ.loads.get(n, []):
            if "rank" in c:
                if id(c) not in cone:
                    cone.add(id(c)); nets |= set(c["outs"].values()); front += list(c["outs"].values())
            elif c not in obs_flops:
                obs_flops.append(c)
    cone_cells = [c for c in circ.order if id(c) in cone]
    obs_pos = [p for p in circ.pos if p in nets or p in start]
    need = set()
    for c in cone_cells:
        need |= set(c["ins"].values())
    for f in obs_flops:
        need |= set(f["ins"].values())
    support, front = set(), list(need)
    while front:                                              # fan-in of the cone (good values only)
        n = front.pop()
        if n in support:
            continue
        support.add(n)
        if n in circ.drv:
            c, _ = circ.drv[n]
            if "rank" in c:
                front += list(c["ins"].values())
    sup_cells = [c for c in circ.order if any(n in support for n in c["outs"].values()) and id(c) not in cone]
    ident = {}
    wid = lambda n, tag="": ident.setdefault((n, tag), f"w{len(ident)}")
    lines, ins = [], []
    srcs = set(circ.pis) | {n for f in circ.flops for n in f["outs"].values()}

    def good(n):
        if n == "1'b0" or n == "1'b1":
            return n
        return wid(n)

    def bad(n):
        if n == "1'b0" or n == "1'b1":
            return n
        return wid(n, "f") if n in nets else wid(n)

    fl_out = {n: (f, p) for f in circ.flops for p, n in f["outs"].items()}
    iq = lambda f: wid(f"{f['inst']}.IQ")
    for n in sorted(support | set(start)):
        if n in fl_out:                                     # Q = IQ, Q_N = !IQ: one state variable per flop
            f, p = fl_out[n]
            if iq(f) not in ins:
                ins.append(iq(f))
            inv = f["q"][p].strip() != circ.lib[f["type"]]["ff"]["iq"]
            lines.append(f"  assign {wid(n)} = {'~' if inv else ''}{iq(f)};")
        elif n in srcs:
            ins.append(wid(n))
    def emit(c, ref, tag):
        for p, n in c["outs"].items():
            f, args = circ.fn[(c["type"], p)]
            src = vexpr(_SRC[(c["type"], p)])
            for a in args:
                v = c["ins"].get(a, "1'b0")
                val = f"1'b{sa}" if (tag == "f" and c is rec and a == pin) else ref(v)
                src = re.sub(r"\bv_%s\b" % re.escape(a), val, src)
            lhs = wid(n, tag) if tag else wid(n)
            if tag == "f" and c is rec and p == pin:
                src = f"1'b{sa}"
            lines.append(f"  assign {lhs} = {src};")
    for c in sup_cells + cone_cells:
        emit(c, good, "")
    for c in cone_cells:
        emit(c, bad, "f")
    if pin in rec["outs"]:                                    # an output pin stuck: its net, faulty side
        lines.append(f"  assign {wid(rec['outs'][pin], 'f')} = 1'b{sa};")
    diffs = []
    for p in obs_pos:
        diffs.append(f"({good(p)} ^ {bad(p)})")
    for fl in obs_flops:
        f, args = circ.fn[(fl["type"], "@next")]
        for which, ref in (("g", good), ("b", bad)):
            src = vexpr(_SRC[(fl["type"], "@next")])
            for a in args:
                if a == "IQ":
                    val = iq(fl)
                    if val not in ins:
                        ins.append(val)
                elif which == "b" and fl is rec and a == pin:
                    val = f"1'b{sa}"
                else:
                    val = ref(fl["ins"].get(a, "1'b0"))
                src = re.sub(r"\bv_%s\b" % re.escape(a), val, src)
            lines.append(f"  wire nx_{which}_{len(diffs)} = {src};")
        diffs.append(f"(nx_g_{len(diffs)} ^ nx_b_{len(diffs)})")
    wires = sorted({w for w in ident.values()} - set(ins))
    v = ["module miter(" + ", ".join(ins + ["diff"]) + ");"]
    v += [f"  input {i};" for i in ins] + ["  output diff;"] + [f"  wire {w};" for w in wires] + lines
    v.append(f"  assign diff = {' | '.join(diffs) if diffs else "1'b0"};")
    v.append("endmodule")
    return "\n".join(v) + "\n", len(cone_cells), len(sup_cells), {w: k for k, w in ident.items()}


_SRC = {}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("netlist"); ap.add_argument("top"); ap.add_argument("cellsim_json")
    ap.add_argument("--json"); ap.add_argument("--max", type=int, default=500)
    ap.add_argument("--patterns-in"); ap.add_argument("--patterns-out"); ap.add_argument("--map")
    a = ap.parse_args()
    circ = cellsim.Circuit(a.netlist, a.top)
    # keep each compiled function's source text (cellsim compiles lambdas; recompile the expressions here)
    for (ct, p) in circ.fn:
        L = circ.lib[ct]
        if p == "@next":
            src = cellsim.compile_expr(L["ff"]["next_state"]).replace(f"v_{L['ff']['iq']}", "v_IQ") \
                .replace(f"v_{L['ff']['iqn']}", "(M ^ v_IQ)")
        else:
            src = cellsim.compile_expr(L["pins"][p]["function"])
        _SRC[(ct, p)] = src
    circ.load({p: 0 for p in circ.pis}, {f["inst"]: 0 for f in circ.flops}, 1)
    circ.prepare()
    und = json.load(open(a.cellsim_json)).get("undetected_list", [])[:a.max]
    rows, found = [], []
    rnd = __import__("random").Random(1)
    env = dict(os.environ, PATH=os.environ["PATH"] + ":" + str(OSS))
    with tempfile.TemporaryDirectory(dir=pathlib.Path(__file__).parent.parent / "build") as td:
        for x in und:
            inst, rest = x.split("/", 1)
            pin, sa = rest.split()[0], int(rest.split()[1][2])
            v, nc, ns, back = build(circ, inst, pin, sa)
            f = pathlib.Path(td) / "m.v"
            f.write_text(v)
            r = subprocess.run(["yosys", "-p", "read_verilog m.v; prep -top miter; sat -prove diff 0 -show-inputs"],
                               capture_output=True, text=True, env=env, cwd=td)
            out = r.stdout + r.stderr
            witness = None
            if "SUCCESS" in out and "no model found" in out:
                verdict = "redundant"
            elif "FAIL" in out or "model found" in out:
                verdict = "testable"
                # the witness: an input assignment that shows the fault; turn it into a pattern and confirm it in
                # cellsim (an independent check of the miter), the other inputs random
                vals = {m.group(1): int(m.group(2)) for m in re.finditer(r"^\s+\\(w\d+)\s+(\d+)\s", out, re.M)}
                pi = {p: rnd.getrandbits(1) for p in circ.pis}
                iqs = {f["inst"]: rnd.getrandbits(1) for f in circ.flops}
                for w, b in vals.items():
                    net, tag = back[w]
                    if net.endswith(".IQ"):
                        iqs[net[:-3]] = b
                    elif net in pi:
                        pi[net] = b
                circ.load(pi, iqs, 1)
                ok = bool(circ.simulate_fault(inst, pin, sa, 1))
                verdict = "testable (witness confirmed)" if ok else "testable (witness NOT confirmed)"
                if ok:
                    witness = (pi, iqs)
                    found.append((x, pi, iqs))
            else:
                verdict = "error: " + out[-300:]
            rows.append({"fault": x, "verdict": verdict, "cone_cells": nc, "support_cells": ns})
            print(f"{x}: {verdict} (cone {nc}, support {ns})", flush=True)
    if a.patterns_in and a.patterns_out:                       # append the confirmed witnesses as patterns
        mp = json.load(open(a.map))
        by_pi = {"pi_" + cellsim.safe(p): p for p in circ.pis}
        for p, (w, lo) in circ.nl.inputs.items():
            if lo is not None:
                for i in range(w):
                    by_pi["pi_" + cellsim.safe(f"{p}[{i}]")] = f"{p}[{lo + i}]"
        by_ppi = {"ppi_" + cellsim.safe(f["inst"]): f["inst"] for f in circ.flops}
        lines = open(a.patterns_in).read().rstrip("\n").split("\n")
        n = sum(1 for l in lines if re.match(r"\s*\d+:", l))
        no = len(mp["outputs"])
        for x, pi, iqs in found:
            n += 1
            iv = "".join(str(iqs[by_ppi[k]] if k in by_ppi else pi.get(by_pi.get(k), 0)) for k in mp["inputs"])
            lines.append(f"{n:5d}: {iv} {'x' * no}")
        open(a.patterns_out, "w").write("\n".join(lines) + "\n")
    res = {"netlist": a.netlist, "checked": len(rows),
           "redundant": sum(r["verdict"] == "redundant" for r in rows),
           "testable": sum(r["verdict"].startswith("testable") for r in rows),
           "witness_confirmed": sum(r["verdict"] == "testable (witness confirmed)" for r in rows),
           "sat_patterns_added": len(found) if a.patterns_out else 0,
           "errors": sum(r["verdict"].startswith("error") for r in rows), "rows": rows}
    print(f"{a.top}: {res['checked']} undetected faults checked: {res['redundant']} proved redundant, "
          f"{res['testable']} testable ({res['witness_confirmed']} witnesses confirmed in cellsim), {res['errors']} errors")
    if a.json:
        json.dump(res, open(a.json, "w"), indent=1)


if __name__ == "__main__":
    main()
