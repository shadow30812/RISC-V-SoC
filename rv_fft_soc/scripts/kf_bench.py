#!/usr/bin/env python3
"""kf_accel in the SoC: speedup, throughput, loop rate, control quality and energy (Phases 9-10).

    SOC_CORE=v2m_kf python3 scripts/kf_bench.py [--run d_125_200_v2m_kf]

Reads the logs and loop checks of the soc_kf and soc_kf_metrics suites (results/core_v2m_kf/system/) and,
for energy, Vivado's report_power of the implemented v2.1 SoC (fpga/out/<run>/power.txt, vectorless).
Every cycle count below is a clk_cpu count printed by the firmware (TIMER or mcycle):
  accelerator step   kf_open_loop: inputs pushed to the last estimate word popped, polled and
                     interrupt-driven; the engine alone is CYCLES_LAST_STEP = kf_program.cost_rtl
  batch              kf_batch: 200 steps through the DMA, cycles per step
  software           kf_sw_fixed (bit-exact C) and kf_sw_double (soft-float), mcycle per step, with the
                     core's counters summed over the step calls only (PERF; the checks between steps are
                     outside). mcycle = minstret + the stall counters, so cycles minus the I-cache miss
                     cycles is the same C with a perfect I-cache: a lower bound for software on this core
  closed loop        kf_loop / kf_loop_sw: sensor read to plant advance per sample; the paced runs give
                     the missed deadlines per period
Energy per filter step: E = P * t (t at the implemented 125 MHz), P_accel = total on-chip power, P_sw =
total minus kf_accel's dynamic power (idle while the CPU computes), as scripts/energy_per_frame.py does.
Writes results/core_v2m_kf/bench/kf_bench.json and kf_bench.md.
"""

import argparse
import glob
import json
import re
import sys

import soclib

F_CPU = 125e6


def log(name):
    p = soclib.RESULTS / "system" / "logs" / f"{name}.log"
    return p.read_text() if p.exists() else ""


def num(pat, text, cast=int):
    m = re.search(pat, text)
    return cast(m.group(1)) if m else None


def perf(text, name):
    m = re.search(rf"^PERF {name} (.*)$", text, re.M)
    if not m:
        return None
    keys = ["cycles", "instret", "icache", "dcache", "mmio", "interlock", "mispredict", "div", "trap", "wfi", "other"]
    return dict(zip(keys, (int(v) for v in m.group(1).split())))


