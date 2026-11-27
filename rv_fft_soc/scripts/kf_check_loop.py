#!/usr/bin/env python3
"""Check a closed-loop run of kf_loop (docs/kf_integration.md section 6.3) from tb/plant_io.sv's log.

    python3 scripts/kf_check_loop.py <plant log> [--json out.json]

1. Plant: from the logged force words and the noise file (sw/vectors/kf_plant_noise.txt), re-integrate
   PyControls' rk4_fixed_step(pendulum_dynamics) with PENDULUM_PARAMS and compare every logged state
   (relative to max |x_i| over the run), and recompute every sensor word (round half to even, 18 bits).
2. Firmware: run kf_fixed.FixedFilter (the accelerator, bit-exact) on the logged words and the integer LQR
   of sw/gen_kf.py; every logged actuator word must be equal.
3. Control: regulation cost J = sum x' Q_lqr x + u' R_lqr u over the run, peak |theta|, and the same loop
   with the float64 filter (kf_float.FloatFilter) and the float LQR (clipped at the u format's range) on the
   same plant and noise. Returns 0 if 1 and 2 hold and the pole stayed up.
"""

import argparse
import json
import pathlib
import struct
import sys

import numpy as np

ROOT = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "sw"))
import gen_kf as G  # noqa: E402  (its imports put deps/kf_accel/python on the path)
import kf_fixed as X  # noqa: E402
import kf_float as F  # noqa: E402

PYC = ROOT.parent / "PyControls"
sys.path.insert(0, str(PYC))
from helpers.config import PENDULUM_LQR_PARAMS, PENDULUM_PARAMS  # noqa: E402  (PyControls, read-only)
from modules.physics_engine import pendulum_dynamics, rk4_fixed_step  # noqa: E402

DT, THETA_LIMIT = 0.01, 0.5


def fromhex(h):
    return struct.unpack("<d", struct.pack("<Q", int(h, 16)))[0]


def read_noise(path):
    lines = pathlib.Path(path).read_text().split("\n")
    ez0, ez1, eu, ns = (int(v) for v in lines[0].split())
    x0 = [fromhex(v) for v in lines[1].split()]
    noise = np.array([[fromhex(v) for v in ln.split()] for ln in lines[2:2 + ns]])
    return (ez0, ez1, eu), np.array(x0), noise


def read_log(path):
    rows = [ln.split() for ln in pathlib.Path(path).read_text().splitlines() if ln.strip()]
    k = np.array([int(r[0]) for r in rows])
    x = np.array([[fromhex(v) for v in r[1:5]] for r in rows])
    zw = np.array([[int(r[5]), int(r[6])] for r in rows])
    uw = np.array([int(r[7]) for r in rows])
    return k, x, zw, uw


def sensor(v, e):
    q = int(np.rint(np.ldexp(v, -e)))
    return max(-131072, min(131071, q))


def float_loop(s, x0, noise, eu, steps):
    """the reference loop: float64 filter (the same program, kf_float), float LQR, the same plant and noise"""
    K = np.asarray(s["K_lqr"]).reshape(-1)
    umax = float(((1 << 17) - 1) * 2.0 ** eu)
    umax = min(umax, G.U_CLIP)
    ff = F.FloatFilter(s, np.zeros((1, 4)))
    x, u_prev, xs, us = x0.copy(), 0.0, [], []
    for k in range(steps):
        z = np.array([x[0] + noise[k, 0], x[2] + noise[k, 1]])
        ff.step(np.array([[u_prev]]), z.reshape(1, -1))
        u = float(np.clip(-K @ ff.x[0], -umax, umax))
        xs.append(x.copy())
        us.append(u)
        x = rk4_fixed_step(pendulum_dynamics, x, u, DT, PENDULUM_PARAMS) + noise[k, 2:]
        u_prev = u
    return np.array(xs), np.array(us)


