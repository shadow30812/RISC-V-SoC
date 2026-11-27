"""Phase 1 numerics study: which fixed-point format makes the filter as good as float64?

    python3 numerics_study.py run [--jobs 2] [--systems a,b] [--steps 10000] [--seeds 100]
    python3 numerics_study.py summarize        # -> results/numerics.json (docs/numerics.md reports it)

`run` writes one file per system, results/numerics/<system>.json (a system
already done with the same grid, seeds and steps is skipped, so an
interrupted run resumes). `summarize` applies the choice rule of
docs/design.md section 3.3, which was fixed before any run:

    the smallest W, and among equal W the cheapest scaling, update form,
    rounding and symmetry handling, for which on every system and every seed
      - the state RMSE increase over float64 is within 1 % (every state),
      - the seed-averaged NEES is inside its 95 % chi-square bounds for at
        least 95 % of the steps,
      - there are 0 divergences.

If nothing passes, design.md section 3.3 asks for the closest configuration.
`closest` is defined in docs/findings.md N11, after the result was known and
marked as such: the same rule with the NEES floor lowered to float64's own
fraction on that system (when that is below 95 %), minus one binomial standard
error of the fraction. `closest_by_tolerance` shows how the answer moves with
that tolerance.

Per system: S seeds x T steps of a shared truth (kf_systems.simulate), the
float64 sequential filter (kf_float) and every configuration of the grid
(kf_fixed), all on the same noise. The first `burn` = T / 100 steps are
excluded from RMSE and NEES. Static formats come from a float profile on
separate seeds (kf_fixed.profile).
"""

import argparse
import hashlib
import json
import math
import multiprocessing as mp
import os
import pathlib
import sys
import time

import numpy as np

import kf_fixed as X
import kf_float as F
import kf_program
import kf_systems

ROOT = pathlib.Path(__file__).resolve().parents[1]
OUT = ROOT / "results" / "numerics"

RMSE_TOL_PCT = 1.0
NEES_FRAC_MIN = 0.95
# W = 28 and side studies at W = 24 were in the first grid; they were cut to halve the
# runtime (about 10 h at 2 cores) before any result was summarized (docs/findings.md N7)
WIDTHS = (16, 18, 20, 22, 24, 25, 32)
SIDE_WIDTHS = (18,)
COST = {"scaling": {"static": 0, "bfp": 1}, "form": {"standard": 0, "joseph": 1},
        "rounding": {"trunc": 0, "even": 1}, "symmetry": {"upper": 0, "none": 1, "symmetrize": 2}}


def grid():
    """main grid: W x scaling x form (half-even, upper triangle); side studies at SIDE_WIDTHS"""
    out = []
    for w in WIDTHS:
        for sc in ("static", "bfp"):
            for form in ("standard", "joseph"):
                out.append(dict(w=w, scaling=sc, rounding="even", form=form, symmetry="upper"))
    for w in SIDE_WIDTHS:
        for form in ("standard", "joseph"):
            out.append(dict(w=w, scaling="bfp", rounding="trunc", form=form, symmetry="upper"))
            for sym in ("none", "symmetrize"):
                out.append(dict(w=w, scaling="bfp", rounding="even", form=form, symmetry=sym))
    return out


def cfg_name(c):
    return f"W{c['w']}_{c['scaling']}_{c['rounding']}_{c['form']}_{c['symmetry']}"


def chi2_ppf(p, k):
    """Wilson-Hilferty approximation of the chi-square quantile (k >= 100 here: S * n)"""
    # inverse normal by bisection on erf (no scipy)
    lo, hi = -10.0, 10.0
    for _ in range(100):
        mid = 0.5 * (lo + hi)
        if 0.5 * (1 + math.erf(mid / math.sqrt(2))) < p:
            lo = mid
        else:
            hi = mid
    z = 0.5 * (lo + hi)
    return k * (1 - 2 / (9 * k) + z * math.sqrt(2 / (9 * k))) ** 3


