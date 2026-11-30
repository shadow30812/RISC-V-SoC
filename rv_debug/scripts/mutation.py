#!/usr/bin/env python3
"""Mutation campaign for the debug design (Phase 6): every injected bug must be caught by a named check.

    mutation.py [--only NAME] [--jobs N]

Each mutant is one text substitution in one source file, run against the check meant to catch it:
  unit      tb_dm (TAP, DTM, DMI crossing, debug module, system bus router; 4,696 checks)
  lockstep  tests/debug_lockstep.py --irqsync on 8 random programs (random halts and steps against the ISS,
            half of the halts raised in the cycle an interrupt becomes pending)
  soc       the OpenOCD session on the full SoC (openocd/soc_session.cfg: breakpoints, step, memory)
A mutant counts as detected when its check fails. The unmutated design passes all three (checked first).
A mutant listed in EQUIVALENT cannot change behaviour (the reason is stated); it is still run, and the score
is reported both over all mutants and over the non-equivalent ones.
Results: results/mutation.json.
"""
import argparse
import concurrent.futures as cf
import json
import pathlib
import shutil
import subprocess
import sys
import time

sys.path.insert(0, str(pathlib.Path(__file__).parent))
import dbglib  # noqa: E402

ROOT = dbglib.ROOT
SOC = dbglib.TMP / "rv_fft_soc"
CORE_SRC = dbglib.TMP / "RV32IMC_Zicsr" / "src"
MUT = ROOT / "build" / "mutants"

# name: (file, old, new, check, what it breaks)
MUTANTS = {
    "tap_ex2dr_to_pause": ("rtl/jtag_tap.sv", "ST_EX2_DR: state <= tms ? ST_UPD_DR : ST_SH_DR;",
                           "ST_EX2_DR: state <= tms ? ST_UPD_DR : ST_PAU_DR;", "unit", "TAP next state"),
    "tap_ir_capture": ("rtl/jtag_tap.sv", "ir_sh <= 5'b00001;", "ir_sh <= 5'b00000;", "unit",
                       "IR capture value"),
    "dtm_no_sticky_busy": ("rtl/dtm.sv", "if (cap_dr && ir == IR_DMI && pending && resp_rempty) sticky_busy <= 1'b1;",
                           "", "unit", "busy is not sticky"),
    "dtm_no_discard": ("rtl/dtm.sv", "          discard <= 1'b1;", "          discard <= 1'b0;", "unit",
                       "late answer of an aborted request returned"),
    "dtm_dmireset_ignored": ("rtl/dtm.sv", "      if (dmireset) sticky_busy <= 1'b0;", "", "unit",
                             "dmireset does nothing"),
    "dm_no_resumeack": ("rtl/dm_top.sv", "if (hart_resume_ack) resumeack <= 1'b1;", "", "unit",
                        "resumeack never set"),
    "dm_haltreq_beats_resume": ("rtl/dm_top.sv", "if (dmi_wdata[30] && !dmi_wdata[31]) begin",
                                "if (dmi_wdata[30]) begin", "unit", "resumereq not ignored with haltreq"),
    "dm_busy_not_set": ("rtl/dm_top.sv", "              abs_busy  <= 1'b1;\n              abs_wait  <= 1'b1;",
                        "              abs_wait  <= 1'b1;", "unit", "abstractcs.busy never set"),
    "dm_cmderr_2_for_missing": ("rtl/dm_top.sv", "if (reg_err) cmderr <= 3'd3;", "if (reg_err) cmderr <= 3'd2;",
                                "unit", "missing register reported as not supported"),
    "dm_autoinc_by_2": ("rtl/dm_top.sv", "sbaddress0 + (32'd1 << sb_size_q)", "sbaddress0 + (32'd2 << sb_size_q)",
                        "unit", "SBA auto-increment by twice the size"),
    "dm_no_busyerror": ("rtl/dm_top.sv", "      if (sb_rd_busy) sbbusyerror <= 1'b1;", "", "unit",
                        "read of sbdata0 while busy not flagged"),
    "sba_byte_lane": ("rtl/sba_router.sv", "4'b0001 << sb_addr[1:0]", "4'b0001", "unit",
                      "byte writes always to lane 0"),
    "sba_decerr_as_7": ("rtl/sba_router.sv", "r == 2'b11 ? 3'd2", "r == 2'b11 ? 3'd7", "unit",
                        "DECERR reported as bus error"),
    "core_dpc_plus4": ("core:debug.v", "        dpc_r      <= entry_pc;", "        dpc_r      <= entry_pc + 32'd4;",
                       "lockstep", "dpc off by 4"),
    "core_step_never_halts": ("core:debug.v", "  assign tag_req      = halt_req || step_armed;",
                              "  assign tag_req      = halt_req;", "lockstep", "single step does not stop"),
    "core_counters_run_halted": ("core:csr.v", "      else if (!inhibit_now[0] && !stop) mcycle <= mcycle + 64'd1;",
                                 "      else if (!inhibit_now[0]) mcycle <= mcycle + 64'd1;", "lockstep",
                                 "mcycle counts in debug mode (stopcount)"),
    "core_irq_over_halt": ("core:decode.v", "!csr_in_flight && !ctrl_wfi && !dbg_tag;",
                           "!csr_in_flight && !ctrl_wfi;", "lockstep", "an interrupt tag overrides a debug tag"),
    "core_gpr_write_lost": ("core:rv32i_core.v", ".reg_write(wb_reg_write || dbg_gpr_we),",
                            ".reg_write(wb_reg_write),", "soc", "debugger GPR writes lost"),
    "core_no_icache_flush": ("core:debug.v", "  assign flush_caches = resume_now;", "  assign flush_caches = 1'b0;",
                             "soc", "I-cache not flushed on resume (stale code after a software breakpoint)"),
    "core_trigger_wrong_pc": ("core:debug.v", "(id_pc == tdata2_r[g])", "(id_pc == tdata2_r[g] + 32'd4)", "soc",
                              "execute trigger one instruction late"),
    "core_ebreakm_ignored": ("core:decode.v", "ctrl_ebreak && dbg_ebreakm;", "ctrl_ebreak && 1'b0;", "soc",
                             "EBREAK traps instead of entering debug mode"),
}

