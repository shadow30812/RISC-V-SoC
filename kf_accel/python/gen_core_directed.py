"""Directed command file for the kf_core block test: the failure paths (architecture.md section 7,
microcode.md section 4) and the host port's edges, on the cart-pole program at 4 lanes.

    python3 gen_core_directed.py        -> build/vectors/core_directed.txt

Every expected state still comes from kf_fixed.FixedFilter: where a case corrupts something on
purpose (a negative noise variance, a huge exponent, missing inputs), the same corruption is applied
to the model, so the RTL is compared with the model's answer, not with a hand-written one.

Cases:
  1  eight malformed programs -> BAD_PROGRAM, the step is not run (STEP_COUNT unchanged);
     the restored program runs again, which also re-checks it; a microcode write alone also forces a check
  2  TLAST on the first input word -> BAD_INPUT, the missing inputs read as 0
  3  no TLAST at all -> BAD_INPUT, the step itself is normal
  4  divergence: s <= 0 on every measurement (cause 0), a negative diagonal of P (cause 1), an exponent
     above 127 (cause 2), and one exactly at 128; DIV_CAUSE holds the first event with its matrix id
     and step count. Also a zero addend whose exponent forces the product sum to be rounded by 18 bits
     before the addition (the combine stage's product rounding, which no program of the study reaches)
  5  host writes while busy are ignored, matrix reads while busy return 0
  6  unknown host addresses answer h_err; matrix window outside a matrix reads 0, writes are ignored;
     a write to (1, 0) of an upper-stored matrix lands in (0, 1)
  7  OUT_EXP so small that the output saturates (counted in SAT_COUNT)
"""

import pathlib

import numpy as np

import kf_fixed as X
import kf_float as F
import kf_program
import kf_systems
import numerics_study as N
import uasm
from gen_core_vectors import h32, mat_addr

ROOT = pathlib.Path(__file__).resolve().parents[1]
W, LANES = 18, 4
VMAX = (1 << (W - 1)) - 1


