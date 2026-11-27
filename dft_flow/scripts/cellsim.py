#!/usr/bin/env python3
"""Cell-level, bit-parallel stuck-at fault simulator for a Sky130 HD netlist in the full-scan capture model
(Project 9, docs/spec.md 5.2: the "cell-pin list").

The netlist's cells are evaluated with the Boolean functions of the liberty file (not Yosys's decomposition),
so a fault is a stuck-at 0 / 1 on a real cell pin. Flip-flops are cut: Q is set by the pattern (scan load), and
what the flip-flop would capture is its liberty next_state with the D-side pins as they are (scan unload).
Asynchronous set / reset and clocks are held inactive (spec 5.3). Each net carries one Python integer whose bit p
is its value under pattern p, so one evaluation simulates every pattern at once; a fault is simulated by
re-evaluating only the cells downstream of it.

Fault classes, every cell pin x {stuck-at 0, stuck-at 1}:
  detected       some pattern shows a difference at a primary output or a flip-flop's captured value
  scan path      a flip-flop's Q pin: it drives the next scan cell, so the shift test detects it (spec 5.1)
  undetected     observable in principle but no pattern shows it (includes redundant faults)
  clock / reset  a flip-flop's clock or set / reset pin, or a cell that feeds only those pins: not targeted
Coverage = (detected + scan path) / (all - clock / reset).

    python3 cellsim.py <netlist.v> <top> <patterns.test> <bench.map.json> [--sample N --seed S] [--json out]
                       [--check-responses]   (compare fault-free responses with Atalanta's)
"""
import argparse
import json
import math
import pathlib
import random
import re
import sys
import time

sys.path.insert(0, str(pathlib.Path(__file__).parent))
from netlist import Netlist, norm_net, sky130_lib  # noqa: E402

LIB_DEFAULT = sky130_lib()
CLOCK_PINS = {"CLK", "CLK_N", "GATE", "GATE_N"}
ASYNC_PINS = {"RESET_B", "SET_B", "RESET", "SET"}


# ------------------------------------------------------------------ liberty
def _block(text, start):
    depth, i = 0, text.index("{", start)
    while True:
        c = text[i]
        if c == "{":
            depth += 1
        elif c == "}":
            depth -= 1
            if depth == 0:
                return text[start:i + 1]
        i += 1


def read_liberty(path, cells):
    text = open(path).read()
    out = {}
    for c in cells:
        m = re.search(r'cell\s*\(\s*"?%s"?\s*\)' % re.escape(c), text)
        if not m:
            raise KeyError(f"cell {c} not in {path}")
        body = _block(text, m.start())
        pins, ff = {}, None
        for pm in re.finditer(r'\bpin\s*\(\s*"?(\w+)"?\s*\)', body):
            pb = _block(body, pm.start())
            d = re.search(r'direction\s*:\s*"?(\w+)"?', pb)
            f = re.search(r'\bfunction\s*:\s*"([^"]*)"', pb)
            pins[pm.group(1)] = {"dir": d.group(1) if d else "input", "function": f.group(1) if f else None}
        fm = re.search(r'\bff\s*\(\s*"(\w+)"\s*,\s*"(\w+)"\s*\)', body)
        if fm:
            fb = _block(body, fm.start())
            g = lambda k: (re.search(k + r'\s*:\s*"([^"]*)"', fb) or [None, None])[1]
            ff = {"iq": fm.group(1), "iqn": fm.group(2), "next_state": g("next_state"), "clocked_on": g("clocked_on")}
        if re.search(r'\blatch\s*\(', body):
            raise ValueError(f"latch cell {c} not supported")
        out[c] = {"pins": pins, "ff": ff}
    return out


