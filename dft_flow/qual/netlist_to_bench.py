#!/usr/bin/env python3
"""Tool qualification (Project 9 Phase 0): Yosys gate-level JSON -> ISCAS .bench for Atalanta, full scan.

Every flip-flop is a scan cell, so its Q becomes a pseudo-primary input and its D a pseudo-primary output; what
is left between them is combinational, which is what Atalanta generates patterns for. Constant nets become the
inputs CONST0 / CONST1 (their faults are counted, which slightly understates coverage).

    python3 netlist_to_bench.py gates.json top out.bench
"""
import json, sys

GATES = {"$_AND_": "AND", "$_NAND_": "NAND", "$_OR_": "OR", "$_NOR_": "NOR", "$_XOR_": "XOR", "$_XNOR_": "XNOR",
         "$_NOT_": "NOT", "$_BUF_": "BUFF"}

def main(src, top, dst):
    m = json.load(open(src))["modules"][top]
    name = {}
    for n, v in m["netnames"].items():                      # readable names where Yosys kept them
        for i, b in enumerate(v["bits"]):
            if isinstance(b, int) and (b not in name or not n.startswith("$")):
                name[b] = (n if len(v["bits"]) == 1 else f"{n}[{i}]").replace("\\", "").replace(" ", "_")
    net = lambda b: {"0": "CONST0", "1": "CONST1"}[b] if isinstance(b, str) else f"n{b}"
    ins, outs, lines, consts = [], [], [], set()
    for p, v in m["ports"].items():
        for b in v["bits"]:
            (ins if v["direction"] == "input" else outs).append(b)
    ppi = ppo = 0
    for c in m["cells"].values():
        t, con = c["type"], c["connections"]
        if t in GATES:
            args = [net(con[k][0]) for k in ("A", "B") if k in con]
            consts |= {a for a in args if a.startswith("CONST")}
            lines.append(f"{net(con['Y'][0])} = {GATES[t]}({', '.join(args)})")
        elif "DFF" in t:
            ins.append(con["Q"][0]); ppi += 1
            outs.append(("ppo", con["D"][0])); ppo += 1
        else:
            sys.exit(f"unsupported cell {t}")
    outdecl = []
    for i, o in enumerate(outs):
        b = o[1] if isinstance(o, tuple) else o
        outdecl.append(f"OUTPUT(po{i})"); lines.append(f"po{i} = BUFF({net(b)})")
        consts |= {net(b)} if isinstance(b, str) else set()
    while True:                                              # drop gates nothing reads (Atalanta rejects them)
        used = {x for l in lines for x in l.split("(", 1)[1].rstrip(")").split(", ")}
        keep = [l for l in lines if l.startswith("po") or l.split(" = ")[0] in used]
        if len(keep) == len(lines):
            break
        lines = keep
    dropped = [net(b) for b in ins if isinstance(b, int) and net(b) not in used]   # clocks, resets: no gate reads them
    body = [f"INPUT({net(b)})" for b in ins if isinstance(b, int) and net(b) in used] + [f"INPUT({k})" for k in sorted(consts)] + outdecl
    open(dst, "w").write(f"# {top}: full scan, {ppi} scan cells\n" + "\n".join(body + lines) + "\n")
    print(f"{top}: {len(ins) - ppi} PI + {ppi} PPI, {len(outs) - ppo} PO + {ppo} PPO, {len(lines)} gates; inputs read by no gate (dropped): {len(dropped)}")

if __name__ == "__main__":
    main(*sys.argv[1:4])
