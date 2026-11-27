"""Random-operation command files for the kf_core block test: every operation shape the engine accepts.

    python3 gen_core_random.py [--lanes 4] [--seed 1] [--w 18]
        -> build/vectors/core_random_l<lanes>[_w<W>].txt

The filter programs use a handful of shapes (n x n, n x 1, 1 x n, 1 x 1 for one n per system). This
file covers the rest. Every GEMM combination

    rows r, cols c, inner k in 1..8   x   tb in {0, 1}   x   addend or not   x   neg or not

appears once (4096 operations), and every sym operation (r = c, dst UPPER) with the same options
once more (512), in a shuffled order, packed into programs of at most 32 matrices that fit the banks
(microcode.md section 4, rule 8). Between them, at random: RECIP (sources that include 0 and
negatives, divergence cause 0), IN (1..8 x 1..8 STATIC matrices, the last one with TLAST) and OUT
(any matrix, OUT_EXP near its exponent or far below it, so the output saturates).

Operands are new matrices or earlier results (so an operation reads what the one before it wrote);
square operands and addends are UPPER-stored at random, so reflected reads meet transposed reads;
dst is updated in place through the addend at random. Mantissas are uniform over the full range,
small, sparse, or the extremes (+VMAX, -2^(W-1), 0, +-1); exponents are mostly moderate and
sometimes anywhere in -128..127, which reaches exponent underflow and overflow (divergence cause 2).
Random square results carry CHKDIAG (divergence cause 1).

The expected values come from kf_fixed.FixedFilter's own _gemm / _recip / output, run on the
program decoded from the microcode words (uasm.decode), one seed. So the RTL is checked against the
same arithmetic as in the filter benches, on shapes no filter step uses. Commands: see
gen_core_vectors.py; per program also D (DIV_CAUSE) and, at the end, N (STEP_COUNT).
"""

import argparse
import pathlib
import random

import numpy as np

import kf_fixed as X
import kf_program
import uasm
from gen_core_vectors import h32, mat_addr

ROOT = pathlib.Path(__file__).resolve().parents[1]
DEPTH = {1: 1024, 2: 512, 4: 256, 8: 128}       # the regression's bank depth per lane count
MAX_OPS = 60                                     # of the 64 microcode words: room for an OUT and HALT


def gemm_combos():
    """(r, c, k, tb, has_add, neg, sym): every legal GEMM shape and option"""
    out = []
    for r in range(1, 9):
        for c in range(1, 9):
            for k in range(1, 9):
                for tb in (False, True):
                    for add in (False, True):
                        for neg in (False, True):
                            out.append((r, c, k, tb, add, neg, False))
                            if r == c:
                                out.append((r, c, k, tb, add, neg, True))
    return out