def compile_expr(expr):
    """Liberty Boolean function -> Python expression over integer bit-vectors (M = all-ones mask)."""
    toks = re.findall(r"\w+|[!&|^*+()']", expr)
    pos = [0]

    def peek():
        return toks[pos[0]] if pos[0] < len(toks) else None

    def take():
        pos[0] += 1
        return toks[pos[0] - 1]

    def p_or():
        a = p_xor()
        while peek() in ("|", "+"):
            take(); a = f"({a} | {p_xor()})"
        return a

    def p_xor():
        a = p_and()
        while peek() == "^":
            take(); a = f"({a} ^ {p_and()})"
        return a

    def p_and():
        a = p_un()
        while peek() in ("&", "*") or (peek() not in (None, ")", "|", "+", "^")):
            if peek() in ("&", "*"):
                take()
            a = f"({a} & {p_un()})"
        return a

    def p_un():
        if peek() == "!":
            take(); return f"(M ^ {p_un()})"
        t = take()
        if t == "(":
            a = p_or(); assert take() == ")"
        elif t == "0":
            a = "0"
        elif t == "1":
            a = "M"
        else:
            a = f"v_{t}"
        while peek() == "'":
            take(); a = f"(M ^ {a})"
        return a

    r = p_or()
    assert pos[0] == len(toks), expr
    return r


