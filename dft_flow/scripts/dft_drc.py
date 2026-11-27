#!/usr/bin/env python3
"""DFT design-rule check of a Sky130 HD netlist (Project 9, docs/spec.md "DFT rules").

For every flip-flop the clock pin and the asynchronous set / reset pins are traced back through buffers and
inverters only. Allowed roots: a primary input (the tester drives it), a constant (a reset tied inactive), or an OR gate with
the test_mode port as an input, for an active-low pin (test_mux.py: the reset is held inactive in test mode).
Anything else - a reset or clock made by logic or by another flip-flop - is a violation: in shift mode it
could fire or glitch, so it needs a test-mode multiplexer (dft_flow/scripts/test_mux.py).
Also counted: flip-flops by cell type and clock edge, latches (not scannable here), and combinational loops
(none expected; a Yosys netlist has none unless the RTL had one).

    python3 dft_drc.py <netlist.v> <top> [--json out.json]
"""
import argparse, collections, json, re, sys
from netlist import Netlist, norm_net

SEQ = re.compile(r"sky130_fd_sc_hd__(s?e?df\w+|df\w+|dl\w+)_\d+$")
TRANSPARENT = re.compile(r"sky130_fd_sc_hd__(buf|inv|clkbuf|clkinv|clkinvlp|clkdlybuf4s\d+|dlygate4sd\d+|dlymetal6s\d+s)_\d+$")
INVERTING = re.compile(r"sky130_fd_sc_hd__(inv|clkinv|clkinvlp)_")
OUT_PINS = {"X", "Y", "Q", "Q_N", "COUT", "SUM", "HI", "LO", "GCLK"}
CLOCK_PINS = ("CLK", "CLK_N", "GATE", "GATE_N")
ASYNC_PINS = ("RESET_B", "SET_B", "RESET", "SET")


def analyse(path, top):
    nl = Netlist(path, top)
    drv = {}
    for inst, (ctype, pins) in nl.cells.items():
        for p, n in pins.items():
            if p in OUT_PINS and n:
                drv[norm_net(n)] = (inst, ctype)
    alias = {norm_net(l): norm_net(r) for l, r in nl.assigns}
    pis = set(nl.port_bits("input"))

    def root(net):
        inv, hops, seen = 0, 0, set()
        while True:
            if net in seen:
                return ("loop", net, inv, hops)
            seen.add(net)
            if net in ("1'b0", "1'b1", "1'h0", "1'h1"):
                return ("const", net, inv, hops)
            if net in pis:
                return ("port", net, inv, hops)
            if net in alias:
                net = alias[net]; continue
            if net not in drv:
                return ("undriven", net, inv, hops)
            inst, ctype = drv[net]
            ins = nl.cells[inst][1]
            if re.match(r"sky130_fd_sc_hd__or\d_\d+$", ctype) and any(norm_net(v) == "test_mode" for v in ins.values()):
                return ("test_mode", f"{ctype} {inst}", inv, hops)      # forced to 1 when test_mode = 1
            if TRANSPARENT.match(ctype):
                inv ^= bool(INVERTING.match(ctype)); hops += 1
                net = norm_net(nl.cells[inst][1]["A"]); continue
            return ("logic", f"{ctype} {inst}", inv, hops)

    flops = {i: c for i, c in nl.cells.items() if SEQ.match(c[0])}
    by_type = collections.Counter(c[0] for c in flops.values())
    latches = [i for i, c in flops.items() if "__dl" in c[0]]
    clk_roots, rst_roots, viol = collections.Counter(), collections.Counter(), []
    edge = collections.Counter()
    for inst, (ctype, pins) in flops.items():
        for p in CLOCK_PINS:
            if p in pins:
                kind, r, inv, _ = root(norm_net(pins[p]))
                falling = (p.endswith("_N")) ^ bool(inv)
                edge[f"{r} {'falling' if falling else 'rising'}"] += 1
                clk_roots[(kind, r)] += 1
                if kind != "port":
                    viol.append({"flop": inst, "cell": ctype, "pin": p, "root": kind, "by": r})
        for p in ASYNC_PINS:
            if p in pins:
                kind, r, inv, _ = root(norm_net(pins[p]))
                rst_roots[(kind, r)] += 1
                if kind not in ("port", "const") and not (kind == "test_mode" and not inv and p.endswith("_B")):
                    viol.append({"flop": inst, "cell": ctype, "pin": p, "root": kind, "by": r})
    groups = collections.Counter((v["pin"], v["root"], v["by"]) for v in viol)
    return {
        "netlist": path, "top": nl.top, "cells": len(nl.cells), "flops": len(flops),
        "flops_by_type": dict(sorted(by_type.items())), "latches": len(latches),
        "clock_edges": dict(edge), "clock_roots": {f"{k[0]}:{k[1]}": v for k, v in clk_roots.items()},
        "async_roots": {f"{k[0]}:{k[1]}": v for k, v in rst_roots.items()},
        "violations": len(viol),
        "violation_groups": [{"pin": p, "root": k, "driver": b, "flops": n} for (p, k, b), n in groups.most_common()],
    }


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("netlist"); ap.add_argument("top"); ap.add_argument("--json")
    a = ap.parse_args()
    r = analyse(a.netlist, a.top)
    print(f"{r['top']}: {r['cells']} cells, {r['flops']} flip-flops, {r['latches']} latches")
    print("  by type: " + ", ".join(f"{k.replace('sky130_fd_sc_hd__', '')} {v}" for k, v in r["flops_by_type"].items()))
    print("  clock edges: " + ", ".join(f"{k}: {v}" for k, v in r["clock_edges"].items()))
    print("  async set/reset roots: " + (", ".join(f"{k}: {v}" for k, v in r["async_roots"].items()) or "none"))
    print(f"  violations: {r['violations']}")
    for g in r["violation_groups"]:
        print(f"    {g['flops']:6d} flops, pin {g['pin']}, {g['root']}: {g['driver']}")
    if a.json:
        json.dump(r, open(a.json, "w"), indent=1)
    return 0


if __name__ == "__main__":
    sys.exit(main())
