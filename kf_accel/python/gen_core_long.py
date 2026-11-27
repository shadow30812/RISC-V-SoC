"""Long-run command files for the kf_core block test: >= 10^6 filter steps compared with the model.

    python3 gen_core_long.py [--seeds 10] [--steps 8400] [--systems a,b]
        -> build/vectors/core_long_<system>_l<lanes>.txt

The normal block-test files (gen_core_vectors.py) read every matrix back after every step, which
costs hundreds of command lines per step and caps them at tens of steps per seed. Here each step is
the input words, the expected output words, a start, one H line and one C line:

    H <hash>   the testbench reads every valid descriptor's exponent and elements through the host
               port (id order, row-major) and compares their FNV-1a hash over 32-bit words with the
               model's (tb_kf_core.sv state_hash). A difference in one word always changes the hash
               (h -> (h ^ w) * prime mod 2^32 is a bijection in w and in h); several differing
               words collide with probability about 2^-32.
    C          SAT_COUNT and DIVERGED, as in the other files

so the whole state is still compared after every step. At the end of each seed every matrix is also
read back word by word (R) and STEP_COUNT is checked (N). The lane count rotates over the systems
(system i at LANES 1, 2, 4, 8 for i mod 4), so every bank layout runs long programs.

Default size: 12 systems x 10 seeds x 8400 steps = 1,008,000 steps (plan: >= 10^6).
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
from gen_core_vectors import h32, mat_addr

ROOT = pathlib.Path(__file__).resolve().parents[1]
W = 18
SYSTEMS = ("cartpole", "pwm_dac", "rand_n2_nominal", "rand_n3_nominal", "rand_n4_nominal", "rand_n6_nominal",
           "rand_n8_nominal", "rand_n4_q_small", "rand_n4_q_large", "rand_n4_light", "rand_n6_ill_p0",
           "rand_n6_nonnormal")
LANES = (1, 2, 4, 8)
FNV_OFFSET, FNV_PRIME = 0x811C9DC5, 16777619


def state_hash(fx, names):
    """FNV-1a over 32-bit words of every matrix in id order: exponent, then elements row-major; one per seed"""
    h = np.full(fx.S, FNV_OFFSET, np.uint64)
    for k in names:
        cols = [fx.exp[k].astype(np.int64)] + [fx.mant[k][:, i, c].astype(np.int64)
                                               for i in range(fx.mant[k].shape[1]) for c in range(fx.mant[k].shape[2])]
        for v in cols:
            h = ((h ^ (v.astype(np.uint64) & np.uint64(0xFFFFFFFF))) * np.uint64(FNV_PRIME)) & np.uint64(0xFFFFFFFF)
    return h


def gen(name, lanes, seeds, steps, w=W):
    s = N.system_by_name(name)
    n, m, p = s["n"], s["m"], s["p"]
    r = uasm.assemble(n, m, p, "standard", lanes)
    prog = uasm.decode(r["words"], r["names"])
    ids, names = r["ids"], r["names"]
    sd = list(range(100, 100 + seeds))                 # not the seeds of the short files
    x0 = kf_systems.initial_estimate(s, sd)
    se = X.static_exponents(X.profile(s, "joseph"), w, consts=F.constants(s).keys())
    fx = X.FixedFilter(s, x0, X.Format(w, "bfp", "even", "standard", "upper", se), prog=prog)
    out_exp = se["x"]
    inputs = [o[1] for o in prog if o[0] == "input"]
    init = {k: (fx.mant[k].copy(), fx.exp[k].copy()) for k in fx.mant if k in ids}
    per_step = []          # (input words (S, nw), output words (S, n), hash (S,), sat (S,), div (S,))
    out_sat = np.zeros(seeds, np.int64)
    for u, z in ((u, z) for _, _, u, z in kf_systems.simulate(s, sd, steps)):
        um, _ = X.quantize(u.reshape(seeds, -1, 1), np.full(seeds, se["u"]), w)
        zm = [X.quantize(z[:, i].reshape(seeds, 1, 1), np.full(seeds, se[f"z{i}"]), w)[0] for i in range(m)]
        words = np.concatenate([(um if k == "u" else zm[int(k[1:])]).reshape(seeds, -1) for k in inputs], axis=1)
        fx.step(u, z)
        ow, osat = fx.output("x", out_exp)
        out_sat += np.sum(osat, axis=(1, 2))
        per_step.append((words, ow.reshape(seeds, -1), state_hash(fx, names), fx.sat_count + out_sat,
                         fx.div_flag.copy()))
    L = []
    for j in range(seeds):
        L.append(f"# {name} lanes {lanes} seed {sd[j]}: {steps} steps")
        L.append("K")
        L.append(f"X {out_exp}")
        for i in range(32):
            L.append(f"W {0x40 + i:03x} {h32(r['desc'][i])}")
        for a in range(64):
            L.append(f"W {0x80 + a:03x} {h32(r['words'][a] if a < len(r['words']) else 0)}")
        for k, (mm, ee) in init.items():
            L.append(f"W {0x60 + ids[k]:03x} {h32(ee[j])}")
            for i in range(mm.shape[1]):
                for c in range(mm.shape[2]):
                    L.append(f"W {mat_addr(ids[k], i, c):03x} {h32(mm[j, i, c])}")
        for k in inputs:
            L.append(f"W {0x60 + ids[k]:03x} {h32(se[k])}")
        for words, ow, hh, sat, div in per_step:
            nw = words.shape[1]
            L += [f"U {h32(v)} {int(q == nw - 1)}" for q, v in enumerate(words[j])]
            L += [f"O {h32(v)} {int(q == n - 1)}" for q, v in enumerate(ow[j])]
            L.append("S")
            L.append(f"H {int(hh[j]):08x}")
            L.append(f"C {h32(sat[j])} {int(div[j])}")
        for k in names:
            L.append(f"R {0x60 + ids[k]:03x} {h32(fx.exp[k][j])}")
            for i in range(fx.mant[k].shape[1]):
                for c in range(fx.mant[k].shape[2]):
                    L.append(f"R {mat_addr(ids[k], i, c):03x} {h32(fx.mant[k][j, i, c])}")
        L.append(f"N {(j + 1) * steps}")
    out = ROOT / "build" / "vectors" / f"core_long_{name}_l{lanes}.txt"
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text("\n".join(L) + "\n")
    return out, int(np.sum(fx.div_flag)), r["bank_depth"]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--seeds", type=int, default=10)
    ap.add_argument("--steps", type=int, default=8400)
    ap.add_argument("--systems", default=",".join(SYSTEMS))
    a = ap.parse_args()
    for i, nm in enumerate(SYSTEMS):
        if nm not in a.systems.split(","):
            continue
        out, div, depth = gen(nm, LANES[i % 4], a.seeds, a.steps)
        print(f"{out.name}: {a.seeds} seeds x {a.steps} steps, {div} seeds diverged, bank depth {depth}", flush=True)


if __name__ == "__main__":
    main()