class Gen:
    def __init__(self):
        s = self.sysm = N.system_by_name("cartpole")
        self.n, self.m, self.p = s["n"], s["m"], s["p"]
        self.r = uasm.assemble(self.n, self.m, self.p, "standard", LANES)
        self.prog = uasm.decode(self.r["words"], self.r["names"])
        self.ids = self.r["ids"]
        self.se = X.static_exponents(X.profile(s, "joseph"), W, consts=F.constants(s).keys())
        self.L = []
        self.steps = 0              # STEP_COUNT of the RTL
        self.sat = 0                # SAT_COUNT since the last K
        self.out_exp = self.se["x"]
        self.truth = [(u.copy(), z.copy()) for _, _, u, z in kf_systems.simulate(s, [7], 40)]
        self.t = 0
        self.cyc = kf_program.cost_rtl(self.prog, self.n, self.m, self.p, LANES)

    def new_model(self):
        x0 = kf_systems.initial_estimate(self.sysm, [7])
        return X.FixedFilter(self.sysm, x0, X.Format(W, "bfp", "even", "standard", "upper", self.se), prog=self.prog)

    def emit(self, *a):
        self.L.append(" ".join(str(x) for x in a))

    def load_program(self, words=None, desc=None):
        words = words if words is not None else self.r["words"]
        desc = desc if desc is not None else self.r["desc"]
        for i in range(32):
            self.emit("W", f"{0x40 + i:03x}", h32(desc[i]))
        for a in range(64):
            self.emit("W", f"{0x80 + a:03x}", h32(words[a] if a < len(words) else 0))

    def load_state(self, fx):
        for k in fx.mant:
            if k not in self.ids:
                continue
            self.emit("W", f"{0x60 + self.ids[k]:03x}", h32(fx.exp[k][0]))
            for i in range(fx.mant[k].shape[1]):
                for c in range(fx.mant[k].shape[2]):
                    self.emit("W", f"{mat_addr(self.ids[k], i, c):03x}", h32(fx.mant[k][0, i, c]))
        for k in [o[1] for o in self.prog if o[0] == "input"]:
            self.emit("W", f"{0x60 + self.ids[k]:03x}", h32(self.se[k]))

    def check_state(self, fx):
        for k in fx.mant:
            if k not in self.ids:
                continue
            self.emit("R", f"{0x60 + self.ids[k]:03x}", h32(fx.exp[k][0]))
            for i in range(fx.mant[k].shape[1]):
                for c in range(fx.mant[k].shape[2]):
                    self.emit("R", f"{mat_addr(self.ids[k], i, c):03x}", h32(fx.mant[k][0, i, c]))
        self.emit("C", h32(self.sat + int(fx.sat_count[0])), int(fx.div_flag[0]))

    def step(self, fx, cmd="S", tlast="normal", z_zero=False):
        """one model step and the RTL commands for it; returns nothing, updates the expected counters"""
        u, z = self.truth[self.t]
        self.t += 1
        if z_zero:
            z = np.zeros_like(z)
        um, _ = X.quantize(u.reshape(1, -1, 1), np.full(1, self.se["u"]), W)
        zm = [X.quantize(z[:, i].reshape(1, 1, 1), np.full(1, self.se[f"z{i}"]), W)[0] for i in range(self.m)]
        words = []
        for k in [o[1] for o in self.prog if o[0] == "input"]:
            words += [int(v) for v in (um if k == "u" else zm[int(k[1:])]).reshape(-1)]
        if tlast == "early":          # only the first word, with TLAST
            self.emit("U", h32(words[0]), 1)
        else:
            for q, v in enumerate(words):
                self.emit("U", h32(v), int(q == len(words) - 1 and tlast == "normal"))
        sat0 = int(fx.sat_count[0])
        fx.step(u, z)
        ow, osat = fx.output("x", self.out_exp)
        self.sat += int(np.sum(osat))
        for q, v in enumerate(ow[0].reshape(-1)):
            self.emit("O", h32(v), int(q == self.n - 1))
        self.emit(cmd)
        if cmd == "S":
            self.emit("Y", self.cyc)
        self.steps += 1
        return sat0

    def clear(self, fx):
        self.emit("K")
        self.sat = -int(fx.sat_count[0])

    def div_cause_word(self, fx, step):
        cause, name = fx.div_first[0]
        return f"{((step & 0xFFFF) << 16) | (self.ids[name] << 8) | cause:08x}"


