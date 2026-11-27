#!/usr/bin/env python3
"""C firmware regression: sw/tests/*.c built by sw/build_fw.py, run on tb_core.v.

    python3 tests/run_c_tests.py [--only selftest] [--ram-aw 11] [--config C]

--config picks the core configuration (run_tests.CONFIGS) and builds the
firmware for it: -march from run_tests.march() (rv32i, rv32im, rv32i_zicsr,
rv32im_zicsr, rv32imc_zicsr) and, in the precise configurations, the
trap-enabled start-up (sw/build_fw.py --traps), which adds the programs
marked "requires: traps" (irqtest). Halt-mode runs end in ECALL (cause 11),
precise-mode runs in the "j ." loop; both report TOHOST = 1.

Every program runs in each MMIO timing mode, in lockstep with the reference
ISS (tests/lockstep.py: commit trace and instret equal, TOHOST = 1, ECALL
halt). The objdump listing of each ELF also goes through asm.py, which both
cross-checks the assembler and confirms that GCC emitted only the 40 RV32I
instructions of the chosen ISA. Per-run JSON in tests/results/c_tests[_<config>]/,
summary in tests/results/c_tests[_<config>]_summary.json (with code / data size
and IPC per program; ..._only_summary.json for a --only run).
"""

import argparse
import concurrent.futures as cf
import json
import pathlib
import sys
import time

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1] / "sw"))
import build_fw  # noqa: E402
import lockstep  # noqa: E402
import run_riscv_tests as rr  # noqa: E402
import run_tests as rt  # noqa: E402


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--only", default="")
    ap.add_argument("--ram-aw", type=int, default=rt.DEFAULT_RAM_AW)
    ap.add_argument("--jobs", type=int, default=4)
    ap.add_argument("--config", default="rv32i", choices=list(rt.CONFIGS))
    a = ap.parse_args()
    t0 = time.time()
    march, traps = rt.march(a.config), rt.config_flags(a.config)["precise"]
    tag = "" if a.config == "rv32i" else f"_{a.config}"
    progs = build_fw.all_programs(traps)
    if a.only:
        progs = [p for p in progs if p in a.only.split(",")]
    vvp = rt.compile_tb(a.ram_aw, config=a.config)
    outdir, bdir = rt.RESULTS / f"c_tests{tag}", rt.BUILD / f"c_tests{tag}"
    for d in (outdir, bdir):
        d.mkdir(parents=True, exist_ok=True)

    def one(prog):
        s = build_fw.build(prog, a.ram_aw, march, traps)
        if s["status"] != "ok":
            return s, None, []
        xc = rr.asm_crosscheck(pathlib.Path(s["elf"]), bdir, prog)
        rows = lockstep.run_image(vvp, f"c-{prog}", pathlib.Path(s["hex"]), pathlib.Path(s["data_hex"]), a.ram_aw,
                                  outdir, bdir, extra={"sizes": s, "asm_crosscheck": xc}, config=a.config)
        return s, xc, rows

    per = {}
    with cf.ThreadPoolExecutor(max_workers=a.jobs) as ex:
        for prog, (s, xc, rows) in zip(progs, ex.map(one, progs)):
            per[prog] = (s, xc, rows)
            if not rows:
                print(f"FAIL  c-{prog:9s} {s['status']} at RAM_ADDR_WIDTH {a.ram_aw} (needs {s['min_ram_aw']})")
                continue
            ok = all(d["result"] == "PASS" for d in rows)
            w0 = rows[0]
            ipc = w0["counts"]["instret"] / w0["timing"]["cycles"]
            fails = [d for d in rows if d["result"] != "PASS"]
            print(f"{'PASS' if ok else 'FAIL'}  c-{prog:9s} {len(rows)} modes, {w0['counts']['instret']:6d} instr, "
                  f"{w0['timing']['cycles']:6d} cycles, IPC {ipc:.3f} (wait0), branches {w0['counts']['branches']}"
                  f" / {w0['counts']['mispredicts']} mp, code {s['text_bytes']} B, data+bss "
                  f"{s['data_bytes'] + s['bss_bytes']} B, asm.py {xc['reassembled']}/{xc['instructions']} words "
                  f"{xc['mismatches']} diff, console {w0['iss'].get('console', 'ISS: ' + str(w0['iss'].get('error')))!r}"
                  + (f"\n      {fails[0]['run_id']}: {fails[0]['first_failure']}" if fails else ""), flush=True)

    runs = [d for _, _, rows in per.values() for d in rows]
    summary = {
        "schema": "rtl-regression-summary-v1", "project": "rv32i", "suite": f"c_tests{tag}", "ram_addr_width": a.ram_aw,
        **({} if a.config == "rv32i" else {"core": a.config, "march": march}),
        "wall_s": round(time.time() - t0, 1),
        "tools": {"iverilog": rt.tool_version(["iverilog", "-V"]),
                  "gcc": rt.tool_version([build_fw.elf2hex.PREFIX + "gcc", "--version"]),
                  "cflags": " ".join(build_fw.cflags(march, traps)[:6] + (["-DTRAPS"] if traps else []))},
        "programs": {p: {"sizes": s, "asm_crosscheck": xc,
                         "wait0": None if not rows else {"instret": rows[0]["counts"]["instret"],
                                                         "cycles": rows[0]["timing"]["cycles"],
                                                         "branches": rows[0]["counts"]["branches"],
                                                         "mispredicts": rows[0]["counts"]["mispredicts"]},
                         "passed": bool(rows) and all(d["result"] == "PASS" for d in rows)}
                     for p, (s, xc, rows) in per.items()},
        "totals": {"programs": len(per), "programs_passed": sum(v[2] != [] and all(d["result"] == "PASS" for d in v[2])
                                                                 for v in per.values()),
                   "runs": len(runs), "pass": sum(d["result"] == "PASS" for d in runs),
                   "fail": sum(d["result"] != "PASS" for d in runs),
                   "instret": sum(d["counts"]["instret"] or 0 for d in runs),
                   "trace_mismatches": sum(d["counts"]["trace_mismatches"] for d in runs)},
        "failed_runs": [{"run_id": d["run_id"], "failure": d["first_failure"]} for d in runs if d["result"] != "PASS"],
    }
    # a filtered run (--only) must not replace the full suite's roll-up
    (rt.RESULTS / (f"c_tests{tag}_only_summary.json" if a.only else f"c_tests{tag}_summary.json")).write_text(
        json.dumps(summary, indent=1) + "\n")
    t = summary["totals"]
    print(f"c_tests{tag}: {t['programs_passed']}/{t['programs']} programs, {t['pass']}/{t['runs']} runs passed, "
          f"{t['trace_mismatches']} trace mismatches")
    return 0 if t["programs_passed"] == t["programs"] and t["fail"] == 0 else 1


if __name__ == "__main__":
    raise SystemExit(main())