# ------------------------------------------------------------------ circuit
class Circuit:
    def __init__(self, netlist, top, lib=LIB_DEFAULT):
        nl = Netlist(netlist, top)
        self.nl = nl
        lib = read_liberty(lib, sorted({c for c, _ in nl.cells.values()}))
        self.lib = lib
        self.fn = {}                                            # (cell type, output pin or "@next") -> compiled
        self.comb, self.flops = [], []
        self.pis = nl.port_bits("input")
        self.pos = nl.port_bits("output")
        drv = {}
        for inst, (ct, pins) in nl.cells.items():
            L = lib[ct]
            ins = {p: norm_net(n) for p, n in pins.items() if L["pins"].get(p, {}).get("dir") == "input" and n}
            outs = {p: norm_net(n) for p, n in pins.items() if L["pins"].get(p, {}).get("dir") == "output" and n}
            rec = {"inst": inst, "type": ct, "ins": ins, "outs": outs}
            if L["ff"]:
                ns = L["ff"]["next_state"]
                key = (ct, "@next")
                if key not in self.fn:
                    self.fn[key] = self._mk(ns, L["ff"])
                rec["q"] = {p: L["pins"][p]["function"] for p in outs}
                self.flops.append(rec)
            else:
                for p in outs:
                    key = (ct, p)
                    if key not in self.fn:
                        self.fn[key] = self._mk(L["pins"][p]["function"], None)
                self.comb.append(rec)
            for p, n in outs.items():
                drv[n] = (rec, p)
        self.drv = drv
        # topological order of the combinational cells (flip-flop outputs and inputs are sources)
        srcs = set(self.pis) | {n for f in self.flops for n in f["outs"].values()} | {"1'b0", "1'b1"}
        fan = {}
        indeg = {}
        for c in self.comb:
            need = {n for n in c["ins"].values() if n not in srcs}
            indeg[id(c)] = len(need)
            for n in need:
                fan.setdefault(n, []).append(c)
        order, ready = [], [c for c in self.comb if indeg[id(c)] == 0]
        while ready:
            c = ready.pop()
            order.append(c)
            for n in c["outs"].values():
                for d in fan.get(n, []):
                    indeg[id(d)] -= 1
                    if indeg[id(d)] == 0:
                        ready.append(d)
        if len(order) != len(self.comb):
            raise ValueError("combinational loop")
        self.order = order
        for i, c in enumerate(order):
            c["rank"] = i
        self.loads = {}                                         # net -> [(cell record, pin)]
        for c in self.comb + self.flops:
            for p, n in c["ins"].items():
                self.loads.setdefault(n, []).append((c, p))

    @staticmethod
    def _mk(expr, ff):
        src = compile_expr(expr)
        if ff:
            src = src.replace(f"v_{ff['iq']}", "v_IQ").replace(f"v_{ff['iqn']}", "(M ^ v_IQ)")
        names = sorted(set(re.findall(r"v_\w+", src)))
        f = eval(f"lambda M, {', '.join(names) or '_'}: {src}" if names else f"lambda M: {src}")
        return f, [n[2:] for n in names]

    # -------------------------------------------------------------- evaluation
    def _eval_cell(self, c, val, M, force_pin=None, force_val=None):
        res = {}
        for p, n in c["outs"].items():
            f, args = self.fn[(c["type"], p)]
            vals = []
            for a in args:
                if a == force_pin:
                    vals.append(force_val)
                else:
                    vals.append(val[c["ins"][a]] if a in c["ins"] else 0)
            res[n] = f(M, *vals)
        return res

    def _next(self, fl, val, M, force_pin=None, force_val=None):
        f, args = self.fn[(fl["type"], "@next")]
        vals = []
        for a in args:
            if a == "IQ":
                vals.append(fl["iq_val"])
            elif a == force_pin:
                vals.append(force_val)
            else:
                vals.append(val[fl["ins"][a]] if a in fl["ins"] else 0)
        return f(M, *vals)

    def load(self, pi_vals, iq_vals, M):
        """pi_vals: port bit -> int; iq_vals: flop instance -> int (the scanned-in state)."""
        val = {"1'b0": 0, "1'b1": M}
        for p in self.pis:
            val[p] = pi_vals.get(p, 0)
        for fl in self.flops:
            iq = iq_vals[fl["inst"]]
            fl["iq_val"] = iq
            for p, n in fl["outs"].items():
                fq = fl["q"][p]
                val[n] = iq if fq.strip() == self.lib[fl["type"]]["ff"]["iq"] else (M ^ iq)
        for c in self.order:
            val.update(self._eval_cell(c, val, M))
        self.good = val
        self.good_next = {fl["inst"]: self._next(fl, val, M) for fl in self.flops}
        return val

    def observe(self, val, nxt):
        return [val.get(p, 0) for p in self.pos], nxt

    # -------------------------------------------------------------- faults
    def faults(self):
        """Every cell pin x {0, 1} with its class before simulation."""
        # nets that reach an observation point (a primary output or a flip-flop's data-side pin)
        obs = set(self.pos)
        for fl in self.flops:
            for p, n in fl["ins"].items():
                if p not in CLOCK_PINS | ASYNC_PINS:
                    obs.add(n)
        changed = True
        while changed:
            changed = False
            for c in reversed(self.order):
                if any(n in obs for n in c["outs"].values()):
                    for n in c["ins"].values():
                        if n not in obs:
                            obs.add(n); changed = True
        out = []
        for c in self.comb:
            ctrl_only = not any(n in obs for n in c["outs"].values())
            for p in list(c["ins"]) + list(c["outs"]):
                for sa in (0, 1):
                    out.append((c["inst"], p, sa, "clock / reset" if ctrl_only else "sim"))
        for fl in self.flops:
            for p in list(fl["ins"]) + list(fl["outs"]):
                for sa in (0, 1):
                    if p in CLOCK_PINS | ASYNC_PINS:
                        cls = "clock / reset"
                    elif p == "Q":
                        cls = "scan path"
                    else:
                        cls = "sim"
                    out.append((fl["inst"], p, sa, cls))
        return out

    def simulate_fault(self, inst, pin, sa, M, mask=False):
        """True if some pattern detects the fault; with mask=True, the bit mask of the detecting patterns."""
        good = self.good
        cell = self.nl.cells[inst]
        rec = next(r for r in (self.comb + self.flops) if r["inst"] == inst) if not hasattr(self, "_by") else self._by[inst]
        fv = M if sa else 0
        changed = {}
        nxt_bad = {}
        if pin in rec["outs"]:
            n = rec["outs"][pin]
            if good[n] != fv:
                changed[n] = fv
        elif "q" in rec:
            d = self._next(rec, good, M, pin, fv) ^ self.good_next[inst]
            return d if mask else d != 0
        else:
            res = self._eval_cell(rec, good, M, pin, fv)
            for n, v in res.items():
                if v != good[n]:
                    changed[n] = v
        if not changed:
            return 0 if mask else False
        acc = 0
        # propagate through the fanout cone in rank order
        import heapq
        val = dict(good)
        val.update(changed)
        heap, queued = [], set()
        frontier = list(changed)
        posset = self._posset
        while True:
            for n in frontier:
                if n in posset and val[n] != good[n]:
                    if not mask:
                        return True
                    acc |= val[n] ^ good[n]
                for (c, p) in self.loads.get(n, []):
                    if "rank" in c:
                        if id(c) not in queued:
                            queued.add(id(c)); heapq.heappush(heap, (c["rank"], id(c), c))
                    else:                                       # a flip-flop: compare its captured value
                        d = self._next(c, val, M) ^ self.good_next[c["inst"]]
                        if d:
                            if not mask:
                                return True
                            acc |= d
            if not heap:
                return acc if mask else False
            _, _, c = heapq.heappop(heap)
            frontier = []
            for n, v in self._eval_cell(c, val, M).items():
                if v != val[n]:
                    val[n] = v; frontier.append(n)

    def prepare(self):
        self._by = {r["inst"]: r for r in self.comb + self.flops}
        self._posset = set(self.pos)
        # structural constants: tie-cell outputs and cells whose inputs are all constant (rank order)
        const = {"1'b0": 0, "1'b1": 1}
        for c in self.order:
            if all(n in const for n in c["ins"].values()):
                vals = {n: (1 if v else 0) for n, v in self._eval_cell(c, {k: (1 if v else 0) for k, v in const.items()}
                                                                    | {n: const[n] for n in c["ins"].values()}, 1).items()}
                const.update(vals)
        self.const = const

    def redundant_const(self, inst, pin, sa):
        """A stuck-at on a pin whose net is structurally constant at that same value can never be seen."""
        rec = self._by[inst]
        n = rec["ins"].get(pin) or rec["outs"].get(pin)
        return n in self.const and self.const[n] == sa


