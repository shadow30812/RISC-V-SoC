#!/usr/bin/env python3
"""Firmware data for kf_accel in the SoC (v2.1, docs/kf_integration.md), from deps/kf_accel's own Python.

    python3 sw/gen_kf.py [--steps 200] [--loop-steps 500] [--seed 7]

Writes
  sw/vectors/kf_cartpole.h    the program image (every host write the accelerator's block test makes before
                              its first step: descriptors, microcode, exponents, initial matrices), the
                              open-loop test vectors (inputs and the expected estimate words of every step,
                              P at the end, from kf_fixed.FixedFilter), and the fixed-point LQR constants
  sw/vectors/kf_cartpole_f64.h   the soft-float baseline's data: the model in double, the first F64_STEPS
                              inputs as doubles (the same quantized words), and kf_float.FloatFilter's
                              estimate after each of those steps (standard form, upper-stored P)
  sw/vectors/kf_plant_noise.txt  the plant's initial state and noise for the closed loop (tb/plant_io.sv)
  sw/vectors/kf_cartpole.json    the same numbers for scripts/kf_check_loop.py

Formats (all from the program's static exponents, as the block test uses them):
  u      the force, LSB 2^E_U; also the plant's actuator word
  z0, z1 the sensor words, LSB 2^E_Z0 / 2^E_Z1; the plant's sensors deliver them in this format
  x      the estimate as OUT delivers it, LSB 2^OUT_EXP
LQR (kf_integration.md section 6.1): u_q = -rne(sum K_q[j] x_q[j], LQR_SHIFT), clamped to +-U_MAX_Q, with
K_q = rint(K / 2^E_K) and E_K chosen so that max |K_q| uses 17 bits.
"""

import argparse
import json
import pathlib
import struct
import sys

import numpy as np

SW = pathlib.Path(__file__).resolve().parent
KF = SW.parent / "deps" / "kf_accel" / "python"
sys.path.insert(0, str(KF))
import kf_fixed as X  # noqa: E402
import kf_float as F  # noqa: E402
import kf_program  # noqa: E402
import kf_systems  # noqa: E402
import numerics_study as N  # noqa: E402
import uasm  # noqa: E402

W, LANES, DEPTH = 18, 4, 256
U_CLIP = 20.0                     # PyControls PRESET_SIM_PARAMS lqr_clip (N)
X0_TRUE = (0.0, 0.0, 0.1, 0.0)    # PyControls' run_linear_simulation start (kf_systems.cartpole)


def rne_shift(a, sh):
    """a / 2^sh rounded half to even (integers), as the firmware's kf_rne64 does"""
    q = a >> sh
    rem = a - (q << sh)
    half = 1 << (sh - 1)
    return q + (1 if rem > half or (rem == half and (q & 1)) else 0)


def lqr_word(K_q, x_words, shift, umax):
    acc = sum(int(k) * int(x) for k, x in zip(K_q, x_words))
    u = -rne_shift(acc, shift)
    return max(-umax, min(umax, u))


def setup():
    s = N.system_by_name("cartpole")
    r = uasm.assemble(s["n"], s["m"], s["p"], "standard", LANES, depth=DEPTH)
    prog = uasm.decode(r["words"], r["names"])
    se = X.static_exponents(X.profile(s, "joseph"), W, consts=F.constants(s).keys())
    return s, r, prog, se


def new_filter(s, prog, se, x0):
    return X.FixedFilter(s, np.asarray(x0, float).reshape(1, -1), X.Format(W, "bfp", "even", "standard", "upper", se),
                         prog=prog)


def host_writes(r, fx, se, prog):
    """(word offset, value) of every write before the first step, in the block test's order"""
    ids = r["ids"]
    out = [(0x40 + i, r["desc"][i]) for i in range(32)]
    out += [(0x80 + a, r["words"][a] if a < len(r["words"]) else 0) for a in range(64)]
    for k in fx.mant:
        if k not in ids:
            continue
        out.append((0x60 + ids[k], int(fx.exp[k][0])))
        for i in range(fx.mant[k].shape[1]):
            for c in range(fx.mant[k].shape[2]):
                out.append((0x800 + ids[k] * 64 + i * 8 + c, int(fx.mant[k][0, i, c])))
    for k in [o[1] for o in prog if o[0] == "input"]:
        out.append((0x60 + ids[k], int(se[k])))
    return out