def power(run):
    p = soclib.ROOT / "fpga" / "out" / run / "power.txt"
    if not p.exists():
        return None
    txt = p.read_text()
    tot = float(re.search(r"\| Total On-Chip Power \(W\)\s*\|\s*([0-9.]+)", txt).group(1))
    dyn = float(re.search(r"\| Dynamic \(W\)\s*\|\s*([0-9.]+)", txt).group(1))
    conf = re.search(r"\| Confidence Level\s*\|\s*(\w+)", txt).group(1)
    hier = txt.split("By Hierarchy", 1)[-1]
    kf = [float(m.group(1)) for m in re.finditer(r"^\|\s+\S*u_kf\S*\s*\|\s*([0-9.]+)\s*\|", hier, re.M)]
    return {"total_w": tot, "dynamic_w": dyn, "confidence": conf, "kf_dynamic_w": kf[0] if kf else None}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--run", default="d_125_200_v2m_kf")
    a = ap.parse_args()
    meta = json.loads((soclib.ROOT / "sw" / "vectors" / "kf_cartpole.json").read_text())
    ol = log("kf_open_loop@fpga_125_200")
    acc = {"engine": meta["cycles"],
           "poll": num(r"cycles per step: poll (\d+)", ol), "irq": num(r"irq (\d+)", ol),
           "batch": num(r"kf_batch: PASS, steps \d+ cycles \d+ per step (\d+)", log("kf_batch@fpga_125_200"))}
    f64 = (soclib.ROOT / "sw" / "vectors" / "kf_cartpole_f64.h").read_text()
    n_steps = {"sw_fixed": meta["steps"], "sw_double": int(re.search(r"#define KF_F64_STEPS (\d+)", f64).group(1))}
    sw = {}
    for t in ("sw_fixed", "sw_double"):
        text = log(f"kf_{t}@fpga_125_200")
        p = perf(text, t)
        mean = num(rf"kf_{t}: PASS, mcycle per step: mean (\d+)", text)
        if p and mean:
            n = n_steps[t]
            if abs(p["cycles"] / n - mean) > 1:      # the PERF brackets must be the timed steps
                sys.exit(f"{t}: PERF cycles / {n} steps = {p['cycles'] / n:.1f}, but the mean is {mean}")
            # mcycle = minstret + the stall counters holds for each counter, but the counters are read one after
            # another, so each bracket's sum is skewed by the cycles of the reads themselves (a few per bracket)
            skew = sum(v for k, v in p.items() if k != "cycles") - p["cycles"]
            if abs(skew) > 16 * n:
                sys.exit(f"{t}: mcycle and minstret + the stall counters differ by {skew} over {n} brackets")
            sw[t] = {"mean": mean, "steps": n, "read_skew": skew, "instret_per_step": round(p["instret"] / n),
                     "icache_per_step": round(p["icache"] / n),
                     "no_icache_per_step": round((p["cycles"] - p["icache"]) / n), "perf": p}
    loops = {}
    for f in sorted(glob.glob(str(soclib.RESULTS / "system" / "kf_loop*@fpga_125_200.json"))):
        if f.endswith(".loop.json"):
            continue
        r = json.loads(open(f).read())
        name = r["run_id"]
        text = log(name)
        loops[name] = {"result": r["result"], "mean": num(r"cycles per sample: mean (\d+)", text),
                       "max": num(r"max (\d+)", text.split("cycles per sample", 1)[-1]),
                       "check": r.get("loop_check")}
    paced = {}
    for f in sorted(glob.glob(str(soclib.RESULTS / "system" / "logs" / "kf_paced_p*@fpga_125_200.log"))):
        text = open(f).read()
        m = re.search(r"PACED period (\d+) missed (\d+) max_latency (\d+)", text)
        if m:
            per, missed, lat = (int(v) for v in m.groups())
            paced[per] = {"rate_khz": round(F_CPU / per / 1e3, 1), "missed": missed, "max_latency": lat,
                          "pass": "RESULT: PASS" in text}
    pw = power(a.run)
    out = {"schema": "kf-bench-v1", "f_cpu_mhz": F_CPU / 1e6, "accelerator": acc, "software": sw, "loops": loops,
           "paced": paced, "power": pw}
    sp = {}
    if "sw_fixed" in sw and acc["poll"]:
        for t in sw:
            for k in ("engine", "poll", "batch"):
                if acc[k]:
                    sp[f"{t}/{k}"] = round(sw[t]["mean"] / acc[k], 1)
            sp[f"{t}_no_icache/poll"] = round(sw[t]["no_icache_per_step"] / acc["poll"], 1)
    out["speedup"] = sp
    if pw and "sw_fixed" in sw:
        p_sw = pw["total_w"] - (pw["kf_dynamic_w"] or 0.0)
        e = {"accel_poll_uj": pw["total_w"] * acc["poll"] / F_CPU * 1e6,
             "accel_batch_uj": pw["total_w"] * acc["batch"] / F_CPU * 1e6 if acc["batch"] else None,
             **{f"{t}_uj": p_sw * sw[t]["mean"] / F_CPU * 1e6 for t in sw}, "p_sw_w": p_sw}
        out["energy"] = {k: (round(v, 4) if isinstance(v, float) else v) for k, v in e.items()}
    good = [p for p, v in paced.items() if v["missed"] == 0 and v["pass"]]
    out["max_paced_rate_khz"] = round(F_CPU / min(good) / 1e3, 1) if good else None
    d = soclib.RESULTS / "bench"
    d.mkdir(parents=True, exist_ok=True)
    (d / "kf_bench.json").write_text(json.dumps(out, indent=1) + "\n")

    md = ["# kf_accel in the SoC: measured (generated by scripts/kf_bench.py)", "",
          "clk_cpu cycles per cart-pole filter step (n = 4, m = 2), at the implemented 125 MHz:", "",
          "| implementation | cycles per step | µs | vs accelerator (polled) |", "| --- | ---: | ---: | ---: |"]
    rows = [("kf_accel engine (CYCLES_LAST_STEP)", acc["engine"]), ("kf_accel, polled, CPU pushes / pops", acc["poll"]),
            ("kf_accel, interrupt-driven", acc["irq"]), ("kf_accel, DMA batch (throughput)", acc["batch"])]
    for t, label in (("sw_fixed", "fixed-point C, bit-exact (RV32IM)"), ("sw_double", "soft-float double C (RV32IM)")):
        if t in sw:
            rows.append((label, sw[t]["mean"]))
            rows.append((label + ", I-cache misses removed (lower bound)", sw[t]["no_icache_per_step"]))
    for label, c in rows:
        if c:
            md.append(f"| {label} | {c:,} | {c / F_CPU * 1e6:.2f} | {c / acc['poll']:.1f}x |")
    md += ["", "Closed loop (sensor read to plant advance per sample, 500 samples):", "",
           "| run | mean | max | 125 MHz / max (kHz) | actuator words differing | J / J_float | peak \\|θ\\| (rad) |",
           "| --- | ---: | ---: | ---: | ---: | ---: | ---: |"]
    for name, l in loops.items():
        c = l["check"] or {}
        fw = c.get("firmware", {})
        ctl = c.get("control", {})
        md.append(f"| {name} | {l['mean']} | {l['max']} | {F_CPU / l['max'] / 1e3:.1f} | {fw.get('actuator_words_differing')} | "
                  f"{ctl.get('J_ratio', float('nan')):.4f} | {ctl.get('peak_theta_fixed', float('nan')):.4f} |")
    md += ["", "125 MHz / max is an upper bound on the rate of the unpaced loop: pacing adds the timer interrupt and its "
           "I-cache misses (the paced runs below).", "", "Paced by the CLINT timer:", "", "| period (cycles) | rate (kHz) | missed deadlines | max tick-to-actuator latency |",
           "| ---: | ---: | ---: | ---: |"]
    for per, v in sorted(paced.items()):
        md.append(f"| {per} | {v['rate_khz']} | {v['missed']} | {v['max_latency']} |")
    if "energy" in out:
        e = out["energy"]
        md += ["", f"Energy per step (Vivado report_power of {a.run}, vectorless, confidence {pw['confidence']}; "
               f"P_total {pw['total_w']} W, kf_accel dynamic {pw['kf_dynamic_w']} W):", ""]
        md += [f"- accelerator, polled: {e['accel_poll_uj']:.3f} µJ; DMA batch: {e['accel_batch_uj']:.3f} µJ"]
        md += [f"- {t}: {e[t + '_uj']:.2f} µJ ({e[t + '_uj'] / e['accel_poll_uj']:.0f}x)" for t in sw]
    (d / "kf_bench.md").write_text("\n".join(md) + "\n")
    print("\n".join(md))


if __name__ == "__main__":
    sys.exit(main())