# ------------------------------------------------------------------ patterns
def safe(s):
    return re.sub(r"[^A-Za-z0-9_]", "_", s)


def read_patterns(test, mp, circ):
    """Atalanta .test -> (pi ints, iq ints, expected outputs list of strings, count)."""
    m = json.load(open(mp))
    ins, outs = m["inputs"], m["outputs"]
    rows = []
    for ln in open(test):
        mm = re.match(r"\s*\d+:\s*([01xX]+)\s+([01xX]+)", ln)
        if mm:
            rows.append((mm.group(1), mm.group(2)))
    P = len(rows)
    by_pi = {"pi_" + safe(p): p for p in circ.pis}
    # Yosys port bit names are <port>[<offset from the LSB>]; netlist.port_bits uses the declared index
    for p, (w, lo) in circ.nl.inputs.items():
        if lo is not None:
            for i in range(w):
                by_pi["pi_" + safe(f"{p}[{i}]")] = f"{p}[{lo + i}]"
    by_ppi = {"ppi_" + safe(f["inst"]): f["inst"] for f in circ.flops}
    pi_v, iq_v = {}, {}
    for j, nm in enumerate(ins):
        bits = 0
        for k, (iv, _) in enumerate(rows):
            if iv[j] == "1":
                bits |= 1 << k
        if nm in by_ppi:
            iq_v[by_ppi[nm]] = bits
        elif nm in by_pi:
            pi_v[by_pi[nm]] = bits
        else:
            raise KeyError(f"pattern input {nm} not in the netlist")
    for fl in circ.flops:                                       # flip-flops the model dropped: any value
        iq_v.setdefault(fl["inst"], 0)
    return pi_v, iq_v, rows, outs, m, P


