#!/usr/bin/env python3
"""Fix DFT rule R2 in a netlist (docs/spec.md 3): an asynchronous set / reset driven by logic is held inactive in
test mode.

For every net that dft_drc.py reports as a logic-driven reset root, an OR gate is added,
    <net>__tm = <net> | test_mode          (sky130_fd_sc_hd__or2_1; RESET_B / SET_B are active low)
and only the flip-flop set / reset pins that read <net> are moved to <net>__tm; every other load (data logic)
keeps the original net, so mission-mode logic is untouched. A new input port test_mode is added.
Two outputs: the fixed netlist (for scan insertion and place and route) and, with --atpg, a copy where
test_mode is the constant 1 (the capture model the ATPG sees, spec 5.1).

    python3 test_mux.py <netlist.v> <top> <fixed.v> [--atpg atpg.v]
"""
import argparse
import pathlib
import re
import sys

sys.path.insert(0, str(pathlib.Path(__file__).parent))
from dft_drc import analyse, ASYNC_PINS  # noqa: E402
from netlist import Netlist, norm_net  # noqa: E402


def vref(n):
    """A canonical net name back to Verilog: escaped if it is not a plain identifier."""
    m = re.match(r"^(.*)\[(\d+)\]$", n)
    base, idx = (m.group(1), f"[{m.group(2)}]") if m else (n, "")
    if re.match(r"^[A-Za-z_][A-Za-z0-9_$]*$", base):
        return base + idx
    return "\\" + base + " " + idx


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("netlist"); ap.add_argument("top"); ap.add_argument("fixed"); ap.add_argument("--atpg")
    a = ap.parse_args()
    rep = analyse(a.netlist, a.top)
    nl = Netlist(a.netlist, a.top)
    roots = {}                                                  # driver instance -> its output net
    for g in rep["violation_groups"]:
        if g["root"] != "logic":
            sys.exit(f"cannot fix {g}")
        inst = g["driver"].split()[1]
        pins = nl.cells[inst][1]
        roots[inst] = norm_net(pins.get("Q") or pins.get("X") or pins.get("Y"))
    text = open(a.netlist).read()
    moved = 0
    newcells, newwires = [], []
    for k, (inst, net) in enumerate(sorted(roots.items())):
        tm = f"dft_tm_{k}"
        newwires.append(f"  wire {tm};")
        newcells.append(f"  sky130_fd_sc_hd__or2_1 dft_tm_or_{k} (\n    .A({vref(net)}),\n    .B(test_mode),\n    .X({tm})\n  );")
        for li, (ct, pins) in nl.cells.items():
            for p in ASYNC_PINS:
                if p in pins and norm_net(pins[p]) == net:
                    # rewrite this pin's connection inside this instance's block only
                    pat = re.compile(r"(\b%s\s+%s\s*\((?:(?!\);).)*?\.%s\()\s*%s\s*\)" % (
                        re.escape(ct), re.escape("\\" + li + " " if not re.match(r"^[A-Za-z_]\w*$", li) else li),
                        p, re.escape(pins[p].strip())), re.S)
                    text, n = pat.subn(lambda m: m.group(1) + tm + ")", text, count=1)
                    if n != 1:
                        sys.exit(f"could not rewrite {li}.{p}")
                    moved += 1
    # the port: module header, declaration, then the new wires and cells before endmodule
    text = re.sub(r"(\bmodule\s+%s\s*\()" % re.escape(a.top), r"\1test_mode, ", text, count=1)
    text = re.sub(r"(\bmodule\s+%s\s*\(.*?\);)" % re.escape(a.top), r"\1\n  input test_mode;\n  wire test_mode;", text,
                  count=1, flags=re.S)
    i = text.rindex("endmodule")
    text = text[:i] + "\n".join(newwires + newcells) + "\n" + text[i:]
    open(a.fixed, "w").write(text)
    print(f"{a.top}: {len(roots)} reset roots fixed ({', '.join(f'{i} -> {n}' for i, n in sorted(roots.items()))}), "
          f"{moved} set / reset pins moved; added port test_mode and {len(newcells)} or2_1 cells")
    if a.atpg:
        t2 = text.replace(".B(test_mode)", ".B(1'b1)")
        t2 = re.sub(r"\btest_mode, ", "", t2, count=1)
        t2 = t2.replace("  input test_mode;\n  wire test_mode;", "")
        open(a.atpg, "w").write(t2)


if __name__ == "__main__":
    main()
