#!/usr/bin/env python3
"""Top-up patterns for the cell-pin fault list (Project 9, docs/findings.md T1).

Atalanta targets the faults of Yosys's gate decomposition. Some cell-pin faults are not equivalent to any of
those and stay undetected by its patterns although they are testable. This adds patterns for them: batches of
random patterns are fault-simulated (cellsim.py) against the still-undetected cell-pin faults, and a pattern is
kept only if it detects a fault no kept pattern detects yet (greedy). It stops after --idle batches without a
new detection. The result is the ATPG pattern file plus the kept patterns, in Atalanta's .test format, so every
later step (replay, injection) uses the combined set.

    python3 topup.py <netlist.v> <top> <atpg.test> <bench.map.json> <out.test> [--batch 4096] [--idle 4] [--seed 1]
"""
import argparse
import json
import pathlib
import random
import sys
import time

sys.path.insert(0, str(pathlib.Path(__file__).parent))
import cellsim  # noqa: E402


def main():
    ap = argparse.ArgumentParser()
    for n in ("netlist", "top", "test", "map", "out"):
        ap.add_argument(n)
    ap.add_argument("--batch", type=int, default=4096)
    ap.add_argument("--idle", type=int, default=4)
    ap.add_argument("--max-batches", type=int, default=50)
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--json")
    a = ap.parse_args()
    t0 = time.time()
    circ = cellsim.Circuit(a.netlist, a.top)
    pi_v, iq_v, rows, outs, mp, P = cellsim.read_patterns(a.test, a.map, circ)
    M = (1 << P) - 1
    circ.load(pi_v, iq_v, M)
    circ.prepare()
    undet = [f for f in circ.faults() if f[3] == "sim" and not circ.simulate_fault(f[0], f[1], f[2], M)]
    start = len(undet)
    rnd = random.Random(a.seed)
    kept = []                                            # (pi dict, iq dict) of single patterns
    idle = batches = 0
    while undet and idle < a.idle and batches < a.max_batches:
        B = a.batch
        MB = (1 << B) - 1
        bpi = {p: rnd.getrandbits(B) for p in circ.pis}
        biq = {f["inst"]: rnd.getrandbits(B) for f in circ.flops}
        circ.load(bpi, biq, MB)
        masks = [(f, circ.simulate_fault(f[0], f[1], f[2], MB, mask=True)) for f in undet]
        batches += 1
        new = 0
        while True:                                      # greedy: the pattern detecting most remaining faults
            live = [(f, m) for f, m in masks if m]
            if not live:
                break
            cnt = {}
            for _, m in live:
                b = (m & -m).bit_length() - 1            # the lowest detecting pattern of each fault
                cnt[b] = cnt.get(b, 0) + 1
            b = max(cnt, key=cnt.get)
            kept.append(({p: (v >> b) & 1 for p, v in bpi.items()}, {i: (v >> b) & 1 for i, v in biq.items()}))
            masks = [(f, 0 if (m >> b) & 1 else m) for f, m in masks]
            gone = {f for f, m in live if (m >> b) & 1}
            undet = [f for f in undet if f not in gone]
            new += len(gone)
        idle = 0 if new else idle + 1
        print(f"batch {batches}: {new} newly detected, {len(kept)} patterns kept, {len(undet)} undetected", flush=True)
    # write the combined pattern file: the ATPG patterns as they were, then the kept ones (inputs only matter)
    ins = mp["inputs"]
    by_pi = {"pi_" + cellsim.safe(p): p for p in circ.pis}
    for p, (w, lo) in circ.nl.inputs.items():
        if lo is not None:
            for i in range(w):
                by_pi["pi_" + cellsim.safe(f"{p}[{i}]")] = f"{p}[{lo + i}]"
    by_ppi = {"ppi_" + cellsim.safe(f["inst"]): f["inst"] for f in circ.flops}
    with open(a.out, "w") as f:
        f.write(f"* {a.top}: {P} ATPG patterns ({a.test}) + {len(kept)} top-up patterns (topup.py)\n")
        f.write("* Test patterns and fault free responses:\n\n")
        n = 0
        for iv, ov in rows:
            n += 1; f.write(f"{n:5d}: {iv} {ov}\n")
        for pv, qv in kept:
            n += 1
            iv = "".join(str(qv[by_ppi[x]] if x in by_ppi else pv.get(by_pi.get(x), 0)) for x in ins)
            f.write(f"{n:5d}: {iv} {'x' * len(outs)}\n")
    res = {"atpg_patterns": P, "topup_patterns": len(kept), "undetected_before": start, "undetected_after": len(undet),
           "remaining": [f"{x[0]}/{x[1]} sa{x[2]}" for x in undet], "batches": batches, "batch": a.batch,
           "seed": a.seed, "wall_s": round(time.time() - t0, 1)}
    if a.json:
        json.dump(res, open(a.json, "w"), indent=1)
    print(f"{a.top}: top-up {len(kept)} patterns; undetected cell-pin faults {start} -> {len(undet)} "
          f"({res['wall_s']} s)")


if __name__ == "__main__":
    main()
