#!/usr/bin/env python3
"""Debug-mode lockstep: random halts and single steps on the RV32I core against tests/iss.py (Phase 4).

    python3 tests/debug_lockstep.py [--config zicsr_mc] [--count N] [--seed S] [--gap G] [--jobs J]

Programs are RV32IMC_Zicsr's constrained-random lockstep programs (RV32IMC_Zicsr/tests/random_v2.py: M, C, CSRs, traps,
interrupts, MMIO timing modes). tb_core.v is built with RV32I_DEBUG_TB (core EN_DEBUG = 1), whose driver
halts the hart at random cycles (mean gap G), reads dpc, dcsr and x1..x31 through the debug register
port, takes 0-3 single steps (logging each), and resumes. Two checks per run:

  1. transparency: the commit trace (register writes, stores, traps) and the retired-instruction count
     still equal the ISS's, which knows nothing about the halts (RV32IMC_Zicsr's lockstep.compare);
  2. precision: at every halt and step, the logged state (dpc, x1..x31) equals the ISS's state at the
     same number of retired instructions (one of the ISS states with that count: around a trap the
     count does not change), and dcsr.cause is 3 after a halt request and 4 after a step.

Results: results/debug_lockstep/<run>.json and results/debug_lockstep_<config>_summary.json.
"""
import argparse
import concurrent.futures as cf
import json
import pathlib
import random
import subprocess
import sys
import time

HERE = pathlib.Path(__file__).resolve().parent
ROOT = HERE.parent                                   # rv_debug
TESTS = ROOT.parent / "RV32IMC_Zicsr" / "tests"
sys.path.insert(0, str(TESTS))
import iss  # noqa: E402
import lockstep  # noqa: E402
import random_v2  # noqa: E402
import run_tests as rt  # noqa: E402

BUILD = ROOT / "build" / "debug_lockstep"
RESULTS = ROOT / "results"


class SnapIss(iss.Iss):
    """The ISS, recording (pc, x) before every step taken at a wanted retired-instruction count."""

    def __init__(self, *a, want=(), **k):
        super().__init__(*a, **k)
        self.want = set(want)
        self.snaps = {}

    def step(self):
        if self.instret in self.want:
            self.snaps.setdefault(self.instret, []).append((self.pc, tuple(self.x)))
        super().step()

    def run(self):
        super().run()
        if self.instret in self.want:            # the halt loop: the final state
            self.snaps.setdefault(self.instret, []).append((self.pc, tuple(self.x)))
        return self


def read_collisions(path):
    """The tb's final 'C <n>' line: cycles where a debug tag and an enabled interrupt met in ID."""
    for ln in open(path):
        f = ln.split()
        if len(f) == 2 and f[0] == "C":
            return int(f[1])
    return 0


def read_dlog(path):
    out = []
    for ln in open(path):
        f = ln.split()
        if f and f[0] == "D" and len(f) == 35:     # (the run may end in the middle of a dump)
            out.append((int(f[1]), int(f[2], 16), int(f[3]), tuple([0] + [int(v, 16) for v in f[4:]])))
    return out


TRACE_FIELDS = {"R": 4, "S": 5, "X": 5, "N": 3}


def read_trace_whole(path):
    """lockstep.read_trace on the complete lines only (a run stopped by its cycle limit can end mid-line;
    the missing tail then shows up as a trace-length mismatch, i.e. a failure, not a parser crash)"""
    whole = path.with_suffix(".trace_whole")
    with open(path) as src, open(whole, "w") as dst:
        for ln in src:
            f = ln.split()
            if f and TRACE_FIELDS.get(f[0]) == len(f) and ln.endswith("\n"):
                dst.write(ln)
    r = lockstep.read_trace(whole)
    whole.unlink()
    return r


