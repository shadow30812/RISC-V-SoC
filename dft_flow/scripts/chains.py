#!/usr/bin/env python3
"""Scan chains of a stitched netlist (OpenROAD execute_dft_plan output, e.g. a pnr_scan_<N>/final.v).

Each chain is traced from its scan_in port: through buffers / inverters (repair_design may add them) to the
scan-data pin (SCD) of one scan cell, then from that cell's Q to the next SCD, ..., to a scan_out port. A chain
may also end at a functional output port: when the last cell's Q already drives one (dbg's falling-edge `tdo`
flip-flop, a chain of its own under no_mix), OpenROAD uses that port as the scan-out (`shared_out` in the result).
Scan cells are counted by explicit cell type (sdf*, sedf*). Prints the chains' lengths and checks rule R4:
every flip-flop is a scan cell on exactly one chain.

    python3 chains.py <netlist.v> <top> [--json out.json]
"""
import argparse
import json
import pathlib
import re
import sys

sys.path.insert(0, str(pathlib.Path(__file__).parent))
from netlist import Netlist, norm_net  # noqa: E402
from dft_drc import SEQ, TRANSPARENT, INVERTING  # noqa: E402

SCAN = re.compile(r"sky130_fd_sc_hd__s(e?)df\w+_\d+$")


def trace(path, top):
    nl = Netlist(path, top)
    loads = {}
    for inst, (ct, pins) in nl.cells.items():
        for p, n in pins.items():
            if p not in ("X", "Y", "Q", "Q_N") and n:
                loads.setdefault(norm_net(n), []).append((inst, ct, p))
    outs = set(nl.port_bits("output"))
    to_port = {norm_net(r): norm_net(l) for l, r in nl.assigns if norm_net(l) in outs}   # assign port = net

    def follow(net, inv=0, hops=0):
        """From a net, through buffers / inverters, to the scan-data pin or scan-out port it reaches."""
        hits = []
        if net in outs:
            hits.append(("port", net, inv, hops))
        if net in to_port:
            hits.append(("port", to_port[net], inv, hops))
        for inst, ct, p in loads.get(net, []):
            if SCAN.match(ct) and p == "SCD":
                hits.append(("cell", inst, inv, hops))
            elif TRANSPARENT.match(ct) and p == "A":
                y = norm_net(nl.cells[inst][1].get("X") or nl.cells[inst][1].get("Y"))
                hits += follow(y, inv ^ bool(INVERTING.match(ct)), hops + 1)
        return hits

    scan_ins = sorted((p for p in nl.port_bits("input") if p.startswith("scan_in")),
                      key=lambda s: int(re.sub(r"\D", "", s) or 0))
    chains, seen, problems, buffers = [], set(), [], 0
    for si in scan_ins:
        cells, net, inv = [], si, 0
        while True:
            hits = follow(net)
            cell_hits = [h for h in hits if h[0] == "cell"]
            port_hits = sorted((h for h in hits if h[0] == "port"), key=lambda h: not h[1].startswith("scan_out"))
            if len(cell_hits) == 1:
                _, inst, i2, hops = cell_hits[0]
                buffers += hops
                inv ^= i2
                if inst in seen:
                    problems.append(f"{inst} on two chains"); break
                seen.add(inst)
                cells.append({"inst": inst, "inv": inv})
                net = norm_net(nl.cells[inst][1]["Q"])
            elif port_hits and not cell_hits:
                chains.append({"scan_in": si, "scan_out": port_hits[0][1], "cells": cells,
                               "out_inv": inv ^ port_hits[0][2],
                               "shared_out": not port_hits[0][1].startswith("scan_out")})
                buffers += port_hits[0][3]
                break
            else:
                problems.append(f"chain from {si} breaks after {len(cells)} cells ({len(cell_hits)} scan-data loads)")
                break
    flops = [i for i, (ct, _) in nl.cells.items() if SEQ.match(ct)]
    scan_cells = [i for i, (ct, _) in nl.cells.items() if SCAN.match(ct)]
    off = sorted(set(flops) - seen)
    se = [p for p in nl.port_bits("input") if p.startswith("scan_enable")]
    return {"netlist": path, "top": nl.top, "chains": chains, "lengths": [len(c["cells"]) for c in chains],
            "flops": len(flops), "scan_cells": len(scan_cells), "on_chains": len(seen), "not_on_chain": off,
            "scan_enable": se, "chain_buffers": buffers, "problems": problems}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("netlist"); ap.add_argument("top"); ap.add_argument("--json")
    a = ap.parse_args()
    r = trace(a.netlist, a.top)
    print(f"{r['top']}: {len(r['chains'])} chains, lengths {r['lengths']}; {r['flops']} flip-flops, "
          f"{r['scan_cells']} scan cells, {r['on_chains']} on chains, {len(r['not_on_chain'])} not on a chain; "
          f"{r['chain_buffers']} buffers / inverters on chain wires; scan enable {r['scan_enable']}")
    for p in r["problems"]:
        print("  PROBLEM", p)
    if a.json:
        json.dump(r, open(a.json, "w"), indent=0)
    return 1 if r["problems"] or r["not_on_chain"] else 0


if __name__ == "__main__":
    sys.exit(main())
