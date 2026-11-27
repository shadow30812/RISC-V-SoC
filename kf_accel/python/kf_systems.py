"""Benchmark systems for the numerics study (docs/design.md section 2.2).

Each system is a dict with the discrete model (A, B, H, Q, r, P0), the sample
period, and a truth simulator `simulate(seeds, steps)` that yields, step by
step, the true state, the input u and the measurement z for S seeds at once.
The truth is the same for every filter configuration (paired comparison).

(Named kf_systems because PyControls has a package called systems.)
PyControls (../../PyControls) is imported read-only for the cart-pole model,
its LQR gain, its ZOH discretisation and its Kalman noise settings.
"""

import pathlib
import sys

import numpy as np

PYCONTROLS = pathlib.Path(__file__).resolve().parents[2] / "PyControls"
if str(PYCONTROLS) not in sys.path:
    sys.path.insert(0, str(PYCONTROLS))

from core.solver import discretize_zoh            # noqa: E402  (PyControls)
from helpers import config as pc_config            # noqa: E402
from systems.pendulum import InvertedPendulum        # noqa: E402


def _system(name, A, B, H, Q, r, P0, dt, u_fn, x0_fn, note):
    n, p, m = A.shape[0], B.shape[1], H.shape[0]
    return {"name": name, "A": A, "B": B, "H": H, "Q": Q, "r": np.asarray(r, float), "P0": P0,
            "dt": dt, "n": n, "m": m, "p": p, "u_fn": u_fn, "x0_fn": x0_fn, "note": note}


def cartpole(dt=0.01):
    """PyControls' cart-pole linearised about upright, m = 2 (cart position, pole angle).

    Continuous (A, B) from InvertedPendulum with PENDULUM_PARAMS, discretised by
    PyControls' discretize_zoh. Kalman noise from PRESET_SIM_PARAMS (process
    1e-4 I, measurement 0.01 I), P0 = 0.1 I as in PyControls' KalmanFilter.
    The truth runs closed loop under u = -K x_true with K = InvertedPendulum.dlqr_gain()
    (PyControls' dlqr), so the estimator is studied on the trajectories the
    SoC's closed loop will see, and every filter sees the same truth.
    """
    sysm = InvertedPendulum()
    Ac, Bc = sysm.A, sysm.B
    A, B = discretize_zoh(Ac, Bc, dt)
    H = np.array([[1.0, 0, 0, 0], [0, 0, 1.0, 0]])
    Q = np.eye(4) * pc_config.PRESET_SIM_PARAMS["kf_Q_scale"]
    r = [pc_config.PRESET_SIM_PARAMS["kf_R_scale"]] * 2
    K = np.asarray(sysm.dlqr_gain(dt=dt))
    x_init = np.array([0.0, 0.0, 0.1, 0.0])           # PyControls' run_linear_simulation start

    def u_fn(k, x_true, u_noise):
        return -(x_true @ K.T)

    def x0_fn(S, rng):
        return np.tile(x_init, (S, 1))

    s = _system("cartpole", A, B, H, Q, r, np.eye(4) * 0.1, dt, u_fn, x0_fn,
                "PyControls cart-pole, upright, LQR closed loop, z = (x, theta)")
    s["K_lqr"] = K
    return s


def pwm_dac(dt=0.01):
    """The PWM-DAC voltage source of PyControls/HIL_PWM_Firmware (n = m = p = 1).

    PyControls models it as the "battery" system: first order, tau = 0.5 s,
    gain -5/255 V per duty count (systems/battery.py), discretised exactly as
    main.py does (phi = exp(a dt)), with the deployed filter's noise
    (BATTERY_KF: Q = 1e-3, R = 1e-2) and the lab's dt = 0.01. The duty cycle
    is a square wave between 64 and 192 counts with a 4 s period.
    """
    tau, G = 0.5, -5.0 / 255
    a, b = -1.0 / tau, G / tau
    phi = np.exp(a * dt)
    gamma = (phi - 1.0) / a * b
    A, B, H = np.array([[phi]]), np.array([[gamma]]), np.array([[1.0]])
    Q = np.array([pc_config.BATTERY_KF["Q"]])
    r = list(pc_config.BATTERY_KF["R"])
    period = int(round(4.0 / dt))

    def u_fn(k, x_true, u_noise):
        duty = 192.0 if (k % period) < period // 2 else 64.0
        return np.full((x_true.shape[0], 1), duty)

    def x0_fn(S, rng):
        return np.full((S, 1), G * 128.0)

    return _system("pwm_dac", A, B, H, Q, r, np.array([[0.1]]), dt, u_fn, x0_fn,
                   "PyControls PWM-DAC / battery model, BATTERY_KF noise, square-wave duty")