def cost(xs, us):
    Q = np.diag(PENDULUM_LQR_PARAMS["Q_diag"])
    R = PENDULUM_LQR_PARAMS["R_val"]
    return float(np.einsum("ki,ij,kj->", xs, Q, xs) + R * np.sum(us ** 2))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("log")
    ap.add_argument("--noise", default=str(ROOT / "sw" / "vectors" / "kf_plant_noise.txt"))
    ap.add_argument("--json", default="")
    a = ap.parse_args()
    (ez0, ez1, eu), x0, noise = read_noise(a.noise)
    k, x_log, zw, uw = read_log(a.log)
    steps = len(k)
    ok = bool(np.all(k == np.arange(steps)))

    # 1. plant
    x = x0.copy()
    x_ref, z_ref = [], []
    for i in range(steps):
        x_ref.append(x.copy())
        z_ref.append([sensor(x[0] + noise[i, 0], ez0), sensor(x[2] + noise[i, 1], ez1)])
        x = rk4_fixed_step(pendulum_dynamics, x, float(uw[i]) * 2.0 ** eu, DT, PENDULUM_PARAMS) + noise[i, 2:]
    x_ref, z_ref = np.array(x_ref), np.array(z_ref)
    scale = np.max(np.abs(x_ref), axis=0)
    plant_rel = float(np.max(np.abs(x_log - x_ref) / scale))
    plant_exact = int(np.sum(x_log != x_ref))
    z_bad = int(np.sum(zw != z_ref))

    # 2. firmware: the accelerator (bit-exact model) and the integer LQR on the logged sensor words
    s, r, prog, se = G.setup()
    lq = G.lqr_consts(s, se)
    fx = G.new_filter(s, prog, se, np.zeros(4))
    u_prev, u_bad, first_bad = 0, 0, None
    for i in range(steps):
        fx.step(np.array([[u_prev * 2.0 ** se["u"]]]),
                np.array([[zw[i, 0] * 2.0 ** se["z0"], zw[i, 1] * 2.0 ** se["z1"]]]))
        xw, _ = fx.output("x", se["x"])
        u = G.lqr_word(lq["K_q"], xw.reshape(-1), lq["LQR_SHIFT"], lq["U_MAX_Q"])
        if u != uw[i]:
            u_bad += 1
            first_bad = i if first_bad is None else first_bad
        u_prev = int(uw[i])
    diverged = bool(fx.div_flag[0])

    # 3. control quality, against the float loop on the same plant and noise
    us_fix = uw * 2.0 ** eu
    xf, uf = float_loop(s, x0, noise, eu, steps)
    peak = float(np.max(np.abs(x_log[:, 2])))
    res = {"schema": "kf-loop-check-v1", "log": a.log, "samples": steps,
           "plant": {"max_rel_diff": plant_rel, "words_differing": plant_exact, "sensor_words_differing": z_bad},
           "firmware": {"actuator_words_differing": u_bad, "first_differing": first_bad, "model_diverged": diverged},
           "control": {"J_fixed": cost(x_log, us_fix), "J_float": cost(xf, uf),
                       "peak_theta_fixed": peak, "peak_theta_float": float(np.max(np.abs(xf[:, 2]))),
                       "final_state_fixed": x_log[-1].tolist(), "u_saturated_samples": int(np.sum(np.abs(uw) >= lq["U_MAX_Q"]))}}
    res["control"]["J_ratio"] = res["control"]["J_fixed"] / res["control"]["J_float"]
    ok = ok and plant_rel <= 1e-9 and z_bad == 0 and u_bad == 0 and not diverged and peak < THETA_LIMIT
    res["pass"] = ok
    if a.json:
        pathlib.Path(a.json).write_text(json.dumps(res, indent=1) + "\n")
    print(f"plant: {steps} samples, max relative state difference {plant_rel:.1e} ({plant_exact} doubles differ), "
          f"{z_bad} sensor words differ")
    print(f"firmware: {u_bad} of {steps} actuator words differ from the bit-exact model")
    c = res["control"]
    print(f"control: J {c['J_fixed']:.4f} (float loop {c['J_float']:.4f}, ratio {c['J_ratio']:.4f}), "
          f"peak |theta| {c['peak_theta_fixed']:.4f} rad (float {c['peak_theta_float']:.4f})")
    print("PASS" if ok else "FAIL")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
