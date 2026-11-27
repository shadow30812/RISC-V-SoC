#!/usr/bin/env python3
"""Run one OpenOCD script against a remote_bitbang bench and keep both logs.

  run_openocd.py <cfg> <name> [--bench tb_dm_rbb] [--cpu-per-edge K] [--debug]

Writes results/openocd/<name>.openocd.log and <name>.bench.log; exit status is OpenOCD's.
"""
import argparse
import pathlib
import subprocess
import sys
import time

sys.path.insert(0, str(pathlib.Path(__file__).parent))
import dbglib  # noqa: E402

ap = argparse.ArgumentParser()
ap.add_argument("cfg")
ap.add_argument("name")
ap.add_argument("--bench", default="tb_dm_rbb")
ap.add_argument("--cpu-per-edge", default="2")
ap.add_argument("--debug", action="store_true", help="OpenOCD -d3")
ap.add_argument("--timeout", type=int, default=300)
a = ap.parse_args()

out = dbglib.RESULTS / "openocd"
out.mkdir(parents=True, exist_ok=True)
exe = dbglib.build(a.bench)
port = dbglib.free_port()
blog = out / f"{a.name}.bench.log"
bench = dbglib.start_rbb(exe, port, blog, ["--cpu-per-edge", a.cpu_per_edge])
olog = out / f"{a.name}.openocd.log"
t0 = time.time()
cmd = dbglib.openocd_cmd(pathlib.Path(a.cfg).resolve(), port, ["-d3"] if a.debug else [])
try:
    r = subprocess.run(cmd, capture_output=True, text=True, timeout=a.timeout, cwd=dbglib.ROOT)
    olog.write_text(r.stdout + r.stderr)
    rc = r.returncode
except subprocess.TimeoutExpired as e:
    olog.write_text((e.stdout or b"").decode() + (e.stderr or b"").decode() + "\n[FAIL] timeout\n")
    rc = -1
try:
    bench.wait(timeout=20)
except subprocess.TimeoutExpired:
    bench.kill()
print(f"{a.name}: openocd rc={rc} in {time.time() - t0:.1f} s; logs in {out}")
sys.exit(rc)
