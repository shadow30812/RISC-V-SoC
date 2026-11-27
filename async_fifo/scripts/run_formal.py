#!/usr/bin/env python3
"""run_formal.py -- SymbiYosys bounded proofs, solver comparison and a
mutant sanity check, summarized in results/formal.json.

1. Main tasks of formal/async_fifo.sby: bmc_a2, bmc_a3 (bounded model check,
   reported exactly as the tool states: "PASS to depth K" means no
   counterexample exists within K solver steps, nothing beyond) and cover_a2.
2. Solver comparison: the same bmc_a2 problem at a shorter depth with yices
   and bitwuzla, so the choice of engine in the .sby file is evidence-based.
3. Mutant sanity: the properties must FAIL on functional mutants. Uses the
   mutated RTL copies written by scripts/mutation_test.py (run it first).
   M6 (no synchronizer) is expected to PASS: in a zero-delay model removing
   the synchronizer does not change function (it only removes resolution
   time), which is exactly why synchronization has to be argued separately
   (docs/cdc_analysis.md) and not "proved" by functional verification.
"""

from __future__ import annotations

import concurrent.futures as cf
import os
import pathlib
import re
import shutil
import subprocess
import time

import afifo_lib as L

FORMAL = L.ROOT / "formal"
RTL = ["gray_pkg.sv", "cdc_sync.sv", "fifo_mem.sv", "wptr_full.sv", "rptr_empty.sv", "async_fifo.sv"]
MUTANTS = ["M1_full_no_msb_invert", "M2_full_binary_style", "M3_empty_current_ptr",
           "M4_gray_shift_left", "M5_sync_width_n", "M6_no_synchronizer", "M7_inc_ignores_full",
           "M9_waddr_from_gray", "M11_mem_write_ungated"]


def sby(file: pathlib.Path, task: str | None, timeout: int = 7200) -> dict:
    t0 = time.time()
    args = ["sby", "-f", file.name] + ([task] if task else [])
    r = subprocess.run(args, cwd=file.parent, capture_output=True, text=True, env=L.tool_env(),
                       timeout=timeout)
    out = r.stdout + r.stderr
    name = file.stem + (f"_{task}" if task else "")
    log = file.parent / name / "logfile.txt"
    txt = log.read_text() if log.exists() else out
    steps = [int(x) for x in re.findall(r"Checking assertions in step (\d+)", txt)]
    status = re.findall(r"DONE \((\w+), rc=", txt)
    failed = sorted(set(re.findall(r"failed assertion \S+?\\?u_formal\.(\w+)", txt)))
    covers = re.findall(r"reached cover statement \S+?\\?u_formal\.(\w+) .*? step (\d+)", txt)
    return {"task": name, "status": status[-1] if status else "ERROR",
            "max_step_checked": max(steps) if steps else None, "failed_properties": failed,
            "covers_reached": [{"cover": c, "step": int(s)} for c, s in covers],
            "wall_s": round(time.time() - t0, 1)}


def variant(name: str, files_dir: pathlib.Path, depth: int, engine: str, dw: int = 1, aw: int = 2) -> pathlib.Path:
    """Write a single-task .sby for the given RTL directory."""
    d = FORMAL / "variants"
    d.mkdir(exist_ok=True)
    src = " ".join(RTL + ["async_fifo_formal.sv"])
    # relative paths: sby reads a two-token [files] line as "local_name source",
    # so absolute paths containing a space ("EE Core") would be misparsed
    rel = lambda p: os.path.relpath(p, d)  # noqa: E731
    files = "\n".join(rel(files_dir / f) for f in RTL) + "\n" + rel(FORMAL / "async_fifo_formal.sv")
    f = d / f"{name}.sby"
    f.write_text(f"""[options]
mode bmc
depth {depth}
multiclock on

[engines]
smtbmc {engine}

[script]
read_slang --top async_fifo -G DATA_WIDTH={dw} -G ADDR_WIDTH={aw} -G SYNC_STAGES=2 -D FORMAL {src}
prep -top async_fifo

[files]
{files}
""")
    if (d / name).exists():
        shutil.rmtree(d / name)
    return f


def main() -> int:
    res = {"schema": "rtl-formal-v1", "project": "async_fifo",
           "tools": {"sby": "SymbiYosys (oss-cad-suite)", **L.tool_versions()}}

    jobs = {}
    with cf.ThreadPoolExecutor(max_workers=6) as ex:
        for t in ("bmc_a2", "bmc_a3", "cover_a2"):
            if (FORMAL / f"async_fifo_{t}").exists():
                shutil.rmtree(FORMAL / f"async_fifo_{t}")
            jobs[("main", t)] = ex.submit(sby, FORMAL / "async_fifo.sby", t)
        for eng in ("yices", "bitwuzla"):
            jobs[("solver", eng)] = ex.submit(sby, variant(f"solver_{eng}", L.ROOT / "rtl", 24, eng), None)
        for m in MUTANTS:
            mdir = L.BUILD / "mut" / m / "rtl"
            if not mdir.exists():
                raise SystemExit(f"{mdir} missing: run scripts/mutation_test.py first")
            jobs[("mutant", m)] = ex.submit(sby, variant(f"mut_{m}", mdir, 24, "yices"), None)
        # M5 needs the pointer to wrap before it can misbehave, which takes more
        # than 24 steps: rerun it deeper to show where the bound starts to catch it
        jobs[("mutant_deep", "M5_sync_width_n")] = ex.submit(
            sby, variant("mut_M5_sync_width_n_deep", L.BUILD / "mut" / "M5_sync_width_n" / "rtl", 40,
                         "yices"), None)
        out = {k: v.result() for k, v in jobs.items()}

    res["main"] = {k[1]: v for k, v in out.items() if k[0] == "main"}
    res["solver_comparison"] = {"depth": 24, "data_width": 1, "addr_width": 2,
                                **{k[1]: v for k, v in out.items() if k[0] == "solver"}}
    res["mutants"] = {k[1]: {**v, "expected": "PASS" if k[1] == "M6_no_synchronizer" else "FAIL"}
                      for k, v in out.items() if k[0] == "mutant"}
    res["mutants_deep"] = {k[1]: {**v, "depth": 40} for k, v in out.items() if k[0] == "mutant_deep"}
    res["mutants_as_expected"] = sum(1 for v in res["mutants"].values() if v["status"] == v["expected"])
    res["properties"] = ["p1_occupancy", "p2_wgray_onebit", "p2_rgray_onebit", "p3_read_after_write",
                         "p3_data_matches"]
    L.write_json(L.RESULTS / "formal.json", res)
    for k, v in out.items():
        print(f"{k[0]:7s} {k[1]:24s} {v['status']:6s} steps {v['max_step_checked']} "
              f"failed {v['failed_properties']} {v['wall_s']} s")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