def one(seed, a, vvp):
    config = a.config
    g = random_v2.GenV2(seed, a.length, config)
    src = g.program()
    name = f"dbg_{config}_{seed}"
    BUILD.mkdir(parents=True, exist_ok=True)
    s_path, hexf = BUILD / f"{name}.s", BUILD / f"{name}.hex"
    s_path.write_text(src)
    r = subprocess.run([sys.executable, str(rt.ROOT / "asm.py"), str(s_path), str(hexf)], capture_output=True,
                       text=True, stdin=subprocess.DEVNULL)
    if r.returncode:
        raise RuntimeError(f"seed {seed}: assembly failed: {r.stdout}{r.stderr}")
    rr = random.Random(seed * 7919)
    mode = rr.choice(list(rt.MMIO_MODES))
    outdir = RESULTS / a.out
    outdir.mkdir(parents=True, exist_ok=True)
    dlog = BUILD / f"{name}.dlog"
    extra = {"dbg_log": str(dlog), "dbg_gap": a.gap, "dbg_seed": seed, "dbg_irqsync": int(a.irqsync)}
    if g.irq_rand:
        extra["irq_rand"] = g.irq_rand
    checks = "8 0 0\n" if g.precise else "3 0 0000000b\n"
    chkf = BUILD / f"{name}.chk"
    chkf.write_text(checks)
    trace = BUILD / f"{name}.trace"
    try:
        est = lockstep.run_iss(hexf, None, a.ram_aw, config, max_steps=1_000_000).instret
    except Exception:  # noqa: BLE001 - only a cycle-budget estimate
        est = 200000
    plus = {**rt.MMIO_MODES[mode], **extra, "trace": str(trace), "max_cycles": max(400000, 20 * est + 200000)}
    d = rt.run_one(vvp, name, hexf, chkf, mode, plus, seed, outdir, a.ram_aw, config=config)
    for k in ("trace", "max_cycles", "dbg_log"):
        d["config"].pop(k, None)
    rtl = read_trace_whole(trace) if trace.exists() else ([], [], [], [])
    events = read_dlog(dlog) if dlog.exists() else []
    want = [e[0] for e in events]
    bad = []
    try:
        flags = rt.config_flags(config)
        kw = {"nondet": rtl[3], "rtl_traps": rtl[2]} if flags["precise"] else {}
        sim = SnapIss(iss.read_hex(hexf), None, a.ram_aw, max_steps=5_000_000, want=want, **flags, **kw).run()
        tmis, why, (iss_r, iss_s, iss_x) = lockstep.compare(sim, rtl, d["counts"]["instret"])
        d["counts"].update(trace_reg_events=len(iss_r), trace_store_events=len(iss_s), trace_trap_events=len(iss_x),
                           trace_nondet_values=len(rtl[3]), trace_mismatches=tmis, iss_instret=sim.instret)
        if tmis:
            bad.append(why)
        prev = None
        for i, (n, dpc, cause, x) in enumerate(events):
            states = sim.snaps.get(n, [])
            if (dpc, x) not in states:
                pcs = [hex(s[0]) for s in states]
                if not states:
                    bad.append(f"event {i}: instret {n}: no ISS state with this count")
                else:
                    regs = [r for s in states if s[0] == dpc
                            for r in range(32) if s[1][r] != x[r]][:4]
                    bad.append(f"event {i}: instret {n} dpc {dpc:#x} cause {cause}: ISS pcs {pcs}, "
                               f"differing regs {regs}")
            if cause not in (3, 4):
                bad.append(f"event {i}: unexpected dcsr.cause {cause}")
            if cause == 4 and prev is not None and n - prev not in (0, 1):
                bad.append(f"event {i}: a step retired {n - prev} instructions")
            prev = n
    except Exception as e:  # noqa: BLE001 - an ISS failure is a failure of the run
        bad.append(f"ISS: {e}")
    collide = read_collisions(dlog) if dlog.exists() else 0
    halts = sum(1 for e in events if e[2] != 4)
    steps = len(events) - halts
    d["test"] = "debug_lockstep"
    d["counts"].update(debug_halts=halts, debug_steps=steps, debug_state_mismatches=len(bad),
                       debug_irq_collisions=collide)
    if bad:
        d["result"] = "FAIL"
        d["first_failure"] = d["first_failure"] or bad[0]
    d["config"]["dbg_gap"] = a.gap
    (outdir / f"{d['run_id']}.json").write_text(json.dumps(d, indent=1) + "\n")
    for f in (dlog, trace):
        if d["result"] == "PASS":
            f.unlink(missing_ok=True)
    return d


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--config", default="zicsr_mc", choices=["zicsr", "zicsr_m", "zicsr_mc"])
    ap.add_argument("--count", type=int, default=100)
    ap.add_argument("--seed", type=int, default=8000)
    ap.add_argument("--length", type=int, default=250)
    ap.add_argument("--gap", type=int, default=200)
    ap.add_argument("--jobs", type=int, default=4)
    ap.add_argument("--ram-aw", type=int, default=rt.DEFAULT_RAM_AW)
    ap.add_argument("--rtl-dir", default=None, help="a copy of RV32IMC_Zicsr/src (mutation runs)")
    ap.add_argument("--out", default="debug_lockstep", help="results subdirectory and summary name")
    ap.add_argument("--irqsync", action="store_true",
                    help="raise half of the halt requests in the cycle an interrupt becomes pending")
    a = ap.parse_args()
    rt.BUILD = BUILD
    t0 = time.time()
    vvp = rt.compile_tb(a.ram_aw, rtl_dir=a.rtl_dir, tag="_dbg" + ("" if a.out == "debug_lockstep" else "_" + a.out),
                        config=a.config, defines=("RV32I_DEBUG_TB",))
    res = []
    with cf.ThreadPoolExecutor(max_workers=a.jobs) as ex:
        for d in ex.map(lambda s: one(s, a, vvp), range(a.seed, a.seed + a.count)):
            res.append(d)
            if d["result"] != "PASS":
                print(f"FAIL {d['run_id']}: {d['first_failure']}", flush=True)
    keys = ["instret", "debug_halts", "debug_steps", "debug_state_mismatches", "debug_irq_collisions", "trace_reg_events",
            "trace_store_events", "trace_trap_events", "trace_mismatches", "interrupts"]
    tot = {k: sum(d["counts"].get(k) or 0 for d in res) for k in keys}
    tot.update(runs=len(res), pass_=sum(d["result"] == "PASS" for d in res))
    tot["pass"] = tot.pop("pass_")
    tot["fail"] = tot["runs"] - tot["pass"]
    summ = {"schema": "rtl-regression-summary-v1", "project": "rv_debug", "suite": f"debug_lockstep_{a.config}",
            "config": a.config, "seeds": [a.seed, a.seed + a.count - 1], "gap": a.gap, "irqsync": a.irqsync,
            "wall_s": round(time.time() - t0, 1), "totals": tot,
            "failed_runs": [{"run_id": d["run_id"], "failure": d["first_failure"]} for d in res if d["result"] != "PASS"]}
    (RESULTS / f"{a.out}_{a.config}_summary.json").write_text(json.dumps(summ, indent=1) + "\n")
    print(f"debug_lockstep {a.config}: {tot['pass']}/{tot['runs']} passed, {tot['instret']} instructions, "
          f"{tot['debug_halts']} halts, {tot['debug_steps']} steps, {tot['debug_state_mismatches']} state "
          f"mismatches, {tot['trace_mismatches']} trace mismatches, {tot['interrupts']} interrupts, "
          f"{tot['debug_irq_collisions']} halt/interrupt collisions")
    return 0 if tot["fail"] == 0 else 1


if __name__ == "__main__":
    raise SystemExit(main())