def wilson(k, n, z=1.96):
    if n == 0:
        return (0.0, 0.0)
    p = k / n
    d = 1 + z * z / n
    c = p + z * z / (2 * n)
    r = z * math.sqrt(p * (1 - p) / n + z * z / (4 * n * n))
    return ((c - r) / d, (c + r) / d)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("netlist"); ap.add_argument("top"); ap.add_argument("test"); ap.add_argument("map")
    ap.add_argument("--sample", type=int, default=0); ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--json"); ap.add_argument("--check-responses", action="store_true")
    a = ap.parse_args()
    t0 = time.time()
    circ = Circuit(a.netlist, a.top)
    pi_v, iq_v, rows, outs, mp, P = read_patterns(a.test, a.map, circ)
    M = (1 << P) - 1
    circ.load(pi_v, iq_v, M)
    circ.prepare()
    res = {"netlist": a.netlist, "top": a.top, "patterns": P, "cells": len(circ.nl.cells)}
    if a.check_responses:
        by_po = {"po_" + safe(p): p for p in circ.pos}
        for p, (w, lo) in circ.nl.outputs.items():
            if lo is not None:
                for i in range(w):
                    by_po["po_" + safe(f"{p}[{i}]")] = f"{p}[{lo + i}]"
        by_ppo = {"ppo_" + safe(f["inst"]): f["inst"] for f in circ.flops}
        bad = 0
        for j, nm in enumerate(outs):
            got = circ.good[by_po[nm]] if nm in by_po else circ.good_next[by_ppo[nm]]
            for k, (_, ov) in enumerate(rows):
                if ov[j] in "01" and ((got >> k) & 1) != int(ov[j]):
                    bad += 1
        res["response_check"] = {"outputs": len(outs), "patterns": P, "mismatching_bits": bad}
        print(f"fault-free responses vs Atalanta: {len(outs)} outputs x {P} patterns, {bad} mismatching bits")
    fl = circ.faults()
    cls = {}
    for f in fl:
        cls[f[3]] = cls.get(f[3], 0) + 1
    sim = [f for f in fl if f[3] == "sim"]
    targeted = len(fl) - cls.get("clock / reset", 0)
    if a.sample and a.sample < targeted:
        rnd = random.Random(a.seed)
        pool = [f for f in fl if f[3] != "clock / reset"]
        pick = rnd.sample(pool, a.sample)
        det = sum(1 for f in pick if f[3] == "scan path" or circ.simulate_fault(f[0], f[1], f[2], M))
        lo, hi = wilson(det, len(pick))
        res.update(mode="sample", seed=a.seed, sampled=len(pick), detected=det, coverage=det / len(pick),
                   ci95=[lo, hi], population=targeted, classes=cls)
        print(f"{a.top}: sample of {len(pick)} of {targeted} targeted cell-pin faults: {det} detected = "
              f"{100 * det / len(pick):.2f} % (95 % CI {100 * lo:.2f}-{100 * hi:.2f} %), {P} patterns")
    else:
        und, red = [], []
        det = 0
        for f in sim:
            if circ.simulate_fault(f[0], f[1], f[2], M):
                det += 1
            else:
                txt = f"{f[0]}/{f[1]} sa{f[2]} ({circ.nl.cells[f[0]][0].replace('sky130_fd_sc_hd__', '')})"
                (red if circ.redundant_const(f[0], f[1], f[2]) else und).append(txt)
        scan = cls.get("scan path", 0)
        res.update(mode="all", faults=len(fl), classes=cls, detected_by_patterns=det, scan_path=scan,
                   redundant_constant=len(red), undetected=len(und), coverage=(det + scan) / targeted,
                   test_coverage=(det + scan) / (targeted - len(red)), undetected_list=und[:200],
                   redundant_list=red[:200])
        print(f"{a.top}: {len(fl)} cell-pin faults: {cls.get('clock / reset', 0)} clock / reset (not targeted), "
              f"{scan} scan path, {det} detected by {P} patterns, {len(red)} redundant (constant nets), "
              f"{len(und)} undetected; fault coverage {100 * (det + scan) / targeted:.3f} %, "
              f"test coverage {100 * (det + scan) / (targeted - len(red)):.3f} %")
    res["wall_s"] = round(time.time() - t0, 1)
    if a.json:
        json.dump(res, open(a.json, "w"), indent=1)


if __name__ == "__main__":
    main()
