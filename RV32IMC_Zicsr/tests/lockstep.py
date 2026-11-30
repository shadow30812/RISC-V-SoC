"""Run a program image on tb_core.v and on the reference ISS, and compare.

run_image() runs the image in each requested MMIO timing mode and checks,
per run:
* tb_core.v's own checks (the .chk lines; by default TOHOST = 1, plus a halt
  with cause 11 in halt mode: the pass report of riscv-tests and sw/crt0.S),
* that the RTL commit trace (register writes, stores and, in precise mode,
  trap entries, in order) and the retired-instruction count equal the ISS's,
* that the ISS reached the same pass report.

The RTL runs first. In precise mode the ISS then replays two kinds of
information it cannot derive itself, both from the RTL trace: values that
depend on time ("N" events: cycle / time / mhpmcounter / mip reads, MMIO
reads of CYCLE, mtime and EXT_IRQ) and the points at which interrupts were
taken ("X" events with mcause bit 31). Everything else the ISS computes from
the program alone, so every register write, store, exception and the
interrupt handlers' effects are still checked independently. In halt mode
nothing is replayed (programs that read the CYCLE register are not
lockstep-comparable there).
"""

import json

import iss
import run_tests as rt

PASS_CHECKS = "4 0 00000001\n3 0 0000000b\n"
PASS_CHECKS_PRECISE = "4 0 00000001\n"


def read_trace(path):
    """-> (register writes, stores, traps, nondeterministic values)"""
    r, s, x, n = [], [], [], []
    for ln in open(path):
        f = ln.split()
        if not f:
            continue
        if f[0] == "R":
            r.append((int(f[1], 16), int(f[2]), int(f[3], 16)))
        elif f[0] == "S":
            s.append((int(f[1], 16), int(f[2], 16), int(f[3], 16), int(f[4], 16)))
        elif f[0] == "X":
            x.append((int(f[1], 16), int(f[2], 16), int(f[3], 16), int(f[4])))
        elif f[0] == "N":
            n.append((int(f[1], 16), int(f[2], 16)))
    return r, s, x, n


def first_diff(a, b):
    for i, (p, q) in enumerate(zip(a, b)):
        if p != q:
            return i, p, q
    if len(a) != len(b):
        i = min(len(a), len(b))
        return i, a[i] if len(a) > i else None, b[i] if len(b) > i else None
    return None


def compare(sim, rtl, rtl_instret):
    """-> (number of mismatching streams, description of the first one)"""
    rtl_r, rtl_s, rtl_x, _ = rtl
    iss_r = [(e[1], e[2], e[3]) for e in sim.trace if e[0] == "R"]
    iss_s = [(e[1], e[2], e[3], e[4]) for e in sim.trace if e[0] == "S"]
    iss_x = [(e[1], e[2], e[3], e[4]) for e in sim.trace if e[0] == "X"]
    diffs = [("registers", first_diff(rtl_r, iss_r)), ("stores", first_diff(rtl_s, iss_s)),
             ("traps", first_diff(rtl_x, iss_x))]
    bad = [(k, d) for k, d in diffs if d is not None]
    if rtl_instret != sim.instret:
        bad.append(("instret", (rtl_instret, sim.instret)))
    return len(bad), (f"trace mismatch: {bad[0][0]} {bad[0][1]}" if bad else None), (iss_r, iss_s, iss_x)


def run_iss(hexf, dhex, ram_aw, config, rtl=None, max_steps=5_000_000):
    flags = rt.config_flags(config)
    kw = {}
    if rtl is not None and flags["precise"]:
        kw = {"nondet": rtl[3], "rtl_traps": rtl[2]}
    return iss.Iss(iss.read_hex(hexf), iss.read_hex(dhex) if dhex else None, ram_aw, max_steps=max_steps,
                   **flags, **kw).run()


def run_image(vvp, name, hexf, dhex, ram_aw, outdir, bdir, modes=None, extra=None, checks=None, config="rv32i",
              plus_extra=None, seeds=None, chkf=None):
    """chkf: an already written check file holding `checks` (parallel runs of one program share it)"""
    flags = rt.config_flags(config)
    if checks is None:
        checks = PASS_CHECKS_PRECISE if flags["precise"] else PASS_CHECKS
    if chkf is None:
        chkf = bdir / f"{name}.chk"
        chkf.write_text(checks)
    # cycle budget from a first ISS run (without RTL events it may not finish: then a fixed budget;
    # a program waiting for interrupts never finishes there, so the estimate run is kept short)
    try:
        est = run_iss(hexf, dhex, ram_aw, config, max_steps=1_000_000).instret
    except Exception:  # noqa: BLE001 - only an estimate
        est = 200000
    max_cycles = max(200000, 10 * est + 100000)
    rows = []
    for mode, plus in rt.MMIO_MODES.items():
        if modes and mode not in modes:
            continue
        for seed in (seeds or (rt.SEEDS_RANDOM if "mmio_rand" in plus else (1,))):
            trace = bdir / f"{name}_{mode}_{seed}.trace"
            p = {**plus, **(plus_extra or {}), "trace": str(trace), "max_cycles": max_cycles}
            d = rt.run_one(vvp, name, hexf, chkf, mode, p, seed, outdir, ram_aw, dhex=dhex, config=config)
            rtl = read_trace(trace) if trace.exists() else ([], [], [], [])
            trace.unlink(missing_ok=True)
            d["config"].pop("trace", None)
            d["config"].pop("max_cycles", None)
            try:
                sim = run_iss(hexf, dhex, ram_aw, config, rtl)
                tmis, why, (iss_r, iss_s, iss_x) = compare(sim, rtl, d["counts"]["instret"])
                d["iss"] = {"halt_cause": sim.halt_cause, "tohost": sim.tohost, "console": "".join(sim.console),
                            "traps": sim.traps, "interrupts": sim.interrupts}
            except Exception as e:  # noqa: BLE001 - an ISS failure is a lockstep failure
                sim, tmis, why, iss_r, iss_s, iss_x = None, 1, f"ISS: {e}", [], [], []
                d["iss"] = {"error": str(e)}
            d["counts"].update(trace_reg_events=len(iss_r), trace_store_events=len(iss_s),
                               trace_trap_events=len(iss_x), trace_nondet_values=len(rtl[3]),
                               trace_mismatches=tmis, iss_instret=sim.instret if sim else None)
            d.update(extra or {})
            if tmis:
                d["result"] = "FAIL"
                d["first_failure"] = d["first_failure"] or why
            want_cause = None if flags["precise"] else 11
            if sim and checks in (PASS_CHECKS, PASS_CHECKS_PRECISE) and (sim.tohost != 1 or sim.halt_cause != want_cause):
                d["result"] = "FAIL"
                d["first_failure"] = d["first_failure"] or f"ISS: tohost {sim.tohost}, cause {sim.halt_cause}"
            (outdir / f"{d['run_id']}.json").write_text(json.dumps(d, indent=1) + "\n")
            rows.append(d)
    return rows