def random_system(n, seed, kind="nominal"):
    """a seeded random stable system; kind selects a stress case.

    nominal: eigenvalues in [0.5, 0.98] (random signs), eigenvector basis with
             condition number <= 2 (an orthogonal matrix times a diagonal in [1, 2]),
             Q = 1e-2 (I + G G^T / n), R diagonal in [1e-2, 1e-1]
    q_small: Q/R = 1e-4 (very confident model)
    q_large: Q/R = 1e4 (filter follows the measurements)
    light:   a complex pole pair at radius 0.999 (lightly damped, near the unit circle)
    ill_p0:  P0 = diag spanning 1e2 ... 1e-2 (ill-conditioned initial covariance)
    nonnormal: an eigenvector basis of random unit columns (condition number ~1e3):
             a strongly non-normal A, whose eigenvalues are very sensitive to
             coefficient quantization. A robustness probe reported outside the
             choice rule (docs/numerics.md), not one of the design's benchmark cases.
    """
    rng = np.random.default_rng(seed)
    m = min(4, max(1, n // 2))
    p = 1 if n < 4 else 2
    eig = rng.uniform(0.5, 0.98, n) * rng.choice([-1, 1], n)
    if kind == "nonnormal":
        T = rng.normal(size=(n, n))
        T /= np.linalg.norm(T, axis=0)
    else:
        Qo, _ = np.linalg.qr(rng.normal(size=(n, n)))
        T = Qo @ np.diag(rng.uniform(1.0, 2.0, n))
    D = np.diag(eig)
    if kind == "light" and n >= 2:
        th = 0.05
        D[:2, :2] = 0.999 * np.array([[np.cos(th), -np.sin(th)], [np.sin(th), np.cos(th)]])
    A = T @ D @ np.linalg.inv(T)
    B = rng.normal(size=(n, p)) * 0.5
    H = rng.normal(size=(m, n))
    H /= np.linalg.norm(H, axis=1, keepdims=True)
    G = rng.normal(size=(n, n)) * 0.3
    Q = 1e-2 * (np.eye(n) + G @ G.T / n)
    r = rng.uniform(1e-2, 1e-1, m)
    if kind == "q_small":       # mean diag(Q) = 1e-4 * mean(r)
        Q = Q / np.trace(Q) * n * 1e-4 * r.mean()
    elif kind == "q_large":     # mean diag(Q) = 1e4 * mean(r)
        r = r * 1e-2
        Q = Q / np.trace(Q) * n * 1e4 * r.mean()
    P0 = np.eye(n)
    if kind == "ill_p0":
        P0 = np.diag(np.logspace(2, -2, n))

    def u_fn(k, x_true, u_noise):
        return u_noise

    def x0_fn(S, rng_x):
        return np.zeros((S, n))

    return _system(f"rand_n{n}_{kind}", A, B, H, Q, r, P0, 1.0, u_fn, x0_fn,
                   f"random stable system, n = {n}, m = {m}, p = {p}, {kind}, seed {seed}")


def all_systems():
    """the benchmark set of the study (docs/numerics.md lists it)"""
    out = [cartpole(), pwm_dac()]
    for n in (2, 3, 4, 6, 8):
        out.append(random_system(n, 100 + n))
    out += [random_system(4, 201, "q_small"), random_system(4, 202, "q_large"),
            random_system(4, 203, "light"), random_system(6, 204, "ill_p0")]
    return out


PROBES = ("rand_n6_nonnormal",)


def probe_systems():
    """systems reported by the study but outside its choice rule"""
    return [random_system(6, 204, "nonnormal")]


def simulate(sysm, seeds, steps):
    """yield (k, x_true (S,n), u (S,p), z (S,m)) for the given seeds.

    x0 of the filter is drawn by the caller from N(x_true0, P0) with the
    same seeds (initial_estimate), so the filter is consistent from step 0.
    Process noise w ~ N(0, Q), measurement noise v ~ N(0, diag r), and the
    random systems' input u ~ N(0, I). The noise of seed s depends only on s,
    never on S or on which other seeds run.
    """
    S = len(seeds)
    n, m = sysm["n"], sysm["m"]
    p = sysm["p"]
    rngs = [np.random.default_rng([s, 1]) for s in seeds]
    Lq = np.linalg.cholesky(sysm["Q"])
    sr = np.sqrt(sysm["r"])
    x = sysm["x0_fn"](S, None).astype(float)
    for k in range(steps):
        noise = np.stack([g.normal(size=n + m + p) for g in rngs])
        u = sysm["u_fn"](k, x, noise[:, n + m:])
        x = x @ sysm["A"].T + u @ sysm["B"].T + noise[:, :n] @ Lq.T
        z = x @ sysm["H"].T + noise[:, n:n + m] * sr
        yield k, x, u, z


def initial_estimate(sysm, seeds):
    """x_hat0 = x_true0 + N(0, P0), per seed (so NEES is chi-square from the first step)"""
    S = len(seeds)
    x0 = sysm["x0_fn"](S, None).astype(float)
    L0 = np.linalg.cholesky(sysm["P0"])
    e = np.stack([np.random.default_rng([s, 3]).normal(size=sysm["n"]) for s in seeds])
    return x0 + e @ L0.T
