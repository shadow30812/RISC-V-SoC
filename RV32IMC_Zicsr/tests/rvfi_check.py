#!/usr/bin/env python3
"""Simulation check of the core's RVFI port (the riscv-formal interface).

    python3 tests/rvfi_check.py [--configs zicsr,zicsr_m,zicsr_mc] [--random N] [--rtl-dir DIR]

Before the formal proofs (formal/run_formal.py) rely on the RVFI records,
this script checks them on real programs: every directed program of each
precise configuration and N random_v2 programs (with interrupts) run on
tb_core.v built with -DRISCV_FORMAL, which dumps one line per record
(+rvfi) next to the commit trace (+trace). Per run:

  order     the records are numbered 0, 1, 2, ... without gaps
  pc chain  each record's pc_rdata is the previous record's pc_wdata,
            unless it carries rvfi_intr (first instruction of a handler)
  regs      every rs1 / rs2 value equals the last rd value RVFI reported
            for that register (all registers start at 0)
  rd        the RVFI register writes are exactly the trace's "R" events
            (pc, rd, value), in order
  stores    the RVFI stores are exactly the trace's "S" events (pc and
            byte-enabled data)
  traps     every exception in the trace ("X", mcause bit 31 clear) is an
            RVFI record with rvfi_trap at that PC; every interrupt is
            followed by a record with rvfi_intr (the counts must agree)

Output: tests/results/rvfi_check.json.
"""

import argparse
import concurrent.futures as cf
import json
import pathlib
import subprocess
import sys

import lockstep
import random_v2
import run_tests as rt

PRECISE = [c for c in rt.CONFIGS if rt.config_flags(c)["precise"]]


def read_rvfi(path):
    recs = []
    for ln in open(path):
        f = ln.split()
        # order, trap, intr and the register numbers are decimal, the rest hex
        h = [int(x, 10 if i in (4, 5, 6, 8, 10) else 16) for i, x in enumerate(f[1:], 1)]
        recs.append({"order": int(f[0]), "pc": h[0], "npc": h[1], "insn": h[2], "trap": h[3], "intr": h[4],
                     "rs1": h[5], "rs1_v": h[6], "rs2": h[7], "rs2_v": h[8], "rd": h[9], "rd_v": h[10],
                     "addr": h[11], "rmask": h[12], "wmask": h[13], "rdata": h[14], "wdata": h[15]})
    return recs


def check(recs, trace):
    """-> list of error strings (empty = pass)"""
    r_ev, s_ev, x_ev, _ = trace
    err = []
    regs = [0] * 32
    prev = None
    for i, r in enumerate(recs):
        if r["order"] != i:
            err.append(f"order: record {i} has order {r['order']}")
            break
        if prev is not None and not r["intr"] and r["pc"] != prev["npc"]:
            err.append(f"pc chain: order {i} pc {r['pc']:08x} after pc_wdata {prev['npc']:08x}")
        for a, v in (("rs1", "rs1_v"), ("rs2", "rs2_v")):
            if r[a] and r[v] != regs[r[a]]:
                err.append(f"regs: order {i} pc {r['pc']:08x} {a}=x{r[a]} reads {r[v]:08x}, "
                           f"last written {regs[r[a]]:08x}")
        if r["rd"]:
            regs[r["rd"]] = r["rd_v"]
        prev = r
        if len(err) > 5:
            break
    rd = [(r["pc"], r["rd"], r["rd_v"]) for r in recs if r["rd"]]
    if rd != r_ev:
        d = lockstep.first_diff(rd, r_ev)
        err.append(f"rd: record {d[0]}: RVFI {d[1]}, trace {d[2]}")
    st = [(r["pc"], r["wmask"], _masked(r["wdata"], r["wmask"])) for r in recs if r["wmask"]]
    st_tr = [(pc, 0xF if be == "f" else be, _masked(data, 0xF if be == "f" else be)) for pc, _, data, be in
             ((s[0], s[1], s[2], s[3]) for s in s_ev)]
    if st != st_tr:
        d = lockstep.first_diff(st, st_tr)
        err.append(f"stores: record {d[0]}: RVFI {d[1]}, trace {d[2]}")
    traps = [r["pc"] for r in recs if r["trap"]]
    exc = [x[0] for x in x_ev if not x[1] >> 31]
    if traps != exc:
        err.append(f"traps: RVFI {len(traps)} at {[hex(p) for p in traps[:4]]}, trace {len(exc)}")
    n_int = sum(1 for x in x_ev if x[1] >> 31)
    n_intr = sum(r["intr"] for r in recs)
    if n_intr != len(exc) + n_int and n_intr != len(exc) + n_int - 1:  # the last trap may end the run
        err.append(f"intr: {n_intr} records with rvfi_intr for {len(exc)} exceptions + {n_int} interrupts")
    return err


def _masked(v, m):
    return sum(((v >> (8 * b)) & 0xFF) << (8 * b) for b in range(4) if m >> b & 1)


