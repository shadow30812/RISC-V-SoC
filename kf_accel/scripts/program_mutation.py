#!/usr/bin/env python3
"""Mutation check of the filter program itself (python/kf_program.py): is a wrong program caught?

    python3 scripts/program_mutation.py

The block tests cannot see a wrong program: the RTL and the fixed-point model both run the microcode
decoded from the same words, so they agree on a wrong sign as well as on a right one. What checks the
program is python/kf_float.py: the same operation list in float64 against an independent long-double
batch Joseph filter (written with matrix inverses, not from the list), to 1e-9 relative.

Each mutant is one change to one operation of the standard or Joseph program (a sign, a transpose,
a dropped term, a wrong operand). The mutated list runs in FloatFilter on every benchmark system for
STEPS steps, 2 seeds; it is detected if any system leaves the 1e-9 bound. It is also assembled
(uasm.assemble, cart-pole dimensions): a mutant that breaks a rule of microcode.md section 4 is rejected
there, and the RTL's program check would raise BAD_PROGRAM for the same words. The unmutated programs
run first and must stay inside the bound. Writes results/program_mutation.json.
"""

import json
import pathlib
import sys

import numpy as np

ROOT = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "python"))
import kf_float as F  # noqa: E402
import kf_program  # noqa: E402
import kf_systems  # noqa: E402
import uasm  # noqa: E402

STEPS, SEEDS = 300, (0, 1)


def _set(o, **kw):
    f = ["op", "dst", "a", "ta", "b", "tb", "add", "neg", "sym"]
    v = dict(zip(f, o))
    v.update(kw)
    return tuple(v[k] for k in f)


# (name, form, what, select(op) -> bool, change(op) -> op or None to drop it); applied to the first match
MUTANTS = [
    ("predict_no_transpose", "standard", "P = A P A instead of A P A^T",
     lambda o: o[:2] == ("gemm", "P") and o[2] == "AP", lambda o: _set(o, tb=False)),
    ("predict_no_q", "standard", "the process noise Q is not added",
     lambda o: o[:2] == ("gemm", "P") and o[2] == "AP", lambda o: _set(o, add=None)),
    ("predict_no_input", "standard", "x = A x (B u dropped)",
     lambda o: o[:3] == ("gemm", "x", "B"), lambda o: _set(o, a="I", b="tx", add=None)),
    ("innovation_sign", "standard", "inn = z + h x",
     lambda o: o[:2] == ("gemm", "inn"), lambda o: _set(o, neg=False)),
    ("gain_uses_s", "standard", "k = ph . s instead of ph / s",
     lambda o: o[:2] == ("gemm", "k"), lambda o: _set(o, b="s")),
    ("s_without_r", "standard", "s = h P h^T without r",
     lambda o: o[:2] == ("gemm", "s"), lambda o: _set(o, add=None)),
    ("x_update_replaces", "standard", "x = k inn (the old x dropped)",
     lambda o: o[:3] == ("gemm", "x", "k"), lambda o: _set(o, add=None)),
    ("standard_update_sign", "standard", "P = P + k ph^T",
     lambda o: o[:3] == ("gemm", "P", "k"), lambda o: _set(o, neg=False)),
    ("standard_update_no_sym", "standard", "the update writes the full product (no mirror)",
     lambda o: o[:3] == ("gemm", "P", "k"), lambda o: _set(o, sym=False)),
    ("joseph_L_sign", "joseph", "L = I + k h",
     lambda o: o[:2] == ("gemm", "L"), lambda o: _set(o, neg=False)),
    ("joseph_L_transpose", "joseph", "P = T L instead of T L^T",
     lambda o: o[:3] == ("gemm", "P", "T"), lambda o: _set(o, tb=False)),
    ("joseph_no_krk", "joseph", "the k r k^T term is dropped",
     lambda o: o[:3] == ("gemm", "P", "kr"), lambda o: None),
    ("joseph_krk_sign", "joseph", "P = T L^T - k r k^T",
     lambda o: o[:3] == ("gemm", "P", "kr"), lambda o: _set(o, neg=True)),
    ("joseph_kr_wrong_noise", "joseph", "kr = k . s instead of k . r",
     lambda o: o[:2] == ("gemm", "kr"), lambda o: _set(o, b="s")),
]


def mutate(prog, sel, change):
    out, done = [], False
    for o in prog:
        if not done and sel(o):
            done = True
            o = change(o)
            if o is None:
                continue
        out.append(o)
    if not done:
        raise SystemExit("a mutant's pattern matches no operation")
    return out


def worst(form, mutant=None):
    """largest relative x / P difference against the long-double filter over all systems; inf if non-finite"""
    w = 0.0
    for sysm in kf_systems.all_systems() + kf_systems.probe_systems():
        sd = list(SEEDS)
        x0 = kf_systems.initial_estimate(sysm, sd)
        ff = F.FloatFilter(sysm, x0, form=form)
        if mutant:
            ff.prog = mutate(ff.prog, *mutant)
        lds = [F._batch_longdouble(sysm, x0[j]) for j in range(len(sd))]
        with np.errstate(all="ignore"):
            for _, _, u, z in kf_systems.simulate(sysm, sd, STEPS):
                ff.step(u, z)
                for j, ld in enumerate(lds):
                    xl, Pl = ld(u[j], z[j])
                    dx = float(np.max(np.abs(ff.x[j] - xl[:, 0])) / max(float(np.max(np.abs(xl))), 1e-300))
                    dp = float(np.max(np.abs(ff.P[j] - Pl)) / float(np.max(np.abs(Pl))))
                    d = max(dx, dp)
                    w = max(w, d if np.isfinite(d) else float("inf"))
                if w > F.TOL_LD:
                    return w          # detected; no need to run further
    return w


def main():
    for form in ("standard", "joseph"):
        w = worst(form)
        if w > F.TOL_LD:
            sys.exit(f"the unmutated {form} program leaves the bound ({w:.1e}): fix the reference first")
        print(f"control   {form:8s} program within {w:.1e} of long double", flush=True)
    res = []
    for name, form, what, sel, change in MUTANTS:
        w = worst(form, (sel, change))
        try:
            uasm.assemble(4, 2, 1, form, 4, prog=mutate(kf_program.step_program(4, 2, 1, form, "upper"), sel, change))
            rejected = None
        except uasm.AsmError as e:
            rejected = str(e)
        by = (["float vs long double"] if w > F.TOL_LD else []) + (["assembler"] if rejected else [])
        res.append({"mutant": name, "form": form, "what": what, "detected": bool(by), "by": by,
                    "worst_rel_diff": w, "assembler": rejected})
        print(f"{'detected' if by else 'ALIVE   '}  {name:24s} {form:8s} worst {w:.1e}  {', '.join(by)}"
              + (f"  ({rejected})" if rejected else ""), flush=True)
    n = sum(r["detected"] for r in res)
    (ROOT / "results" / "program_mutation.json").write_text(json.dumps(
        {"schema": "kf-program-mutation-v1", "steps": STEPS, "seeds": len(SEEDS), "tolerance": F.TOL_LD,
         "mutants": len(res), "detected": n, "results": res}, indent=1) + "\n")
    print(f"program mutants: {n}/{len(res)} detected")
    return 0 if n == len(res) else 1


if __name__ == "__main__":
    sys.exit(main())
