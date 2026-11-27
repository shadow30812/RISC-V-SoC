"""Command files for the kf_core block test (tb/unit/tb_kf_core.sv).

    python3 gen_core_vectors.py [--lanes 4] [--seeds 3] [--steps 25] [--systems a,b]
        -> build/vectors/core_<system>_l<lanes>.txt

The program is assembled by uasm.py, decoded back, and that decoded list is what
kf_fixed.FixedFilter runs (plan section 4.3: the RTL and the model execute the same
microcode). Per seed the file loads descriptors, microcode, exponents and the initial
matrices through the host port, then for every step: the input words, start, the
expected output words, every matrix the model holds (mantissas and exponents, read back
through the host port) and the saturation / divergence counters.

Commands (one per line, hex without 0x):
    K                    clear SAT_COUNT and the sticky flags
    X <out_exp>          set OUT_EXP (decimal)
    W <addr> <data>      host write (word address)
    R <addr> <data>      host read, compare
    U <data> <last>      queue an s_axis word
    O <data> <last>      expect an m_axis word (listed before the S that produces it)
    S                    start one step and wait for done
    C <sat> <div>        compare SAT_COUNT and DIVERGED
    Y <cycles>           compare CYCLES_LAST_STEP with kf_program.cost_rtl (checked only with +stall=0)
"""

import argparse
import pathlib

import numpy as np

import kf_fixed as X
import kf_float as F
import kf_program
import kf_systems
import numerics_study as N
import uasm

ROOT = pathlib.Path(__file__).resolve().parents[1]
W = 18


def h32(v):
    return f"{int(v) & 0xFFFFFFFF:08x}"


def mat_addr(i_d, i, k):
    return 0x800 + i_d * 64 + i * 8 + k


def gen(name, lanes, seeds, steps, form="standard", w=W):
    s = N.system_by_name(name)
    n, m, p = s["n"], s["m"], s["p"]
    r = uasm.assemble(n, m, p, form, lanes)
    prog = uasm.decode(r["words"], r["names"])
    cyc = kf_program.cost_rtl(prog, n, m, p, lanes, w=w)
    ids = r["ids"]
    sd = list(range(seeds))
    x0 = kf_systems.initial_estimate(s, sd)
    maxabs = X.profile(s, "joseph")
    se = X.static_exponents(maxabs, w, consts=F.constants(s).keys())
    fx = X.FixedFilter(s, x0, X.Format(w, "bfp", "even", form, "upper", se), prog=prog)
    out_exp = se["x"]
    truth = [(u.copy(), z.copy()) for _, _, u, z in kf_systems.simulate(s, sd, steps)]
    inputs = [o[1] for o in prog if o[0] == "input"]
    L = []
    out_sat = np.zeros(seeds, np.int64)
    # the state before step 0 for each seed: written through the host port
    init = {k: (fx.mant[k].copy(), fx.exp[k].copy()) for k in fx.mant}
    expect = []                       # per step: (words, state, sat, div), all seeds
    for t, (u, z) in enumerate(truth):
        um, _ = X.quantize(u.reshape(seeds, -1, 1), np.full(seeds, se["u"]), w)
        zm = [X.quantize(z[:, i].reshape(seeds, 1, 1), np.full(seeds, se[f"z{i}"]), w)[0] for i in range(m)]
        fx.step(u, z)
        ow, osat = fx.output("x", out_exp)
        out_sat += np.sum(osat, axis=(1, 2))
        state = {k: (fx.mant[k].copy(), fx.exp[k].copy()) for k in fx.mant}
        expect.append((um, zm, ow, state, fx.sat_count + out_sat, fx.div_flag.copy()))
    for j in range(seeds):
        L.append(f"# {name} lanes {lanes} seed {j}")
        L.append("K")
        L.append(f"X {out_exp}")
        for i_d in range(32):
            L.append(f"W {0x40 + i_d:03x} {h32(r['desc'][i_d])}")
        for a in range(64):
            L.append(f"W {0x80 + a:03x} {h32(r['words'][a] if a < len(r['words']) else 0)}")
        for k, (mm, ee) in init.items():
            if k not in ids:
                continue
            L.append(f"W {0x60 + ids[k]:03x} {h32(ee[j])}")
            for i in range(mm.shape[1]):
                for c in range(mm.shape[2]):
                    L.append(f"W {mat_addr(ids[k], i, c):03x} {h32(mm[j, i, c])}")
        for k in inputs:                      # input exponents are static
            L.append(f"W {0x60 + ids[k]:03x} {h32(se[k])}")
        for t, (um, zm, ow, state, sat, div) in enumerate(expect):
            words = []
            for k in inputs:
                v = um[j] if k == "u" else zm[int(k[1:])][j]
                words += [int(x) for x in v.reshape(-1)]
            for q, v in enumerate(words):
                L.append(f"U {h32(v)} {int(q == len(words) - 1)}")
            xw = ow[j].reshape(-1)
            for q, v in enumerate(xw):        # expected before the start: the words come during the step
                L.append(f"O {h32(v)} {int(q == len(xw) - 1)}")
            L.append("S")
            L.append(f"Y {cyc}")
            for k, (mm, ee) in state.items():
                if k not in ids:
                    continue
                L.append(f"R {0x60 + ids[k]:03x} {h32(ee[j])}")
                for i in range(mm.shape[1]):
                    for c in range(mm.shape[2]):
                        L.append(f"R {mat_addr(ids[k], i, c):03x} {h32(mm[j, i, c])}")
            L.append(f"C {h32(sat[j])} {int(div[j])}")
    out = ROOT / "build" / "vectors" / (f"core_{name}_l{lanes}" + ("" if w == W else f"_w{w}")
                                        + ("" if form == "standard" else f"_{form}") + ".txt")
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text("\n".join(L) + "\n")
    return out, r["bank_depth"]