class Program:
    """one program under construction: its matrices (shape, storage, initial value) and operations"""

    def __init__(self, rng, nrng, lanes, depth, w):
        self.rng, self.nrng, self.lanes, self.depth, self.w = rng, nrng, lanes, depth, w
        self.mats = {}          # name -> {"shape", "upper", "chkdiag", "static", "mant", "exp"}
        self.ops = []
        self.words = 0          # per-bank words in use
        self.n_in = self.n_out = 0
        self.combos = []

    # ------------------------------------------------------------ matrices
    def _bank_words(self, shape):
        return -(-shape[0] // self.lanes) * shape[1]

    def _value(self, shape, upper, kind="any"):
        lim = 1 << (self.w - 1)
        g = self.nrng
        style = self.rng.choice(("full", "full", "small", "sparse", "edge")) if kind == "any" else kind
        if style == "full":
            v = g.integers(-lim, lim, shape)
        elif style == "small":
            v = g.integers(-16, 17, shape)
        elif style == "sparse":
            v = g.integers(-lim, lim, shape) * (g.random(shape) < 0.3)
        elif style == "edge":
            v = g.choice(np.array([lim - 1, -lim, 0, 1, -1, lim - 2, -lim + 1]), shape)
        else:                   # "recip": a 1 x 1 source, often <= 0
            v = np.array([[self.rng.choice((0, -1, 1, -lim, lim - 1, int(g.integers(-lim, lim)),
                                            int(g.integers(1, lim)), int(g.integers(1, lim))))]])
            v = v.reshape(shape)
        if upper:
            v = np.triu(v) + np.triu(v, 1).T
        e = self.rng.randint(-128, 127) if self.rng.random() < 0.1 else self.rng.randint(-40, 5)
        return v.astype(np.int64).reshape((1,) + shape), np.array([e], np.int64)

    def _spec(self, shape, upper, chkdiag=False, static=False, kind="any"):
        m, e = self._value(shape, upper, kind)
        return {"shape": shape, "upper": upper, "chkdiag": chkdiag, "static": static, "mant": m, "exp": e}

    def _pick(self, shape, exclude, new, upper=None, dst=False, reuse=0.4, kind="any"):
        """an existing matrix of this shape (not in exclude) or a new one, appended to new.
        upper: None = either storage, True / False = that one. dst: not an IN target (STATIC)."""
        cands = [n for n, m in list(self.mats.items()) + [(x[0], x[1]) for x in new]
                 if m["shape"] == shape and n not in exclude and (upper is None or m["upper"] == upper)
                 and not (dst and m["static"])]
        if cands and self.rng.random() < reuse:
            return self.rng.choice(cands)
        sq = shape[0] == shape[1]
        up = (sq and self.rng.random() < 0.3) if upper is None else upper
        chk = dst and sq and self.rng.random() < 0.3
        name = f"m{len(self.mats) + len(new)}"
        new.append((name, self._spec(shape, up, chk, kind=kind)))
        return name

    def _commit(self, new, ops):
        if len(self.mats) + len(new) > uasm.N_IDS or len(self.ops) + len(ops) > MAX_OPS:
            return False
        if self.words + sum(self._bank_words(s["shape"]) for _, s in new) > self.depth:
            return False
        for n, s in new:
            self.mats[n] = s
            self.words += self._bank_words(s["shape"])
        self.ops += ops
        return True

    # ------------------------------------------------------------ operations
    def add_gemm(self, cb):
        r, c, k, tb, has_add, neg, sym = cb
        new = []
        a = self._pick((r, k), set(), new)
        b = self._pick((c, k) if tb else (k, c), set(), new)
        add = None
        inplace = has_add and self.rng.random() < 0.3
        if has_add:
            # in place, add is dst: UPPER exactly when sym (rules 2 and 6); otherwise either storage
            add = self._pick((r, c), {a, b}, new, upper=sym if inplace else None, dst=inplace)
        dst = add if inplace else self._pick((r, c), {a, b}, new, upper=sym, dst=True, reuse=0.25)
        ok = self._commit(new, [("gemm", dst, a, False, b, tb, add, neg, sym)])
        if ok:
            self.combos.append(cb)
        return ok

    def add_recip(self):
        new = []
        src = self._pick((1, 1), set(), new, kind="recip", reuse=0.5)
        dst = self._pick((1, 1), {src}, new, upper=False, dst=True, reuse=0.3)
        return self._commit(new, [("recip", dst, src)])

    def add_input(self):
        shape = (self.rng.randint(1, 8), self.rng.randint(1, 8))
        name = f"m{len(self.mats)}"
        if self._commit([(name, self._spec(shape, False, static=True))], [("input", name)]):
            self.n_in += 1
            return True
        return False

    def add_output(self):
        if not self.mats or len(self.ops) >= MAX_OPS + 2:
            return False
        self.ops.append(("output", self.rng.choice(sorted(self.mats))))
        self.n_out += 1
        return True

    # ------------------------------------------------------------ assembly, model, commands
    def assemble(self):
        names = list(self.mats)
        ids = {x: i for i, x in enumerate(names)}
        desc, base = [0] * uasm.N_IDS, 0
        for x in names:
            m = self.mats[x]
            desc[ids[x]] = uasm.desc_word(*m["shape"], base, m["upper"], m["chkdiag"], m["static"])
            base += self._bank_words(m["shape"])
        last_in = [o for o in self.ops if o[0] == "input"][-1:] or [None]
        words = [uasm.encode_op(o, ids, last=o is last_in[0])[0] for o in self.ops] + [uasm.OPS["halt"] << 28]
        prog = uasm.decode(words, names)
        assert prog == self.ops, "encode -> decode"
        return words, desc, names, ids, prog

    def emit(self, L, steps):
        """the commands of this program; returns the number of steps it adds (1)"""
        words, desc, names, ids, prog = self.assemble()
        sh = {x: m["shape"] for x, m in self.mats.items()}
        # the model: a FixedFilter with these matrices instead of a filter's
        fx = object.__new__(X.FixedFilter)
        fx.fmt = X.Format(self.w, "bfp", "even", "standard", "upper")
        fx.S, fx.in_sat, fx.prog = 1, 0, prog
        fx.mant = {x: m["mant"].copy() for x, m in self.mats.items()}
        fx.exp = {x: m["exp"].copy() for x, m in self.mats.items()}
        fx.sat_count, fx.div_flag, fx.div_first = np.zeros(1, np.int64), np.zeros(1, bool), [None]
        fx.chkdiag = {x for x, m in self.mats.items() if m["chkdiag"]}
        in_words, out_words, out_exp, out_sat = [], [], None, 0
        for o in prog:
            if o[0] == "gemm":
                fx._gemm(o)
            elif o[0] == "recip":
                fx._recip(o)
            elif o[0] == "input":
                v = self._value(sh[o[1]], False)[0]
                fx.mant[o[1]] = v
                in_words += [int(t) for t in v.reshape(-1)]
            else:
                if out_exp is None:     # near the first output's exponent, sometimes far below it
                    e = int(fx.exp[o[1]][0])
                    out_exp = max(-128, min(127, e + (self.rng.randint(-3, 3) if self.rng.random() < 0.8
                                                      else -self.rng.randint(8, 30))))
                ow, osat = fx.output(o[1], out_exp)
                out_sat += int(np.sum(osat))
                fl = [int(t) for t in ow.reshape(-1)]
                out_words += [(v, int(q == len(fl) - 1)) for q, v in enumerate(fl)]   # TLAST ends each OUT
        cyc = kf_program.cost_rtl(prog, 0, 0, 0, self.lanes, w=self.w, sh=sh)
        L.append(f"# program {steps}: {len(prog)} operations, {len(names)} matrices, "
                 f"{self.words} words per bank, {cyc} cycles")
        L.append("K")
        L.append(f"X {out_exp if out_exp is not None else 0}")
        for i in range(uasm.N_IDS):
            L.append(f"W {0x40 + i:03x} {h32(desc[i])}")
        for i in range(uasm.UCODE_WORDS):
            L.append(f"W {0x80 + i:03x} {h32(words[i] if i < len(words) else 0)}")
        for x, m in self.mats.items():
            L.append(f"W {0x60 + ids[x]:03x} {h32(m['exp'][0])}")
            for i in range(m["shape"][0]):
                for j in range(m["shape"][1]):
                    L.append(f"W {mat_addr(ids[x], i, j):03x} {h32(m['mant'][0, i, j])}")
        for q, v in enumerate(in_words):
            L.append(f"U {h32(v)} {int(q == len(in_words) - 1)}")
        for v, last in out_words:
            L.append(f"O {h32(v)} {last}")
        L.append("S")
        L.append(f"Y {cyc}")
        for x in names:
            L.append(f"R {0x60 + ids[x]:03x} {h32(fx.exp[x][0])}")
            for i in range(sh[x][0]):
                for j in range(sh[x][1]):
                    L.append(f"R {mat_addr(ids[x], i, j):03x} {h32(fx.mant[x][0, i, j])}")
        L.append(f"C {h32(int(fx.sat_count[0]) + out_sat)} {int(fx.div_flag[0])}")
        if fx.div_first[0] is None:
            L.append("D 00000000")
        else:
            cause, name = fx.div_first[0]
            L.append(f"D {((steps & 0xFFFF) << 16) | (ids[name] << 8) | cause:08x}")
        return {"ops": len(prog), "gemm": len(self.combos), "div": int(fx.div_flag[0]),
                "cause": None if fx.div_first[0] is None else fx.div_first[0][0], "sat": int(fx.sat_count[0]) + out_sat}


def gen(lanes, seed=1, w=18):
    rng = random.Random(seed * 1000 + lanes)
    nrng = np.random.default_rng(seed * 1000 + lanes)
    todo = gemm_combos()
    rng.shuffle(todo)
    L, stats, steps = [f"# random operations, {lanes} lanes, W {w}, seed {seed}"], [], 0
    p = Program(rng, nrng, lanes, DEPTH[lanes], w)

    def flush():
        nonlocal p, steps
        if p.ops:
            if p.n_out == 0:
                p.add_output()
            stats.append(p.emit(L, steps))
            steps += 1
        p = Program(rng, nrng, lanes, DEPTH[lanes], w)

    for cb in todo:
        if rng.random() < 0.15:
            p.add_recip()
        if p.n_in < 3 and rng.random() < 0.06:
            p.add_input()
        if p.n_out < 4 and rng.random() < 0.08:
            p.add_output()
        if not p.add_gemm(cb):
            flush()
            assert p.add_gemm(cb), cb
    flush()
    L.append(f"N {steps}")
    out = ROOT / "build" / "vectors" / (f"core_random_l{lanes}" + ("" if w == 18 else f"_w{w}") + ".txt")
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text("\n".join(L) + "\n")
    return out, stats


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--lanes", type=int, nargs="+", default=[4])
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--w", type=int, default=18)
    a = ap.parse_args()
    for lanes in a.lanes:
        out, st = gen(lanes, a.seed, a.w)
        causes = [s["cause"] for s in st if s["cause"] is not None]
        print(f"{out.name}: {len(st)} programs, {sum(s['ops'] for s in st)} operations, "
              f"{sum(s['gemm'] for s in st)} GEMM combinations, diverged {sum(s['div'] for s in st)} "
              f"(causes 0/1/2: {causes.count(0)}/{causes.count(1)}/{causes.count(2)}), "
              f"saturating programs {sum(s['sat'] > 0 for s in st)}")


if __name__ == "__main__":
    main()