def run(vvp, name, hexf, chkf, plus, outdir, config, ram_aw):
    bdir = rt.BUILD / "rvfi_check"
    trace, rvfi = bdir / f"{name}.trace", bdir / f"{name}.rvfi"
    p = dict(plus, trace=str(trace), rvfi=str(rvfi), max_cycles=400000)
    d = rt.run_one(vvp, name, hexf, chkf, "rvfi", p, 1, outdir, ram_aw, config=config)
    recs = read_rvfi(rvfi)
    # (the commit trace's store data field is a hex string for MMIO byte enables "f")
    tr = _read_trace(trace)
    err = check(recs, tr)
    return {"name": name, "config": config, "records": len(recs), "tb_result": d["result"],
            "trap_records": sum(r["trap"] for r in recs), "intr_records": sum(r["intr"] for r in recs),
            "loads": sum(1 for r in recs if r["rmask"]), "stores": sum(1 for r in recs if r["wmask"]),
            "errors": err, "pass": d["result"] == "PASS" and not err}


def _read_trace(path):
    r, s, x, n = [], [], [], []
    for ln in open(path):
        f = ln.split()
        if f[0] == "R":
            r.append((int(f[1], 16), int(f[2]), int(f[3], 16)))
        elif f[0] == "S":
            s.append((int(f[1], 16), int(f[2], 16), int(f[3], 16), "f" if f[4] == "f" else int(f[4], 16)))
        elif f[0] == "X":
            x.append((int(f[1], 16), int(f[2], 16), int(f[3], 16), int(f[4])))
    return r, s, x, n


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--configs", default=",".join(PRECISE))
    ap.add_argument("--random", type=int, default=20)
    ap.add_argument("--rtl-dir", default=None)
    ap.add_argument("--jobs", type=int, default=4)
    a = ap.parse_args()
    ram_aw = rt.DEFAULT_RAM_AW
    bdir = rt.BUILD / "rvfi_check"
    bdir.mkdir(parents=True, exist_ok=True)
    outdir = rt.RESULTS / "rvfi_check"
    outdir.mkdir(parents=True, exist_ok=True)
    jobs = []
    for config in a.configs.split(","):
        vvp = rt.compile_tb(ram_aw, rtl_dir=a.rtl_dir, tag="_rvfi", config=config, defines=("RISCV_FORMAL",))
        for name in rt.core_programs(config):
            src, exp = rt.TESTS / "programs" / f"{name}.s", rt.TESTS / "programs" / f"{name}.exp"
            hexf, chkf = bdir / f"{name}.hex", bdir / f"{name}_{config}.chk"
            r = subprocess.run([sys.executable, str(rt.ROOT / "asm.py"), str(src), str(hexf)],
                               capture_output=True, text=True)
            if r.returncode:
                sys.exit(r.stdout + r.stderr)
            checks, _ = rt.parse_exp(exp)
            chkf.write_text("\n".join(checks) + "\n")
            irq = rt.exp_field(exp, "IRQ")
            jobs.append((vvp, f"{name}_{config}", hexf, chkf, {"irq_rand": int(irq)} if irq else {}, config))
        for seed in range(3000, 3000 + a.random):
            g = random_v2.GenV2(seed, 250, config)
            s_path, hexf = bdir / f"rand_{config}_{seed}.s", bdir / f"rand_{config}_{seed}.hex"
            s_path.write_text(g.program())
            r = subprocess.run([sys.executable, str(rt.ROOT / "asm.py"), str(s_path), str(hexf)],
                               capture_output=True, text=True)
            if r.returncode:
                sys.exit(r.stdout + r.stderr)
            chkf = bdir / "none.chk"
            chkf.write_text("8 0 0\n")
            jobs.append((vvp, f"rand_{config}_{seed}", hexf, chkf, {"irq_rand": g.irq_rand} if g.irq_rand else {},
                         config))
    with cf.ThreadPoolExecutor(max_workers=a.jobs) as ex:
        res = list(ex.map(lambda j: run(j[0], j[1], j[2], j[3], j[4], outdir, j[5], ram_aw), jobs))
    for d in res:
        if not d["pass"]:
            print(f"FAIL {d['name']} ({d['tb_result']}): {d['errors'][:3]}")
    n_pass = sum(d["pass"] for d in res)
    summary = {"schema": "rvfi-check-v1", "runs": len(res), "pass": n_pass,
               **{k: sum(d[k] for d in res) for k in ("records", "trap_records", "intr_records", "loads", "stores")},
               "results": res}
    (rt.RESULTS / "rvfi_check.json").write_text(json.dumps(summary, indent=1) + "\n")
    print(f"rvfi_check: {n_pass}/{len(res)} runs pass, {summary['records']} RVFI records checked "
          f"({summary['trap_records']} traps, {summary['intr_records']} handler entries, "
          f"{summary['loads']} loads, {summary['stores']} stores)")
    return 0 if n_pass == len(res) else 1


if __name__ == "__main__":
    raise SystemExit(main())