def gen_batch(name, lanes, seeds, steps):
    """kf_top only: per seed the register-map checks (T), the loads, every step's inputs and outputs
    queued at once and run in BATCH mode (A <steps>), then the state after the last step"""
    f, depth = gen(name, lanes, seeds, steps)
    res, seed_lines = [], []
    for line in f.read_text().splitlines():
        if line.startswith("# ") and seed_lines:
            res += _batch_seed(seed_lines, steps)
            seed_lines = []
        seed_lines.append(line)
    res += _batch_seed(seed_lines, steps)
    dst = f.with_name(f"core_batch_{name}_l{lanes}.txt")
    dst.write_text("\n".join(res) + "\n")
    return dst, depth


def _batch_seed(lines, steps):
    """one seed of a normal command file -> its BATCH form"""
    head = [l for l in lines if l[0] in "#KXW"]
    io = [l for l in lines if l[0] in "UO"]
    checks, cur = [], []
    for l in lines:
        if l[0] in "RC":
            cur.append(l)
            if l[0] == "C":
                checks, cur = cur, []
    return head[:1] + ["T"] + head[1:] + io + [f"A {steps}"] + checks


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--lanes", type=int, default=4)
    ap.add_argument("--seeds", type=int, default=3)
    ap.add_argument("--steps", type=int, default=25)
    ap.add_argument("--systems", default="")
    ap.add_argument("--batch", action="store_true", help="kf_top BATCH-mode files instead")
    ap.add_argument("--w", type=int, default=W, help="mantissa width (W = 22 is the documented runner-up)")
    ap.add_argument("--form", default="standard", help="update form of the program (joseph: same hardware, other microcode)")
    a = ap.parse_args()
    names = [s["name"] for s in kf_systems.all_systems() + kf_systems.probe_systems()]
    if a.systems:
        names = [x for x in names if x in a.systems.split(",")]
    for nm in names:
        f, depth = gen_batch(nm, a.lanes, a.seeds, a.steps) if a.batch else gen(nm, a.lanes, a.seeds, a.steps, form=a.form, w=a.w)
        print(f"{f.name}: bank depth {depth}")


if __name__ == "__main__":
    main()
