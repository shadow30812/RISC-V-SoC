"""How accurate is the fixed-point P along its thinnest direction? (docs/findings.md N12)

    python3 numerics_pcheck.py [--system rand_n4_q_large] [--seeds 100] [--steps 2000]
        -> results/numerics_pcheck.json

For W = 16 ... 22, BFP, both update forms: P from kf_fixed whitened by float64's P,
M = Lf^-1 P Lf^-T with Lf the Cholesky factor of float64's P at the same step and seed.
M = I for an exact P. Reported: the eigenvalues of M averaged over seeds and steps
(after the first 1 %), their extremes over time, the seed-averaged NEES, the P exponent
and the stored P's smallest eigenvalue (negative = what the study counts as a divergence).
"""

import argparse
import json
import pathlib

import numpy as np

import kf_fixed as X
import kf_float as F
import kf_systems
import numerics_study as N

ROOT = pathlib.Path(__file__).resolve().parents[1]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--system", default="rand_n4_q_large")
    ap.add_argument("--seeds", type=int, default=100)
    ap.add_argument("--steps", type=int, default=2000)
    a = ap.parse_args()
    s = N.system_by_name(a.system)
    seeds = list(range(a.seeds))
    burn = max(1, a.steps // 100)
    truth = [(xt.copy(), u.copy(), z.copy()) for _, xt, u, z in kf_systems.simulate(s, seeds, a.steps)]
    x0 = kf_systems.initial_estimate(s, seeds)
    ff = F.FloatFilter(s, x0)
    Lf = []
    for xt, u, z in truth:
        ff.step(u, z)
        Lf.append(np.linalg.inv(np.linalg.cholesky(ff.P)))
    ev = np.linalg.eigvalsh(ff.P[0])
    out = {"system": a.system, "seeds": a.seeds, "steps": a.steps,
           "float64_P_eigenvalues_seed0": ev.tolist(), "float64_P_condition": float(ev[-1] / ev[0]), "configs": {}}
    maxabs, consts = X.profile(s, "joseph"), F.constants(s)
    for w in (16, 18, 20, 22):
        for form in ("standard", "joseph"):
            fm = X.Format(w, "bfp", "even", form, "upper", X.static_exponents(maxabs, w, consts=consts.keys()))
            fx = X.FixedFilter(s, x0, fm)
            wev, nees, pmin = [], [], np.inf
            for k, (xt, u, z) in enumerate(truth):
                fx.step(u, z)
                P = fx.P
                Ps = 0.5 * (P + np.swapaxes(P, 1, 2))
                pmin = min(pmin, float(np.linalg.eigvalsh(Ps)[:, 0].min()))
                if k < burn:
                    continue
                M = Lf[k] @ Ps @ np.swapaxes(Lf[k], 1, 2)
                wev.append(np.mean(np.linalg.eigvalsh(M), axis=0))
                e = fx.x - xt
                with np.errstate(all="ignore"):
                    nees.append(float(np.mean(np.einsum("si,si->s", e, np.linalg.solve(Ps, e[:, :, None])[:, :, 0]))))
            wev = np.array(wev)
            r = {"whitened_eig_mean": wev.mean(0).round(4).tolist(), "whitened_eig_min": wev.min(0).round(4).tolist(),
                 "whitened_eig_max": wev.max(0).round(4).tolist(), "nees_mean": float(np.mean(nees)),
                 "P_exponent_final": int(fx.exp["P"][0]), "stored_P_min_eigenvalue": pmin}
            out["configs"][f"W{w}_bfp_even_{form}_upper"] = r
            print(f"W{w} {form:8s} whitened eig {r['whitened_eig_mean']}  NEES {r['nees_mean']:.4f}  "
                  f"P exp {r['P_exponent_final']}  min eig of stored P {pmin:.3e}", flush=True)
    (ROOT / "results" / "numerics_pcheck.json").write_text(json.dumps(out, indent=1) + "\n")


if __name__ == "__main__":
    main()
