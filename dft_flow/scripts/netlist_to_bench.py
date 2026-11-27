#!/usr/bin/env python3
"""Yosys gate-level JSON (scripts/to_gates.tcl) -> full-scan ISCAS .bench for Atalanta, plus the bit map.

Every flip-flop is a scan cell, so in the capture model its Q is a pseudo-primary input (PPI) and its D a
pseudo-primary output (PPO); what is left between them is combinational, which is what Atalanta targets
(docs/spec.md 5.1). Asynchronous set / reset and clock pins are not part of the model (spec 5.3): they are held at
their test values, and gates that only feed them are dropped.

Outputs:
  <out>.bench   INPUT / OUTPUT / gates. Inputs are named pi_<port>_<i>_, ppi_<flop instance>; outputs po_<port>_<i>_
                and ppo_<flop instance>. Outputs driven by a constant (tie cells) are left out of the model and
                listed in the map (Atalanta has no constants); a constant feeding a gate stops the script.
  <out>.map.json  the order of the inputs and outputs as declared, which is the order of the bits of a pattern,
                and for each flop instance the Yosys cell type (for the reset value).
Gates nothing reads are removed (Atalanta rejects them); the count is printed.

    python3 netlist_to_bench.py gates.json <top> <out_prefix>
"""
import json
import re
import sys

GATES = {"$_AND_": "AND", "$_NAND_": "NAND", "$_OR_": "OR", "$_NOR_": "NOR", "$_XOR_": "XOR", "$_XNOR_": "XNOR",
         "$_NOT_": "NOT", "$_BUF_": "BUFF"}


def safe(s):
    return re.sub(r"[^A-Za-z0-9_]", "_", s)


def main(src, top, prefix):
    m = json.load(open(src))["modules"][top]
    net = lambda b: {"0": "CONST0", "1": "CONST1"}[b] if isinstance(b, str) else f"n{b}"
    lines, consts = [], set()
    pis, pos = [], []                                          # (bench name, source)
    alias = {}                                                 # bit -> bench input name
    for p, v in m["ports"].items():
        w = len(v["bits"])
        for i, b in enumerate(v["bits"]):
            nm = safe(f"{p}[{i}]" if w > 1 else p)
            if v["direction"] == "input":
                pis.append((f"pi_{nm}", b)); alias[b] = f"pi_{nm}"
            else:
                pos.append((f"po_{nm}", b))
    flops, twins = {}, {}
    for cname, c in m["cells"].items():
        t, con = c["type"], c["connections"]
        if "DFF" in t:
            mm = re.match(r"\$flatten\\(.+?)\.", cname)
            inst = mm.group(1) if mm else cname
            if inst in flops:                                  # the Q_N twin read_liberty builds: same D, same state
                if flops[inst][2] != con["D"][0]:
                    sys.exit(f"two different flip-flops in one cell instance: {inst}")
                twins.setdefault(inst, []).append(con["Q"][0])
                continue
            flops[inst] = (t, con["Q"][0], con["D"][0])
        elif t not in GATES:
            sys.exit(f"unsupported cell {t} ({cname})")
    ppis = [(f"ppi_{safe(i)}", q) for i, (t, q, d) in sorted(flops.items())]
    ppos = [(f"ppo_{safe(i)}", d) for i, (t, q, d) in sorted(flops.items())]
    for nm, q in ppis:
        alias[q] = nm
    for inst, qs in twins.items():
        for q in qs:
            alias[q] = f"ppi_{safe(inst)}"
    ref = lambda b: alias.get(b, net(b))
    for c in m["cells"].values():
        t, con = c["type"], c["connections"]
        if t in GATES:
            args = [ref(con[k][0]) for k in ("A", "B") if k in con]
            consts |= {a for a in args if a.startswith("CONST")}
            lines.append(f"{ref(con['Y'][0])} = {GATES[t]}({', '.join(args)})")
    if consts:
        sys.exit(f"a constant feeds a gate ({sorted(consts)}): not handled (Yosys opt should have folded it)")
    outs, const_outs = [], {}
    for nm, b in pos + ppos:
        src = ref(b)
        if src.startswith("CONST"):                        # a tie cell straight to an output: not ATPG logic
            const_outs[nm] = int(src == "CONST1"); continue
        lines.append(f"{nm} = BUFF({src})"); outs.append(nm)
    out_set = set(outs)
    removed = 0
    while True:
        used = {x for l in lines for x in l.split("(", 1)[1].rstrip(")").split(", ")}
        keep = [l for l in lines if l.split(" = ")[0] in out_set or l.split(" = ")[0] in used]
        if len(keep) == len(lines):
            break
        removed += len(lines) - len(keep)
        lines = keep
    ins = [nm for nm, _ in pis + ppis if nm in used]
    dropped_pis = [nm for nm, _ in pis if nm not in used]
    open(prefix + ".bench", "w").write(
        f"# {top}: full-scan capture model, {len(flops)} scan cells\n"
        + "\n".join([f"INPUT({i})" for i in ins] + [f"OUTPUT({o})" for o in outs] + lines) + "\n")
    json.dump({"top": top, "inputs": ins, "outputs": outs, "dropped_inputs": dropped_pis,
               "flops": {i: t for i, (t, q, d) in sorted(flops.items())},
               "ppi_unused": [nm for nm, _ in ppis if nm not in used], "const_outputs": const_outs},
              open(prefix + ".map.json", "w"), indent=0)
    print(f"{top}: {len(pis)} PI ({len(dropped_pis)} read by no gate: clocks / resets / unused), {len(flops)} PPI "
          f"({sum(1 for nm, _ in ppis if nm not in used)} read by no gate), {len(pos)} PO + {len(ppos)} PPO, "
          f"{len(lines) - len(outs)} gates, {removed} unread gates removed, {len(const_outs)} outputs tied to a constant (left out)")


if __name__ == "__main__":
    main(*sys.argv[1:4])