def lqr_consts(s, se):
    K = np.asarray(s["K_lqr"]).reshape(-1)
    e_k = int(np.floor(np.log2(np.max(np.abs(K))))) - 16
    K_q = [int(v) for v in np.rint(np.ldexp(K, -e_k)).astype(np.int64)]
    shift = se["u"] - e_k - se["x"]
    lim = (1 << (W - 1)) - 1
    umax = min(lim, int(np.floor(U_CLIP / 2.0 ** se["u"])))
    return {"K": K.tolist(), "E_K": e_k, "K_q": K_q, "LQR_SHIFT": int(shift), "U_MAX_Q": umax,
            "K_quant_rel_err": float(np.max(np.abs(np.ldexp(np.asarray(K_q, float), e_k) - K) / np.abs(K)))}


def c_array(name, ctype, vals, per_line=8):
    lines = [f"static const {ctype} {name}[{len(vals)}] = {{"]
    for i in range(0, len(vals), per_line):
        lines.append("  " + ", ".join(str(v) for v in vals[i:i + per_line]) + ",")
    lines.append("};")
    return "\n".join(lines)


def hexd(v):
    return struct.unpack("<Q", struct.pack("<d", float(v)))[0]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--steps", type=int, default=200, help="open-loop steps (kf_open_loop)")
    ap.add_argument("--loop-steps", type=int, default=500, help="closed-loop samples (kf_loop)")
    ap.add_argument("--seed", type=int, default=7)
    ap.add_argument("--f64-steps", type=int, default=50, help="steps of the soft-float baseline (kf_sw_double)")
    ap.add_argument("--noise-seeds", default="7,11,13,17,19",
                    help="closed-loop noise seeds: kf_plant_noise_s<seed>.txt each (the first is also kf_plant_noise.txt)")
    a = ap.parse_args()
    s, r, prog, se = setup()
    ids = r["ids"]
    n, m, p = s["n"], s["m"], s["p"]
    lq = lqr_consts(s, se)
    cyc = kf_program.cost_rtl(prog, n, m, p, LANES, w=W)

    # ---- open loop: the study's truth (one seed), the filter started from 0
    fx = new_filter(s, prog, se, np.zeros(n))
    writes = host_writes(r, fx, se, prog)
    ins, outs = [], []
    KIN = p + m
    for _, _, u, z in kf_systems.simulate(s, [a.seed], a.steps):
        um, _ = X.quantize(u.reshape(1, -1, 1), np.full(1, se["u"]), W)
        zm = [X.quantize(z[:, i].reshape(1, 1, 1), np.full(1, se[f"z{i}"]), W)[0] for i in range(m)]
        ins += [int(v) for v in um.reshape(-1)] + [int(zz.reshape(-1)[0]) for zz in zm]
        fx.step(u, z)
        ow, _ = fx.output("x", se["x"])
        outs += [int(v) for v in ow.reshape(-1)]
    P_words = [int(v) for v in fx.mant["P"][0].reshape(-1)]
    out_sat = 0  # the open-loop run never saturates an output (checked below)
    assert int(fx.sat_count[0]) == 0 and not fx.div_flag[0], "the open-loop vectors are meant to be clean"

    # ---- closed-loop plant noise: x0, then per sample v0 v1 (sensor), w0..w3 (process)
    sr = np.sqrt(s["r"])
    sq = np.sqrt(np.diag(s["Q"]))
    seeds = [int(v) for v in a.noise_seeds.split(",")]
    for i, ns in enumerate(seeds):
        rng = np.random.default_rng([ns, 61])
        noise = [np.concatenate([rng.normal(size=m) * sr, rng.normal(size=n) * sq]) for _ in range(a.loop_steps)]
        for nf in [SW / "vectors" / f"kf_plant_noise_s{ns}.txt"] + ([SW / "vectors" / "kf_plant_noise.txt"] if i == 0 else []):
            nf.parent.mkdir(parents=True, exist_ok=True)
            with open(nf, "w") as f:
                f.write(f"{se['z0']} {se['z1']} {se['u']} {a.loop_steps}\n")
                f.write(" ".join(f"{hexd(v):016x}" for v in X0_TRUE) + "\n")
                for row in noise:
                    f.write(" ".join(f"{hexd(v):016x}" for v in row) + "\n")

    cfg = (8 << 24) | (8 << 17) | (1 << 16) | (LANES << 8) | W   # kf_top CONFIG for DEPTH 256 (rtl/kf_top.sv)
    h = ["// kf_cartpole.h -- generated by sw/gen_kf.py from deps/kf_accel (do not edit)",
         "#ifndef KF_CARTPOLE_H", "#define KF_CARTPOLE_H", "#include <stdint.h>", "",
         f"#define KF_N {n}", f"#define KF_M {m}", f"#define KF_P {p}", f"#define KF_N_IN {p + m}",
         f"#define KF_OUT_EXP ({se['x']})", f"#define KF_E_U ({se['u']})", f"#define KF_E_Z0 ({se['z0']})",
         f"#define KF_E_Z1 ({se['z1']})", f"#define KF_CYCLES {cyc}       // kf_program.cost_rtl at {LANES} lanes",
         f"#define KF_CONFIG 0x{cfg:08x}u", "#define KF_VERSION_V100 0x00010000u",
         f"#define KF_ID_P {ids['P']}", f"#define KF_ID_X {ids['x']}", f"#define KF_N_WRITES {len(writes)}",
         c_array("kf_write_addr", "uint16_t", [w for w, _ in writes]),
         c_array("kf_write_data", "uint32_t", [f"0x{v & 0xFFFFFFFF:08x}u" for _, v in writes]), "",
         "// open loop: the study's cart-pole truth, seed " + str(a.seed),
         f"#define KF_OL_STEPS {a.steps}",
         c_array("kf_ol_in", "int32_t", ins), c_array("kf_ol_x", "int32_t", outs),
         c_array("kf_ol_P", "int32_t", P_words), f"#define KF_OL_P_EXP ({int(fx.exp['P'][0])})", "",
         "// LQR (kf_integration.md section 6.1)",
         c_array("kf_K_q", "int32_t", lq["K_q"]), f"#define KF_LQR_SHIFT {lq['LQR_SHIFT']}",
         f"#define KF_U_MAX_Q {lq['U_MAX_Q']}", f"#define KF_LOOP_STEPS {a.loop_steps}", "", "#endif", ""]
    (SW / "vectors" / "kf_cartpole.h").write_text("\n".join(h))

    # ---- soft-float baseline: the float64 program on the same quantized inputs
    nf64 = a.f64_steps
    fin = np.array(ins[:KIN * nf64], float).reshape(nf64, KIN)
    scale = np.array([2.0 ** se["u"]] + [2.0 ** se[f"z{i}"] for i in range(m)])
    fin = fin * scale
    ff = F.FloatFilter(s, np.zeros((1, n)))
    xf = []
    for row in fin:
        ff.step(row[:p].reshape(1, p), row[p:].reshape(1, m))
        xf += [float(v) for v in ff.x[0]]
    d = lambda v: f"{float(v):.17g}"
    f64 = ["// kf_cartpole_f64.h -- generated by sw/gen_kf.py (do not edit)", "#ifndef KF_CARTPOLE_F64_H",
           "#define KF_CARTPOLE_F64_H", f"#define KF_F64_STEPS {nf64}",
           c_array("kf_f64_A", "double", [d(v) for v in s["A"].reshape(-1)], 4),
           c_array("kf_f64_B", "double", [d(v) for v in s["B"].reshape(-1)], 4),
           c_array("kf_f64_Q", "double", [d(v) for v in s["Q"].reshape(-1)], 4),
           c_array("kf_f64_H", "double", [d(v) for v in s["H"].reshape(-1)], 4),
           c_array("kf_f64_R", "double", [d(v) for v in s["r"]], 4),
           c_array("kf_f64_P0", "double", [d(v) for v in s["P0"].reshape(-1)], 4),
           c_array("kf_f64_in", "double", [d(v) for v in fin.reshape(-1)], 3),
           c_array("kf_f64_x", "double", [d(v) for v in xf], 4), "#endif", ""]
    (SW / "vectors" / "kf_cartpole_f64.h").write_text("\n".join(f64))
    meta = {"seed": a.seed, "steps": a.steps, "loop_steps": a.loop_steps, "formats": {k: int(se[k]) for k in ("u", "z0", "z1", "x")},
            "cycles": cyc, "lqr": lq, "x0_true": X0_TRUE, "ids": ids, "n_writes": len(writes), "out_sat": out_sat}
    (SW / "vectors" / "kf_cartpole.json").write_text(json.dumps(meta, indent=1) + "\n")
    print(f"kf_cartpole.h: {len(writes)} host writes, {a.steps} open-loop steps, LQR shift {lq['LQR_SHIFT']}, "
          f"K_q {lq['K_q']} (worst relative error {lq['K_quant_rel_err']:.1e}); noise for {a.loop_steps} samples")


if __name__ == "__main__":
    main()