class Metrics:
    """running RMSE, averaged NEES against its bounds, divergence per seed"""

    def __init__(self, S, n, burn):
        self.S, self.n, self.burn = S, n, burn
        self.se = np.zeros(n)
        self.cnt = 0
        k = S * n
        self.lo, self.hi = chi2_ppf(0.025, k) / S, chi2_ppf(0.975, k) / S
        self.inside = self.steps = 0
        self.nees_sum = 0.0
        self.div_step = np.full(S, -1)
        self.nees_trace = []

    def update(self, k, xhat, P, xt, flag=None):
        e = xhat - xt
        Ps = 0.5 * (P + np.swapaxes(P, 1, 2))
        fin = np.all(np.isfinite(Ps), axis=(1, 2)) & np.all(np.isfinite(e), axis=1)
        Ps = np.where(fin[:, None, None], Ps, np.eye(self.n))
        e = np.where(fin[:, None], e, 0.0)
        try:
            bad = np.min(np.linalg.eigvalsh(Ps), axis=1) <= 0
        except np.linalg.LinAlgError:
            bad = np.array([not np.all(np.linalg.eigvalsh(Ps[j]) > 0) if fin[j] else True
                            for j in range(self.S)])
        bad |= ~fin
        if flag is not None:
            bad |= flag
        new = bad & (self.div_step < 0)
        self.div_step[new] = k
        if k < self.burn:
            return
        with np.errstate(over="ignore", invalid="ignore"):
            self.se += np.sum(np.where(bad[:, None], np.minimum(e * e, 1e300), e * e), axis=0)
        self.cnt += self.S
        try:
            nees = np.einsum("si,si->s", e, np.linalg.solve(Ps, e[:, :, None])[:, :, 0])
        except np.linalg.LinAlgError:
            nees = np.full(self.S, np.inf)
            for j in range(self.S):
                try:
                    nees[j] = e[j] @ np.linalg.solve(Ps[j], e[j])
                except np.linalg.LinAlgError:
                    pass
        nees = np.where(bad, np.inf, nees)
        m = float(np.mean(nees))
        self.steps += 1
        self.inside += self.lo <= m <= self.hi
        self.nees_sum += m if np.isfinite(m) else 0.0
        if (k - self.burn) % max(1, (self.burn * 100 - self.burn) // 200) == 0:
            self.nees_trace.append(round(m, 4) if np.isfinite(m) else None)

    def result(self):
        rmse = np.sqrt(self.se / max(self.cnt, 1))
        return {"rmse": rmse.tolist(), "nees_inside_frac": self.inside / max(self.steps, 1),
                "nees_mean": self.nees_sum / max(self.steps, 1), "nees_bounds": [self.lo, self.hi],
                "divergences": int(np.sum(self.div_step >= 0)),
                "first_divergence_step": int(self.div_step[self.div_step >= 0].min()) if (self.div_step >= 0).any() else None,
                "nees_trace": self.nees_trace}


def dare_gain(sysm):
    """steady-state Kalman gain from the filter DARE (PyControls' SDA solver, dual form)"""
    from core.control_utils import solve_discrete_riccati
    A, H, Q, R = sysm["A"], sysm["H"], sysm["Q"], np.diag(sysm["r"])
    Pinf = solve_discrete_riccati(A.T, H.T, Q, R)
    return Pinf @ H.T @ np.linalg.inv(H @ Pinf @ H.T + R)


def gain_error(sysm, P, Kinf):
    """median over seeds of |K - K_inf|_F / |K_inf|_F, K from the final a-priori covariance"""
    A, H, Q, R = sysm["A"], sysm["H"], sysm["Q"], np.diag(sysm["r"])
    Pm = A @ P @ A.T + Q
    S = H @ Pm @ H.T + R
    K = Pm @ H.T @ np.linalg.inv(S)
    err = np.linalg.norm(K - Kinf, axis=(1, 2)) / np.linalg.norm(Kinf)
    return float(np.median(err))


def system_by_name(name):
    for s in kf_systems.all_systems() + kf_systems.probe_systems():
        if s["name"] == name:
            return s
    raise KeyError(name)


def run_system(args):
    name, S, T, cfgs, tag = args
    os.environ.setdefault("OMP_NUM_THREADS", "1")
    sysm = system_by_name(name)
    seeds = list(range(S))
    burn = max(1, T // 100)
    t0 = time.time()
    truth = [(xt.copy(), u.copy(), z.copy()) for _, xt, u, z in kf_systems.simulate(sysm, seeds, T)]
    x0 = kf_systems.initial_estimate(sysm, seeds)
    Kinf = dare_gain(sysm)
    consts = F.constants(sysm)
    maxabs = X.profile(sysm, "joseph")
    out = {"system": name, "note": sysm["note"], "n": sysm["n"], "m": sysm["m"], "p": sysm["p"],
           "seeds": S, "steps": T, "burn": burn, "tag": tag, "profile_maxabs": maxabs, "configs": {}}

    ff = F.FloatFilter(sysm, x0)
    mt = Metrics(S, sysm["n"], burn)
    for k, (xt, u, z) in enumerate(truth):
        ff.step(u, z)
        mt.update(k, ff.x, ff.P, xt, ff.diverged)
    base = mt.result()
    base["gain_error"] = gain_error(sysm, ff.P, Kinf)
    out["float64"] = base
    rmse0 = np.array(base["rmse"])
    print(f"[{name}] float64 done ({time.time() - t0:.0f} s): NEES inside {base['nees_inside_frac']:.3f}", flush=True)

    for c in cfgs:
        t1 = time.time()
        se = X.static_exponents(maxabs, c["w"], consts=consts.keys())
        fm = X.Format(c["w"], c["scaling"], c["rounding"], c["form"], c["symmetry"], se)
        fx = X.FixedFilter(sysm, x0, fm)
        mt = Metrics(S, sysm["n"], burn)
        for k, (xt, u, z) in enumerate(truth):
            fx.step(u, z)
            mt.update(k, fx.x, fx.P, xt, fx.div_flag)
        r = mt.result()
        r["rmse_incr_pct"] = ((np.array(r["rmse"]) / rmse0 - 1) * 100).tolist()
        r["rmse_incr_max_pct"] = float(np.max(r["rmse_incr_pct"]))
        r["saturations_per_step"] = float(np.sum(fx.sat_count)) / (S * T)
        r["input_saturations"] = fx.in_sat
        r["gain_error"] = gain_error(sysm, fx.P, Kinf) if r["divergences"] == 0 else None
        r["seconds"] = round(time.time() - t1, 1)
        r.update(c)
        out["configs"][cfg_name(c)] = r
        print(f"[{name}] {cfg_name(c):34s} dRMSE {r['rmse_incr_max_pct']:8.3f} %  NEES in "
              f"{r['nees_inside_frac']:.3f}  div {r['divergences']:3d}  sat/step {r['saturations_per_step']:.2e}"
              f"  ({r['seconds']:.0f} s)", flush=True)
    out["seconds"] = round(time.time() - t0, 1)
    OUT.mkdir(parents=True, exist_ok=True)
    (OUT / f"{name}.json").write_text(json.dumps(out, indent=1) + "\n")
    return name


def grid_tag(S, T, cfgs):
    return hashlib.sha256(json.dumps([S, T, cfgs], sort_keys=True).encode()).hexdigest()[:12]


def cmd_run(a):
    cfgs = grid()
    tag = grid_tag(a.seeds, a.steps, cfgs)
    names = [s["name"] for s in kf_systems.all_systems() + kf_systems.probe_systems()]
    if a.systems:
        names = [n for n in names if n in a.systems.split(",")]
    todo = []
    for n in names:
        p = OUT / f"{n}.json"
        if p.exists() and json.loads(p.read_text()).get("tag") == tag:
            print(f"[{n}] already done ({p.name})")
            continue
        todo.append(n)
    # the larger systems first, so the two workers finish together
    order = {s["name"]: s["n"] * (s["m"] + 2) for s in kf_systems.all_systems() + kf_systems.probe_systems()}
    todo.sort(key=lambda n: -order[n])
    jobs = [(n, a.seeds, a.steps, cfgs, tag) for n in todo]
    if a.jobs <= 1:
        for j in jobs:
            run_system(j)
    else:
        with mp.get_context("fork").Pool(a.jobs) as pool:
            for n in pool.imap_unordered(run_system, jobs):
                print(f"[{n}] written", flush=True)


# ---------------------------------------------------------------- summary

def passes(r):
    return (r["divergences"] == 0 and r["rmse_incr_max_pct"] <= RMSE_TOL_PCT
            and r["nees_inside_frac"] >= NEES_FRAC_MIN)


def cost_key(c):
    return (c["w"], COST["scaling"][c["scaling"]], COST["form"][c["form"]],
            COST["rounding"][c["rounding"]], COST["symmetry"][c["symmetry"]])


def lanes_table(form, w, bfp):
    rows = []
    dsp_per_mac = 1 if w <= 18 else (2 if w <= 25 else 4)
    for n, m, p in ((4, 2, 1), (2, 1, 1), (8, 4, 2)):
        prog = kf_program.step_program(n, m, p, form, "upper")
        for lanes in (1, 2, 4, 8):
            c = kf_program.cost(prog, n, m, p, lanes=lanes, w=w, bfp=bfp)
            c.update(n=n, m=m, p=p, dsp=lanes * dsp_per_mac,
                     utilization=round(c["macs"] / (c["cycles"] * lanes), 3))
            rows.append(c)
    return rows


def cmd_summarize(a):
    files = sorted(OUT.glob("*.json"))
    data = {json.loads(p.read_text())["system"]: json.loads(p.read_text()) for p in files}
    systems = [s["name"] for s in kf_systems.all_systems() if s["name"] in data]
    missing = [s["name"] for s in kf_systems.all_systems() if s["name"] not in data]
    cfgs = grid()
    table = []
    for c in cfgs:
        k = cfg_name(c)
        rows = [data[s]["configs"].get(k) for s in systems]
        if any(r is None for r in rows):
            continue
        worst = {"rmse_incr_max_pct": max(r["rmse_incr_max_pct"] for r in rows),
                 "nees_inside_min": min(r["nees_inside_frac"] for r in rows),
                 "divergences": sum(r["divergences"] for r in rows),
                 "sat_per_step_max": max(r["saturations_per_step"] for r in rows),
                 "failing_systems": [s for s, r in zip(systems, rows) if not passes(r)]}
        worst["pass"] = not worst["failing_systems"] and not missing
        table.append(dict(c, name=k, **worst))
    passing = sorted((t for t in table if t["pass"]), key=cost_key)
    chosen = passing[0] if passing else None
    # design.md 3.3: "if no configuration satisfies the rule ... gives the closest one" (findings.md N11)
    n_steps = data[systems[0]]["steps"] - data[systems[0]]["burn"] if systems else 1
    se = math.sqrt(NEES_FRAC_MIN * (1 - NEES_FRAC_MIN) / n_steps)

    def nees_deficit(t):
        return max(min(NEES_FRAC_MIN, data[s]["float64"]["nees_inside_frac"])
                   - data[s]["configs"][t["name"]]["nees_inside_frac"] for s in systems)

    def closest_at(tol):
        ok = sorted((t for t in table if t["divergences"] == 0 and t["rmse_incr_max_pct"] <= RMSE_TOL_PCT
                     and nees_deficit(t) <= tol + 1e-12 and not missing), key=cost_key)
        return dict(ok[0], nees_deficit_vs_floor=nees_deficit(ok[0]), tolerance=tol) if ok else None
    closest = None if chosen else closest_at(se)
    by_tol = [{"tolerance": tol, "name": (c or {}).get("name")}
              for tol in (0.0, 0.0005, 0.001, se, 2 * se, 0.005, 0.01) for c in [closest_at(tol)]]
    # the same rule without the NEES criterion, to show what it decides
    no_nees = sorted((t for t in table if t["divergences"] == 0 and t["rmse_incr_max_pct"] <= RMSE_TOL_PCT
                      and not missing), key=cost_key)
    base = {s: {"nees_inside_frac": data[s]["float64"]["nees_inside_frac"],
                "nees_mean": data[s]["float64"]["nees_mean"], "gain_error": data[s]["float64"]["gain_error"],
                "rmse": data[s]["float64"]["rmse"]} for s in systems}
    pick = chosen or closest
    lanes = lanes_table(pick["form"] if pick else "standard", pick["w"] if pick else 18,
                        pick["scaling"] == "bfp" if pick else True)
    res = {"schema": "kf-numerics-v1", "rule": {"rmse_incr_pct_max": RMSE_TOL_PCT, "nees_inside_frac_min": NEES_FRAC_MIN,
                                                 "divergences": 0},
           "systems": systems, "missing_systems": missing,
           "seeds": data[systems[0]]["seeds"] if systems else None,
           "steps": data[systems[0]]["steps"] if systems else None,
           "float64": base, "table": table, "chosen": chosen, "closest": closest,
           "nees_frac_standard_error": se, "closest_by_tolerance": by_tol,
           "cheapest_without_nees_rule": no_nees[0] if no_nees else None, "lanes": lanes,
           "per_system": {s: {k: {x: v[x] for x in ("rmse_incr_max_pct", "nees_inside_frac", "divergences",
                                                   "first_divergence_step", "saturations_per_step", "gain_error",
                                                   "nees_mean")}
                              for k, v in data[s]["configs"].items()} for s in systems}}
    (ROOT / "results" / "numerics.json").write_text(json.dumps(res, indent=1) + "\n")
    print(json.dumps({"chosen": chosen, "closest": closest, "closest_by_tolerance": by_tol,
                      "cheapest_without_nees_rule": (res["cheapest_without_nees_rule"] or {}).get("name"),
                      "missing": missing}, indent=1))
    return res


def main():
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)
    r = sub.add_parser("run")
    r.add_argument("--jobs", type=int, default=2)
    r.add_argument("--systems", default="")
    r.add_argument("--steps", type=int, default=10000)
    r.add_argument("--seeds", type=int, default=100)
    sub.add_parser("summarize")
    a = ap.parse_args()
    if a.cmd == "run":
        cmd_run(a)
    else:
        cmd_summarize(a)


if __name__ == "__main__":
    sys.exit(main())
