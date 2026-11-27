#!/usr/bin/env python3
"""Cycles per filter step for every system shape of the study, per LANES and form (plan section 7, "Latency").

    python3 scripts/cycle_table.py      -> results/cycles.json, results/cycles.md

The numbers are kf_program.cost_rtl, which the block test checks against CYCLES_LAST_STEP on every
no-stall run (findings N14): W = 18 unless stated. Also the MACs per step (kf_program.cost) and the
time per step at 125 MHz, the clock the 1, 2 and 4 lane builds meet (results/fpga.md).
"""

import json
import pathlib
import sys

ROOT = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "python"))
import kf_program  # noqa: E402
import kf_systems  # noqa: E402

MHZ = 125.0


def breakdown(prog, n, m, p, lanes, w=18, g=2):
    """cost_rtl split by where the cycles go (same terms, same total)"""
    sh = kf_program.shapes(n, m, p)
    b = {"fetch": 1, "mac_issue": 0, "pipeline_drain": 0, "writeback_pass": 0, "reciprocal": 0, "input": 0, "output": 0}
    for o in prog:
        b["fetch"] += 1
        if o[0] == "gemm":
            r, c, k = kf_program.op_dims(o, sh)
            pairs = sum(c - (i0 if o[8] else 0) for i0 in range(0, r, lanes))
            b["mac_issue"] += pairs * k
            b["pipeline_drain"] += 7
            b["writeback_pass"] += pairs + 1
        elif o[0] == "recip":
            b["reciprocal"] += 2 + (w + g + 2) + 2 + 1
        elif o[0] == "input":
            b["input"] += sh[o[1]][0] * sh[o[1]][1]
        elif o[0] == "output":
            b["output"] += 4 * sh[o[1]][0] * sh[o[1]][1]
    assert sum(b.values()) == kf_program.cost_rtl(prog, n, m, p, lanes, w=w, g=g)
    return b


def main():
    shapes = sorted({(s["n"], s["m"], s["p"]) for s in kf_systems.all_systems() + kf_systems.probe_systems()})
    rows = []
    for n, m, p in shapes:
        for form in kf_program.FORMS:
            prog = kf_program.step_program(n, m, p, form, "upper")
            cyc = {l: kf_program.cost_rtl(prog, n, m, p, l) for l in (1, 2, 4, 8)}
            macs = kf_program.cost(prog, n, m, p)["macs"]
            rows.append({"n": n, "m": m, "p": p, "form": form, "macs": macs, "ops": len(prog) + 1,
                         "cycles": cyc, "us_at_125mhz_l4": round(cyc[4] / MHZ, 2),
                         "w22_cycles_l4": kf_program.cost_rtl(prog, n, m, p, 4, w=22)})
    cp = kf_program.step_program(4, 2, 1, "standard", "upper")
    bd = {l: breakdown(cp, 4, 2, 1, l) for l in (1, 2, 4, 8)}
    (ROOT / "results" / "cycles.json").write_text(json.dumps({"schema": "kf-cycles-v1", "source": "kf_program.cost_rtl",
                                                              "mhz": MHZ, "rows": rows, "cartpole_breakdown": bd},
                                                             indent=1) + "\n")
    md = ["| n | m | p | form | words | MACs | 1 lane | 2 lanes | 4 lanes | 8 lanes | 4 lanes, W = 22 | µs at 125 MHz, 4 lanes |",
          "| ---: | ---: | ---: | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |"]
    for r in rows:
        c = r["cycles"]
        md.append(f"| {r['n']} | {r['m']} | {r['p']} | {r['form']} | {r['ops']} | {r['macs']} | {c[1]} | {c[2]} | {c[4]} | "
                  f"{c[8]} | {r['w22_cycles_l4']} | {r['us_at_125mhz_l4']} |")
    md += ["", "Cart-pole step (n = 4, m = 2, p = 1, standard form), where the cycles go:", "",
           "| lanes | " + " | ".join(bd[1]) + " | total | MAC lanes busy |",
           "| ---: |" + " ---: |" * (len(bd[1]) + 2)]
    macs = kf_program.cost(cp, 4, 2, 1)["macs"]
    for l, b in bd.items():
        md.append(f"| {l} | " + " | ".join(str(v) for v in b.values()) + f" | {sum(b.values())} | "
                  f"{100 * macs / (l * sum(b.values())):.0f} % |")
    (ROOT / "results" / "cycles.md").write_text("\n".join(md) + "\n")
    print("\n".join(md))


if __name__ == "__main__":
    main()