# Mutants proved unable to change behaviour, with the argument (still run; reported separately).
EQUIVALENT = {
    "core_irq_over_halt": "the debug-over-interrupt priority is enforced twice: decode's irq_tag excludes dbg_tag, "
                          "and csr.v suppresses the trap of any debug-tagged instruction (exc_now needs !mem_dbg); "
                          "the interrupt bit is read only when a trap is taken, so removing the first guard leaves "
                          "the second. The mutant's lockstep run (139 cycles with both tags at decode) passes unchanged.",
}


def mutate(src_text, old, new, name):
    if src_text.count(old) != 1:
        raise RuntimeError(f"{name}: pattern found {src_text.count(old)} times")
    return src_text.replace(old, new)


def run_unit(name, f, old, new):
    d = MUT / name
    d.mkdir(parents=True, exist_ok=True)
    out = d / pathlib.Path(f).name
    out.write_text(mutate((ROOT / f).read_text(), old, new, name))
    exe = dbglib.build("tb_dm", tag=f"mut_{name}", overrides={f: str(out)})
    r = subprocess.run(dbglib.PREFIX + [str(exe)], capture_output=True, text=True, timeout=1800, cwd=ROOT)
    log = r.stdout + r.stderr
    (d / "run.log").write_text(log)
    fails = [ln for ln in log.splitlines() if "[FAIL]" in ln]
    return "RESULT: PASS" not in log, fails[0] if fails else (log.strip().splitlines() or ["(no output)"])[-1]


def core_copy(name, fname, old, new):
    d = MUT / name / "src"
    if d.exists():
        shutil.rmtree(d)
    shutil.copytree(CORE_SRC, d)
    (d / fname).write_text(mutate((CORE_SRC / fname).read_text(), old, new, name))
    return d


