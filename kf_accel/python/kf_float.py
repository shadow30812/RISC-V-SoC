"""float64 reference: the filter program (kf_program.py) run in double precision.

    python3 kf_float.py          # check against PyControls' KalmanFilter

This is the study's accuracy baseline. It runs the same operation list as the
fixed-point model, so the only difference between the two is the arithmetic.
Before it is used, it is checked against PyControls' own filter
(core/estimator.py, the batch update with a matrix inverse) and against a
batch Joseph-form filter in long double, on every benchmark system. The
sequential filter must agree with the long-double filter to 1e-9 (relative
to max |x|, max |P|) and with PyControls to 1e-6. Measured
(results/pycontrols_check.json): ~1e-13 and ~1e-12. The long-double arbiter
is there because the two float64 filters need not be the more accurate one:
The Joseph-form program is checked against the same long-double filter (to 1e-9).
On an early, strongly non-normal set of random systems PyControls' (I - K C) P
update was off by ~1e-8 while the sequential filter stayed within ~1e-11 of
long double.

The baseline stores P as its upper triangle (symmetry "upper"). With full
storage ("none") the standard form, which reuses (P h^T)^T for h P, lets the
asymmetric part of P grow with the cart-pole's unstable pole and diverges
after about 1,000 steps even in float64 (docs/numerics.md, finding N1).
"""

import json
import pathlib
import sys

import numpy as np

import kf_program
import kf_systems as systems

ROOT = pathlib.Path(__file__).resolve().parents[1]


def constants(sysm):
    """the named constant matrices of the program for one system"""
    c = {"A": sysm["A"], "B": sysm["B"], "Q": sysm["Q"], "I": np.eye(sysm["n"])}
    for i in range(sysm["m"]):
        c[f"h{i}"] = sysm["H"][i:i + 1, :]
        c[f"r{i}"] = np.array([[sysm["r"][i]]])
    return c


class FloatFilter:
    """the program interpreted in float64, vectorised over S seeds (arrays (S, rows, cols))"""

    def __init__(self, sysm, x0, form="standard", symmetry="upper"):
        self.sysm, self.S = sysm, x0.shape[0]
        self.prog = kf_program.step_program(sysm["n"], sysm["m"], sysm["p"], form, symmetry)
        self.v = {k: np.broadcast_to(a, (self.S,) + a.shape).copy() for k, a in constants(sysm).items()}
        self.v["x"] = x0.reshape(self.S, -1, 1).astype(float)
        self.v["P"] = np.broadcast_to(sysm["P0"], (self.S,) + sysm["P0"].shape).copy()
        self.diverged = np.zeros(self.S, bool)
        self.track = None       # dict name -> max |value| over every op, when profiling

    def step(self, u, z):
        """one predict + update; u (S, p), z (S, m)"""
        inputs = {"u": u.reshape(self.S, -1, 1)}
        for i in range(z.shape[1]):
            inputs[f"z{i}"] = z[:, i].reshape(self.S, 1, 1)
        v = self.v
        for o in self.prog:
            if o[0] == "input":
                v[o[1]] = inputs[o[1]].astype(float)
            elif o[0] == "gemm":
                _, dst, a, ta, b, tb, add, neg, sym = o
                A = np.swapaxes(v[a], 1, 2) if ta else v[a]
                B = np.swapaxes(v[b], 1, 2) if tb else v[b]
                r = A @ B
                if neg:
                    r = -r
                if add is not None:
                    r = r + v[add]
                if sym:
                    iu = np.triu_indices(r.shape[1], 1)
                    r[:, iu[1], iu[0]] = r[:, iu[0], iu[1]]
                v[dst] = r
            elif o[0] == "recip":
                s = v[o[2]]
                self.diverged |= s[:, 0, 0] <= 0
                v[o[1]] = 1.0 / s
            elif o[0] == "symm":
                v[o[1]] = 0.5 * (v[o[1]] + np.swapaxes(v[o[1]], 1, 2))
            if self.track is not None and o[0] != "output":
                t = self.track
                t[o[1]] = max(t.get(o[1], 0.0), float(np.max(np.abs(v[o[1]]))))
        return v["x"][:, :, 0]

    @property
    def x(self):
        return self.v["x"][:, :, 0]

    @property
    def P(self):
        return self.v["P"]


def _batch_longdouble(sysm, x0):
    """the batch filter in long double (x87 80-bit), Joseph form: the arbiter when the two disagree"""
    ld = np.longdouble
    A, B, H, Q = (np.asarray(sysm[k], ld) for k in ("A", "B", "H", "Q"))
    R = np.diag(np.asarray(sysm["r"], ld))
    x, P, I = np.asarray(x0, ld).reshape(-1, 1), np.asarray(sysm["P0"], ld), np.eye(sysm["n"], dtype=ld)

    def step(u, z):
        nonlocal x, P
        x = A @ x + B @ np.asarray(u, ld).reshape(-1, 1)
        P = A @ P @ A.T + Q
        Sinv = np.linalg.inv((H @ P @ H.T + R).astype(float)).astype(ld)
        for _ in range(2):      # one refinement step brings the inverse to long-double accuracy
            Sinv = Sinv @ (2 * np.eye(len(Sinv), dtype=ld) - (H @ P @ H.T + R) @ Sinv)
        K = P @ H.T @ Sinv
        x = x + K @ (np.asarray(z, ld).reshape(-1, 1) - H @ x)
        P = (I - K @ H) @ P @ (I - K @ H).T + K @ R @ K.T
        return x, P
    return step


