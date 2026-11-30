#!/usr/bin/env python3
"""Verilator lint of rv32i_core in every core configuration.

    python3 tests/lint_core.py

For each configuration of run_tests.CONFIGS: verilator --lint-only -Wall on
src/*.v (without the legacy system.v top) with rv32i_core as the top and the
configuration's parameters (TRAP_MODE, EN_M, EN_C), -DSYNTHESIS.
Output per configuration: tests/results/lint/verilator_core_<config>.txt,
and a roll-up (warnings by type, errors) in tests/results/lint/core_summary.json.
"""

import collections
import json
import re
import subprocess

import run_tests as rt

PARAMS = {"PRECISE": "-GTRAP_MODE=\"precise\"", "EN_M": "-GEN_M=1", "EN_C": "-GEN_C=1"}


def main():
    out_dir = rt.RESULTS / "lint"
    out_dir.mkdir(parents=True, exist_ok=True)
    srcs = sorted(str(p) for p in (rt.ROOT / "src").glob("*.v") if p.name != "system.v")
    version = subprocess.run(["verilator", "--version"], capture_output=True, text=True).stdout.strip()
    summary = {"tool": version, "configs": {}}
    for config, defs in rt.CONFIGS.items():
        cmd = ["verilator", "--lint-only", "-Wall", "-DSYNTHESIS", "--top-module", "rv32i_core",
               *[PARAMS[d] for d in defs], *srcs]
        r = subprocess.run(cmd, capture_output=True, text=True)
        log = r.stdout + r.stderr
        (out_dir / f"verilator_core_{config}.txt").write_text(log)
        kinds = collections.Counter(re.findall(r"^%Warning-(\w+):", log, re.M))
        # (not counted: "%Error: Exiting due to N warning(s)", which -Wall prints for any warning)
        errors = len([ln for ln in re.findall(r"^%Error.*$", log, re.M) if "Exiting due to" not in ln])
        summary["configs"][config] = {"errors": errors, "warnings": sum(kinds.values()), "by_type": dict(kinds)}
        print(f"{config:9s} errors {errors}, warnings {sum(kinds.values())} {dict(kinds)}")
    (out_dir / "core_summary.json").write_text(json.dumps(summary, indent=1) + "\n")
    return 0 if all(c["errors"] == 0 for c in summary["configs"].values()) else 1


if __name__ == "__main__":
    raise SystemExit(main())
