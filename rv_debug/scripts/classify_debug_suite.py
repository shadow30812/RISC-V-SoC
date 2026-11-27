#!/usr/bin/env python3
"""Gives every riscv-tests/debug result that is not a pass its reason (Phase 6).

    classify_debug_suite.py [--name riscv_debug_suite]

Reads results/<name>.json (scripts/run_debug_suite.py) and writes results/<name>_classified.json. Three
classes, each with the reason:
  not_applicable  the suite itself skipped the test: a feature this target does not have (the target's
                  flags in tests/riscv_debug/rvsoc32.py state the facts; the suite's early_applicable()
                  reads them)
  by_design       the test ran and failed because it assumes something this design deliberately does not
                  do (rv_debug docs/spec.md decision named); not a defect
  tool_limit      the test needs an OpenOCD command that the upstream 0.12 build used here does not have
  fail            anything else: a defect, or not yet explained. Must be empty for sign-off.
--rerun NAME merges results/NAME.json over the main run (tests rerun after a target-flag correction).
A test the suite reports as fail or exception is never moved to not_applicable: by_design keeps it
visible as a failure with its reason.
"""
import argparse
import json
import pathlib
import sys

sys.path.insert(0, str(pathlib.Path(__file__).parent))
import dbglib  # noqa: E402

NA = {
    "CeaseStepiTest": "no CEASE instruction (hart.support_cease)",
    "CustomRegisterTest": "no custom debug registers (target.implements_custom_test)",
    "EtriggerTest": "triggers are mcontrol (type 2) only: no etrigger",
    "IcountTest": "triggers are mcontrol (type 2) only: no icount",
    "ItriggerTest": "triggers are mcontrol (type 2) only: no itrigger",
    "Mcontrol6Manual": "triggers are mcontrol (type 2), not mcontrol6",
    "Mcontrol6Test": "triggers are mcontrol (type 2), not mcontrol6",
    "FreeRtosTest": "no FreeRTOS image for this target",
    "McontrolManual": "the test needs `riscv reserve_trigger`, which upstream OpenOCD 0.12 lacks (it checks and "
                      "skips itself); debugger-set mcontrol triggers are covered by Hwbp1/Hwbp2, the watchpoint "
                      "tests and the GDB session (rv_debug openocd/gdb_session.gdb)",
    "PrivChange": "M-mode only: no U-mode to change to (the test skips when privilege 0 is not supported)",
    "MemorySampleSingle": "upstream OpenOCD 0.12 has no `riscv memory_sample` (riscv-openocd fork only): "
                          "target flag support_memory_sampling = False",
    "MemorySampleMixed": "upstream OpenOCD 0.12 has no `riscv memory_sample` (riscv-openocd fork only): "
                         "target flag support_memory_sampling = False",
    "MemTestReadInvalid": "no PMP (target.support_set_pmp_deny)",
    "MemTestBlockReadInvalid": "an unmapped address answers a bus error, not zeros (invalid_memory_returns_zero)",
    "Semihosting": "no semihosting (target.test_semihosting = False)",
    "VectorTest": "no V extension",
    "StepThread2Test": "single hart",
    "SmpSimultaneousRunHalt": "single hart",
    "UnavailableCycleTest": "single hart, always available (support_unavailable_control)",
    "UnavailableHaltedTest": "single hart, always available (support_unavailable_control)",
    "UnavailableMultiTest": "single hart, always available (support_unavailable_control)",
    "UnavailableRunTest": "single hart, always available (support_unavailable_control)",
}
for t in ("MulticoreRegTest", "MulticoreRtosSwitchActiveHartTest", "MulticoreRunAllHaltOne"):
    NA[t] = "single hart"
for t in ("Sv32Test", "Sv32HWTest", "Sv39Test", "Sv39HWTest", "Sv48Test", "Sv48HWTest"):
    NA[t] = "M-mode only: no virtual memory"

TOOL = {
    "RepeatReadTest": "needs `monitor riscv repeat_read`, which upstream OpenOCD 0.12 lacks (riscv-openocd "
                      "fork only); the reply was the command list, which the test could not parse",
}

BY_DESIGN = {
    "InterruptTest": "platform timer: mtime counts every clk_cpu cycle (125 MHz, rv_fft_soc axil_clint), and "
                     "the test's handler re-arms mtimecmp only 0x100 ticks ahead, less than its own trap entry, "
                     "C handler and MMIO round trips, so the timer is pending again at MRET and main never "
                     "runs (interrupt_count rose 0x9d -> 0x13a between halts, local stayed 0); the debug "
                     "part (halt, resume, memory reads while interrupts are taken) worked throughout",
    "InstantChangePc": "Harvard memory (spec 10): the test writes NOPs to the target's `ram` (the data RAM, "
                       "0x10000) and steps from there; the core fetches only instruction RAM, whose word at "
                       "that alias is the idle image's `j .`, so the step correctly stays at 0x10000",
    "McontrolTest": "trigger CSRs are reachable only by the debugger (spec change C13): the test's program "
                    "(trigger.S) writes tselect / tdata1 / tdata2 from M-mode, which traps; the debugger-side "
                    "trigger tests (McontrolManual, Hwbp*, watchpoints) are the applicable ones",
    "SemihostingFileio": "no semihosting: the suite's early_applicable() for this test omits the "
                         "test_semihosting flag (the Semihosting test honours it), so it ran and hung on the "
                         "first semihosting call; stopped by hand after 14 min",
    "DebugFunctionCall": "Harvard memory: GDB's inferior call puts its return breakpoint on the stack (data "
                         "RAM), which the core cannot fetch",
    "DebugChangeString": "Harvard memory: GDB's inferior call puts its return breakpoint on the stack (data "
                         "RAM), which the core cannot fetch",
}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--name", default="riscv_debug_suite")
    ap.add_argument("--rerun", action="append", default=[])
    a = ap.parse_args()
    d = json.loads((dbglib.RESULTS / f"{a.name}.json").read_text())
    reruns = {}
    for n in a.rerun:
        for t, r in json.loads((dbglib.RESULTS / f"{n}.json").read_text())["tests"].items():
            reruns[t] = (r, n)
            d["tests"][t] = r
    rows, cls = [], {"pass": [], "not_applicable": [], "by_design": [], "tool_limit": [], "fail": []}
    for t, r in sorted(d["tests"].items()):
        if r == "pass":
            c, why = "pass", ""
        elif r == "not_applicable":
            c, why = "not_applicable", NA.get(t, "(suite: not applicable; reason not recorded)")
        elif t in BY_DESIGN:
            c, why = "by_design", BY_DESIGN[t]
        elif t in TOOL:
            c, why = "tool_limit", TOOL[t]
        else:
            c, why = "fail", f"suite result {r}: unexplained"
        cls[c].append(t)
        rows.append({"test": t, "suite_result": r, "class": c, "reason": why,
                     **({"from_rerun": reruns[t][1]} if t in reruns else {})})
    out = {"source": f"results/{a.name}.json", "reruns": a.rerun, "suite_counts_main_run": d["counts"],
           "class_counts": {k: len(v) for k, v in cls.items()}, "classes": cls, "tests": rows}
    (dbglib.RESULTS / f"{a.name}_classified.json").write_text(json.dumps(out, indent=1) + "\n")
    print(json.dumps(out["class_counts"]), "unexplained:", cls["fail"])
    return 0 if not cls["fail"] else 1


if __name__ == "__main__":
    sys.exit(main())