def run_lockstep(name, fname, old, new):
    d = core_copy(name, fname, old, new)
    r = subprocess.run([sys.executable, str(ROOT / "tests/debug_lockstep.py"), "--count", "8", "--jobs", "2", "--irqsync",
                        "--rtl-dir", str(d), "--out", f"mut_{name}"], capture_output=True, text=True, timeout=3600,
                       cwd=ROOT)
    log = r.stdout + r.stderr
    (MUT / name / "run.log").write_text(log)
    first = next((ln for ln in log.splitlines() if ln.startswith("FAIL")), log.strip().splitlines()[-1])
    return r.returncode != 0, first


def run_soc(name, fname, old, new):
    fi = SOC / "fault_injection" / f"dbg_{name}_{fname}"
    fi.write_text(mutate((CORE_SRC / fname).read_text(), old, new, name))
    r = subprocess.run([sys.executable, str(ROOT / "scripts/run_soc_session.py"), f"mut_{name}", "--cfg",
                        str(ROOT / "openocd/soc_session.cfg"), "--override", f"deps/rv32imc_zicsr/src/{fname}={fi}",
                        "--tag", f"mut_{name}"], capture_output=True, text=True, timeout=3600, cwd=ROOT)
    log = r.stdout + r.stderr
    (MUT / name).mkdir(parents=True, exist_ok=True)
    (MUT / name / "run.log").write_text(log)
    res = json.loads((dbglib.RESULTS / "sessions" / f"mut_{name}.json").read_text()) \
        if (dbglib.RESULTS / "sessions" / f"mut_{name}.json").exists() else {}
    first = next((c for c in res.get("checks", []) if c.startswith("FAIL")), None) or \
        f"bench {res.get('bench_result')}, {res.get('checks_pass')} checks pass"
    return r.returncode != 0, first


def one(name):
    f, old, new, check, what = MUTANTS[name]
    t0 = time.time()
    try:
        if check == "unit":
            det, why = run_unit(name, f, old, new)
        elif check == "lockstep":
            det, why = run_lockstep(name, f.split(":", 1)[1], old, new)
        else:
            det, why = run_soc(name, f.split(":", 1)[1], old, new)
    except Exception as e:  # noqa: BLE001 - a broken mutant is reported, not hidden
        det, why = None, f"mutant error: {e}"
    return {"mutant": name, "file": f, "breaks": what, "check": check, "detected": det, "by": why,
            "equivalent": EQUIVALENT.get(name),
            "wall_s": round(time.time() - t0, 1)}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--only", default="")
    ap.add_argument("--jobs", type=int, default=2)
    a = ap.parse_args()
    names = [n for n in MUTANTS if a.only in n]
    MUT.mkdir(parents=True, exist_ok=True)
    res = []
    with cf.ThreadPoolExecutor(max_workers=a.jobs) as ex:
        for d in ex.map(one, names):
            res.append(d)
            print(f"{'DETECTED' if d['detected'] else 'MISSED  ' if d['detected'] is False else 'ERROR   '} "
                  f"{d['mutant']:28s} {d['check']:8s} {d['by']}{'  (equivalent)' if d['equivalent'] else ''}", flush=True)
    ne = [d for d in res if not d["equivalent"]]
    out = {"mutants": len(res), "detected": sum(bool(d["detected"]) for d in res),
           "non_equivalent": len(ne), "non_equivalent_detected": sum(bool(d["detected"]) for d in ne),
           "equivalent": [d["mutant"] for d in res if d["equivalent"]],
           "missed": [d["mutant"] for d in res if d["detected"] is False],
           "errors": [d["mutant"] for d in res if d["detected"] is None], "results": res}
    (dbglib.RESULTS / ("mutation.json" if not a.only else "mutation_only.json")).write_text(json.dumps(out, indent=1) + "\n")
    print(f"mutation: {out['detected']}/{out['mutants']} detected, missed {out['missed']}, errors {out['errors']}; "
          f"non-equivalent {out['non_equivalent_detected']}/{out['non_equivalent']}, equivalent {out['equivalent']}")
    return 0 if out["non_equivalent_detected"] == out["non_equivalent"] and not out["errors"] else 1


if __name__ == "__main__":
    sys.exit(main())