def main():
    g = Gen()
    e = g.emit
    fx = g.new_model()
    e("#", "directed: load, two normal steps")
    g.clear(fx)
    e("X", g.out_exp)
    g.load_program()
    g.load_state(fx)
    for _ in range(2):
        g.step(fx)
        g.check_state(fx)
    e("N", g.steps)

    # ---- 1. malformed programs
    words, desc = list(g.r["words"]), list(g.r["desc"])
    ids = g.ids
    gemm_at = next(i for i, o in enumerate(g.prog) if o[0] == "gemm")
    sym_at = next(i for i, o in enumerate(g.prog) if o[0] == "gemm" and o[8])
    in_at = next(i for i, o in enumerate(g.prog) if o[0] == "input")
    bad = []
    w = list(words); w[3] = 0x7000_0000; bad.append(("illegal op 7", w, desc))
    w = list(words); w[gemm_at] = (w[gemm_at] & ~(0x1F << 12)) | (ids["Q"] << 12); bad.append(("dimension mismatch", w, desc))
    w = list(words); w[len(g.prog):] = [(4 << 28) | (ids["x"] << 18)] * (64 - len(g.prog)); bad.append(("no HALT", w, desc))
    d = list(desc); d[ids["P"]] = (d[ids["P"]] & ~(0x3FF << 22)) | (255 << 22); bad.append(("descriptor past the bank", words, d))
    w = list(words); w[gemm_at] = (w[gemm_at] & ~(0x1F << 23)) | (((w[gemm_at] >> 18) & 0x1F) << 23)
    bad.append(("dst equals a", w, desc))
    d = list(desc); dst = (words[sym_at] >> 23) & 0x1F; d[dst] &= ~(1 << 15); bad.append(("sym into a full matrix", words, d))
    d = list(desc); d[(words[in_at] >> 23) & 0x1F] &= ~(1 << 13); bad.append(("IN into a non-static matrix", words, d))
    # tx = ph . x: the result's shape (4 x 1) still fits, only the inner dimension (1 against 4) is wrong
    w = list(words); w[gemm_at] = (w[gemm_at] & ~(0x1F << 18)) | (ids["ph"] << 18); bad.append(("inner dimension", w, desc))
    # Phase 7: the remaining conditions of kf_core's word_ok (findings N22)
    add_at = next(i for i, o in enumerate(g.prog) if o[0] == "gemm" and o[6] is not None)
    rc_at = next(i for i, o in enumerate(g.prog) if o[0] == "recip")
    out_at = next(i for i, o in enumerate(g.prog) if o[0] == "output")
    unused = next(i for i in range(32) if not desc[i] >> 12 & 1)
    w = list(words); w[sym_at] &= ~(1 << 3); bad.append(("non-sym GEMM into an upper matrix", w, desc))
    w = list(words); w[gemm_at] |= 1 << 17; bad.append(("ta set", w, desc))
    # B: only ever operand a (A is also operand b of A P A^T, whose check would catch it instead)
    d = list(desc); d[ids["B"]] &= ~(1 << 12); bad.append(("operand a's descriptor not valid", words, d))
    w = list(words); w[add_at] = (w[add_at] & ~(0x1F << 6)) | (ids["P"] << 6); bad.append(("addend shape", w, desc))
    w = list(words); w[gemm_at] = (w[gemm_at] & ~(0x1F << 23)) | (((w[gemm_at] >> 12) & 0x1F) << 23)
    bad.append(("dst equals b", w, desc))
    w = list(words); w[rc_at] = (w[rc_at] & ~(0x1F << 18)) | (ids["x"] << 18); bad.append(("RECIP of a vector", w, desc))
    d = list(desc); d[(words[in_at] >> 23) & 0x1F] |= 1 << 15; bad.append(("IN into an upper matrix", words, d))
    w = list(words); w[out_at] = (w[out_at] & ~(0x1F << 18)) | (unused << 18); bad.append(("OUT of an unused id", w, desc))
    for name, w, d in bad:
        e("#", "bad program:", name)
        g.load_program(w, d)
        e("G")
        e("P", 1)
        e("N", g.steps)
        g.clear(fx)
    e("#", "restored program runs (and is checked again)")
    g.load_program()
    g.step(fx)
    g.check_state(fx)
    e("P", 0)
    e("#", "a microcode write alone (no descriptor write) forces a new check")
    e("W", "083", "70000000")
    e("G")
    e("P", 1)
    e("N", g.steps)
    g.clear(fx)
    e("W", "083", h32(g.r["words"][3]))
    g.step(fx)
    g.check_state(fx)
    e("P", 0)

    # ---- 2, 3. TLAST
    e("#", "TLAST on the first word: the rest of the inputs read as 0")
    g.step(fx, cmd="G", tlast="early", z_zero=True)
    e("B", 1)
    g.check_state(fx)
    g.clear(fx)
    e("#", "no TLAST")
    g.step(fx, cmd="G", tlast="none")
    e("B", 1)
    g.check_state(fx)
    g.clear(fx)

    # ---- 4. divergence causes, each from a fresh model state
    cases = []

    def neg_r(f):                 # P = 0 and Q = 0, r0 < 0: s = r0 < 0
        f.mant["P"][:] = 0
        f.mant["Q"][:] = 0
        f.mant["r0"][:] = -1000
        f.mant["r1"][:] = -1000

    def neg_diag(f):              # P = 0, Q with a negative diagonal: P = Q after the predict; then
        f.mant["P"][:] = 0        # r0 < 0 adds a second, different event (DIV_CAUSE must keep the first)
        f.mant["Q"][:] = 0
        f.mant["Q"][0, 1, 1] = -VMAX
        f.mant["r0"][:] = -1000

    def exp_over(f):              # A's exponent 127: the first product's exponent leaves the register
        f.exp["A"][:] = 127
    def first_gemm_bmax(f):
        o = next(o for o in g.prog if o[0] == "gemm")
        acc = np.matmul(f.mant[o[2]], f.mant[o[4]])
        return o, int(X.blen(acc).max())

    def exp_over_by_one(f):       # the first GEMM's new exponent is exactly 128
        o, bm = first_gemm_bmax(f)
        f.exp[o[2]][:] = 100
        f.exp[o[4]][:] = 128 - (bm - (W - 1)) - 100
        assert -128 <= f.exp[o[4]][0] <= 127

    def addend_dominates(f):      # P = Q + AP . A^T with Q = 0 at an exponent 18 above the alignment cap:
        # the product sum is rounded by 18 bits in the combine stage and, with nothing left to add, that
        # rounding is the result's own LSB (a nonzero Q would hide it 21 bits below the result's precision)
        f.mant["Q"][:] = 0
        probe = g.new_model()
        probe.mant["Q"][:] = 0
        seen = {}
        orig = probe._gemm

        def spy(o):
            if o[1] == "P" and o[6] == "Q":
                seen["ea"] = int(probe.exp[o[2]][0] + probe.exp[o[4]][0])
            orig(o)
        probe._gemm = spy
        probe.step(*g.truth[g.t])
        f.exp["Q"][:] = seen["ea"] + (W + 3) + 18
    cases = [("s <= 0", neg_r), ("negative diagonal", neg_diag), ("exponent overflow", exp_over),
             ("exponent overflow by exactly one", exp_over_by_one), ("a zero addend 18 bits above the alignment cap", addend_dominates)]
    for name, corrupt in cases:
        e("#", "divergence:", name)
        f2 = g.new_model()
        corrupt(f2)
        g.clear(f2)
        g.load_state(f2)
        at = g.steps
        g.step(f2, cmd="G")
        g.check_state(f2)
        if f2.div_first[0] is not None:
            e("D", g.div_cause_word(f2, at))
        else:
            e("C", h32(g.sat + int(f2.sat_count[0])), 0)
        e("K")
        e("D", "00000000")

    # ---- 5. host access while busy, then 6, 7 on a normal state
    e("#", "host writes while busy are ignored, matrix reads return 0")
    fx = g.new_model()
    g.clear(fx)
    g.load_program()
    g.load_state(fx)
    g.step(fx, cmd=f"Z {mat_addr(ids['x'], 0, 0):03x}")
    g.check_state(fx)
    e("R", "080", h32(g.r["words"][0]))
    e("R", "040", h32(g.r["desc"][0]))

    e("#", "unknown addresses and the matrix window's edges")
    e("E", "010", 1)                                                     # below DESC (byte 0x040)
    e("E", "03f", 1)
    e("E", "0c0", 1)
    e("E", "7ff", 1)
    e("E", "040", 0)
    e("E", f"{mat_addr(ids['x'], 0, 0):03x}", 0)
    e("R", f"{mat_addr(ids['x'], 4, 0):03x}", h32(0))                   # row past the matrix
    e("R", f"{mat_addr(ids['x'], 0, 1):03x}", h32(0))                   # column past the matrix
    e("R", f"{mat_addr(31, 0, 0):03x}", h32(0))                          # an unused id
    e("W", f"{mat_addr(ids['x'], 5, 0):03x}", h32(12345))                # ignored
    e("W", f"{mat_addr(ids['P'], 1, 0):03x}", h32(-777))                 # lands in (0, 1)
    e("R", f"{mat_addr(ids['P'], 0, 1):03x}", h32(-777))
    fx.mant["P"][0, 0, 1] = fx.mant["P"][0, 1, 0] = -777
    g.check_state(fx)

    e("#", "OUT_EXP 12 below x's exponent: the output saturates")
    g.out_exp = int(fx.exp["x"][0]) - 12
    e("X", g.out_exp)
    g.step(fx)
    g.check_state(fx)
    e("N", g.steps)

    out = ROOT / "build" / "vectors" / "core_directed.txt"
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text("\n".join(g.L) + "\n")
    print(out.name, len(g.L), "commands")


if __name__ == "__main__":
    main()
