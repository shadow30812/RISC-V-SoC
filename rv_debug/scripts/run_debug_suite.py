#!/usr/bin/env python3
"""riscv-tests/debug (gdbserver.py) against rv_fft_soc v2.3 in Verilator (Phase 6).

    run_debug_suite.py [test ...] [--logs DIR]

Builds tb_soc (SOC_CORE=v2m_sdram_dbg), then runs third_party/riscv-tests/debug/gdbserver.py with
tests/riscv_debug/rvsoc32.py, the xPack GDB and GCC, and OpenOCD 0.12. gdbserver.py prints one line per
test, "[Name] pass|fail|not_applicable|exception in N s"; this script keeps the full output, parses the
lines into results/riscv_debug_suite.json (counts and every test's result), and copies nothing else (the
per-test logs stay in results/riscv_debug_logs/).
"""
import argparse
import json
import os
import pathlib
import re
import subprocess
import sys
import time

sys.path.insert(0, str(pathlib.Path(__file__).parent))
import dbglib  # noqa: E402

SUITE = dbglib.TMP / "third_party" / "riscv-tests" / "debug"
SOC = dbglib.TMP / "rv_fft_soc"
ap = argparse.ArgumentParser()
ap.add_argument("tests", nargs="*")
ap.add_argument("--name", default="riscv_debug_suite")
ap.add_argument("--timeout", type=int, default=6 * 3600)
a = ap.parse_args()

os.environ["SOC_CORE"] = "v2m_sdram_dbg"
sys.path.insert(0, str(SOC / "scripts"))
import soclib  # noqa: E402
exe = soclib.build("tb_soc")
logs = dbglib.RESULTS / f"{a.name}_logs"
logs.mkdir(parents=True, exist_ok=True)
binp = dbglib.TMP / "toolchains/xpack-riscv-none-elf-gcc-15.2.0-1/bin"
# the suite's and the target's temporary files (simulator / OpenOCD / GDB logs, test ELFs) stay inside the
# project: tempfile honours TMPDIR
tmpd = dbglib.ROOT / "build" / "suite_tmp"
tmpd.mkdir(parents=True, exist_ok=True)
env = dict(os.environ, RVSOC_SIM=str(exe), RISCV_TESTS_DEBUG_GCC="riscv-none-elf-gcc", TMPDIR=str(tmpd),
           PATH=f"{binp}:{dbglib.OPENOCD.parent}:{os.environ['PATH']}")
# (tool names, not paths: gdbserver.py splits commands on spaces, and every path here has "EE Core")
cmd = [sys.executable, "gdbserver.py", "--gdb", "riscv-none-elf-gdb", "--server_cmd", str(dbglib.OPENOCD),
       "--gcc", "riscv-none-elf-gcc", "--logs", str(logs),
       str(dbglib.ROOT / "tests/riscv_debug/rvsoc32.py"), *a.tests]
t0 = time.time()
r = subprocess.run(dbglib.PREFIX + cmd, cwd=SUITE, env=env, capture_output=True, text=True, timeout=a.timeout)
out = r.stdout + r.stderr
(dbglib.RESULTS / f"{a.name}.log").write_text(out)
res = {m.group(1): m.group(2) for m in re.finditer(r"^\[(\w+)\] (\w+) in [\d.]+s", out, re.M)}
counts = {}
for v in res.values():
    counts[v] = counts.get(v, 0) + 1
summ = {"suite": "riscv-tests/debug gdbserver.py", "target": "rvsoc32 (rv_fft_soc v2.3, SOC_CORE=v2m_sdram_dbg)",
        "openocd": "xPack 0.12.0-7", "gdb": "xPack riscv-none-elf-gdb 16.3", "counts": counts, "tests": res,
        "wall_s": round(time.time() - t0, 1), "returncode": r.returncode}
(dbglib.RESULTS / f"{a.name}.json").write_text(json.dumps(summ, indent=1) + "\n")
print(f"{a.name}: {counts} in {summ['wall_s']} s")