def check_against_pycontrols(steps=2000, seeds=(0, 1, 2)):
    """max relative difference of x_hat and P (relative to max |x|, max |P|) per step:
    sequential float64 vs PyControls' KalmanFilter, and both vs a long-double batch filter"""
    from core.estimator import KalmanFilter   # PyControls, read-only (path set by kf_systems.py)
    out = []
    for sysm in systems.all_systems() + systems.probe_systems():
        sd = list(seeds)
        x0 = systems.initial_estimate(sysm, sd)
        ff = FloatFilter(sysm, x0)
        fj = FloatFilter(sysm, x0, form="joseph")     # the other program, against the same arbiter
        pcs, lds = [], []
        for j in range(len(sd)):
            kf = KalmanFilter(sysm["A"], sysm["B"], sysm["H"], sysm["Q"], np.diag(sysm["r"]), x0[j])
            kf.P = sysm["P0"].copy()
            pcs.append(kf)
            lds.append(_batch_longdouble(sysm, x0[j]))
        d = {"seq_vs_pyc": [0.0, 0.0], "seq_vs_ld": [0.0, 0.0], "pyc_vs_ld": [0.0, 0.0], "joseph_vs_ld": [0.0, 0.0]}

        def upd(key, xa, Pa, xb, Pb):
            d[key][0] = max(d[key][0], float(np.max(np.abs(xa - xb)) / max(float(np.max(np.abs(xb))), 1e-300)))
            d[key][1] = max(d[key][1], float(np.max(np.abs(Pa - Pb)) / float(np.max(np.abs(Pb)))))
        for k, xt, u, z in systems.simulate(sysm, sd, steps):
            ff.step(u, z)
            fj.step(u, z)
            for j, kf in enumerate(pcs):
                kf.predict(u[j])
                kf.update(z[j])
                xl, Pl = lds[j](u[j], z[j])
                xl, Pl = xl[:, 0], Pl
                upd("seq_vs_pyc", ff.x[j], ff.P[j], kf.get_state(), kf.get_covariance())
                upd("seq_vs_ld", ff.x[j], ff.P[j], xl, Pl)
                upd("pyc_vs_ld", kf.get_state(), kf.get_covariance(), xl, Pl)
                upd("joseph_vs_ld", fj.x[j], fj.P[j], xl, Pl)
        row = {"system": sysm["name"], "steps": steps, "seeds": len(sd)}
        for key, (dx, dp) in d.items():
            row[key] = {"x": dx, "P": dp}
        out.append(row)
        print(f"{sysm['name']:18s} seq-PyControls x {d['seq_vs_pyc'][0]:.1e} P {d['seq_vs_pyc'][1]:.1e} | "
              f"seq-longdouble x {d['seq_vs_ld'][0]:.1e} P {d['seq_vs_ld'][1]:.1e} | "
              f"PyControls-longdouble x {d['pyc_vs_ld'][0]:.1e} P {d['pyc_vs_ld'][1]:.1e} | "
              f"Joseph-longdouble x {d['joseph_vs_ld'][0]:.1e} P {d['joseph_vs_ld'][1]:.1e}")
    return out


TOL_LD = 1e-9    # sequential float64 vs the long-double batch filter
TOL_PYC = 1e-6   # sequential float64 vs PyControls (PyControls' own error can reach ~1e-8, see above)

if __name__ == "__main__":
    res = check_against_pycontrols()
    w_ld = max(max(r["seq_vs_ld"].values()) for r in res)
    w_pyc = max(max(r["seq_vs_pyc"].values()) for r in res)
    w_pyc_ld = max(max(r["pyc_vs_ld"].values()) for r in res)
    w_jos = max(max(r["joseph_vs_ld"].values()) for r in res)
    ok = w_ld < TOL_LD and w_pyc < TOL_PYC and w_jos < TOL_LD
    (ROOT / "results").mkdir(exist_ok=True)
    (ROOT / "results" / "pycontrols_check.json").write_text(
        json.dumps({"schema": "kf-pycontrols-check-v2", "tol_seq_vs_longdouble": TOL_LD,
                    "tol_seq_vs_pycontrols": TOL_PYC, "worst_seq_vs_longdouble": w_ld,
                    "worst_seq_vs_pycontrols": w_pyc, "worst_pycontrols_vs_longdouble": w_pyc_ld,
                    "worst_joseph_vs_longdouble": w_jos,
                    "pass": ok, "systems": res}, indent=1) + "\n")
    print(f"worst: sequential vs long double {w_ld:.1e}, vs PyControls {w_pyc:.1e}; "
          f"PyControls vs long double {w_pyc_ld:.1e}: {'PASS' if ok else 'FAIL'}")
    sys.exit(0 if ok else 1)
