#!/usr/bin/env python3
"""A debugger session on the full SoC (rv_fft_soc v2.3, EN_DEBUG) running firmware (Phases 5-6).

    run_soc_session.py <name> --cfg <openocd cfg> [--fw tests/gen/fft_impulse_n256] [--gdb <gdb script>]
                       [--core v2m_sdram_dbg] [--timeout S]

Builds tb_soc (rv_fft_soc/scripts/soclib.py, SOC_CORE), starts it with +jtag_rbb=<port>, then OpenOCD with
the cfg (variables EXP_TEXT0 / EXP_DATA0 / BP_HW / BP_SW / EXP_SW_WORD / FW_ELF are set from the ELF), and
with --gdb also riscv-none-elf-gdb in batch mode on the ELF, connected to OpenOCD's gdb port. Logs:
results/sessions/<name>.{bench,openocd,gdb}.log; summary results/sessions/<name>.json with every
"CHECK PASS/FAIL" line, the bench's RESULT and RBB_STATS, and the wall time.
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

SOC = dbglib.TMP / "rv_fft_soc"
BIN = dbglib.TMP / "toolchains/xpack-riscv-none-elf-gcc-15.2.0-1/bin"

ap = argparse.ArgumentParser()
ap.add_argument("name")
ap.add_argument("--cfg", required=True)
ap.add_argument("--fw", default="tests/gen/fft_impulse_n256")
ap.add_argument("--gdb")
ap.add_argument("--core", default="v2m_sdram_dbg")
ap.add_argument("--timeout", type=int, default=3600)
ap.add_argument("--bp-hw", default="fft_push_frame")
ap.add_argument("--bp-sw", default="fft_pop_frame")
ap.add_argument("--t-cpu", default="8000")
ap.add_argument("--override", action="append", default=[], help="soclib file=replacement (mutation runs)")
ap.add_argument("--tag", default=None, help="build tag for an overridden build")
ap.add_argument("--set", action="append", default=[], help="extra Tcl variable NAME=VALUE for the cfg")
a = ap.parse_args()

out = dbglib.RESULTS / "sessions"
out.mkdir(parents=True, exist_ok=True)
env = dict(os.environ, SOC_CORE=a.core)
sys.path.insert(0, str(SOC / "scripts"))
os.environ["SOC_CORE"] = a.core
import soclib  # noqa: E402

ov = dict(o.split("=", 1) for o in a.override)
exe = soclib.build("tb_soc", tag=a.tag, overrides=ov) if ov else soclib.build("tb_soc")
fwdir = SOC / "sw" / "build" / f"core_{a.core.replace('_dbg', '')}" / a.fw
elf, hexf, dhex = (pathlib.Path(str(fwdir) + s) for s in (".elf", ".hex", ".data.hex"))
if not elf.exists():
    sys.exit(f"no firmware {elf} (build it with rv_fft_soc/sw/build_fw.py)")


def sym(name):
    r = subprocess.run([str(BIN / "riscv-none-elf-nm"), str(elf)], capture_output=True, text=True).stdout
    m = re.search(rf"^([0-9a-f]+) [Tt] {name}$", r, re.M)
    return int(m.group(1), 16)


def word(addr, hexfile, base):
    words = [int(x, 16) for x in hexfile.read_text().split() if not x.startswith("@")]
    return words[(addr - base) // 4]


tcl = {"EXP_TEXT0": hex(word(0, hexf, 0)), "EXP_DATA0": hex(word(0x10000, dhex, 0x10000)),
       "BP_HW": hex(sym(a.bp_hw)), "BP_SW": hex(sym(a.bp_sw)), "EXP_SW_WORD": hex(word(sym(a.bp_sw), hexf, 0)),
       **dict(v.split("=", 1) for v in a.set)}
port, gport = dbglib.free_port(), dbglib.free_port()
blog = out / f"{a.name}.bench.log"
t0 = time.time()
bf = open(blog, "w")
bench = subprocess.Popen(dbglib.scope(3) + dbglib.PREFIX + [str(exe), f"+hex={hexf}", f"+dhex={dhex}",
                         f"+jtag_rbb={port}", f"+t_cpu={a.t_cpu}", "+max_cycles=400000000"],
                         stdout=bf, stderr=subprocess.STDOUT, cwd=SOC)
for _ in range(600):
    if "RBB listening" in blog.read_text():
        break
    time.sleep(0.1)
ocmd = dbglib.PREFIX + [str(dbglib.OPENOCD), "-c", f"set RBB_PORT {port}",
                        "-c", f"set GDB_PORT {gport if a.gdb else 'disabled'}",
                        *sum((["-c", f"set {k} {v}"] for k, v in tcl.items()), []), "-f", str(pathlib.Path(a.cfg).resolve())] + \
    (["-c", "init", "-c", "reset halt"] if a.gdb else [])   # GDB starts at the reset vector (the firmware is fast)
olog = out / f"{a.name}.openocd.log"
rc_gdb = None
with open(olog, "w") as of:
    ocd = subprocess.Popen(ocmd, stdout=of, stderr=subprocess.STDOUT, cwd=dbglib.ROOT)
    try:
        if a.gdb:
            for _ in range(1200):
                if "Listening on port" in olog.read_text() and str(gport) in olog.read_text():
                    break
                time.sleep(0.25)
            glog = out / f"{a.name}.gdb.log"
            gcmd = [str(BIN / "riscv-none-elf-gdb"), "-nx", "-batch", "-ex", f"target extended-remote :{gport}",
                    "-x", str(pathlib.Path(a.gdb).resolve()), str(elf)]
            with open(glog, "w") as gf:      # streamed, so a stuck step is visible while it runs
                r = subprocess.run(gcmd, stdout=gf, stderr=subprocess.STDOUT, text=True, timeout=a.timeout,
                                   cwd=dbglib.ROOT)
            rc_gdb = r.returncode
            # leave OpenOCD: it shuts down when GDB's "monitor shutdown" runs (in the script)
        ocd.wait(timeout=a.timeout)
    except subprocess.TimeoutExpired:
        ocd.kill()
try:
    bench.wait(timeout=600 if "RBB client connected" in blog.read_text() else 5)
except subprocess.TimeoutExpired:
    bench.kill()
bf.close()
wall = time.time() - t0
logs = olog.read_text() + ((out / f"{a.name}.gdb.log").read_text() if a.gdb else "")
checks = re.findall(r"CHECK (PASS|FAIL) (.*)", logs)
btxt = blog.read_text()
rb = re.search(r"RBB_STATS commands=(\d+)(?: tck_cycles=(\d+))?", btxt)
hs = re.search(r"DBG_HALT_STATS halts=(\d+) lat_min=(\d+) lat_max=(\d+) lat_mean_x100=(\d+)", btxt)
res = {"name": a.name, "fw": a.fw, "core": a.core, "checks_pass": sum(c[0] == "PASS" for c in checks),
       "checks_fail": sum(c[0] == "FAIL" for c in checks), "checks": [" ".join(c) for c in checks],
       "bench_result": "PASS" if "RESULT: PASS" in btxt else "FAIL", "rbb_commands": int(rb.group(1)) if rb else None,
       "tck_cycles": int(rb.group(2)) if rb and rb.group(2) else None,
       "halt_latency_clk": {"halts": int(hs.group(1)), "min": int(hs.group(2)), "max": int(hs.group(3)),
                            "mean": int(hs.group(4)) / 100} if hs else None,
       "metrics": dict(re.findall(r"^METRIC (\w+) (\S+)", olog.read_text(), re.M)),
       "gdb_returncode": rc_gdb, "openocd_errors": re.findall(r"^Error: .*", olog.read_text(), re.M)[:10],
       "wall_s": round(wall, 1), "symbols": tcl}
(out / f"{a.name}.json").write_text(json.dumps(res, indent=1) + "\n")
print(f"{a.name}: {res['checks_pass']} checks pass, {res['checks_fail']} fail, bench {res['bench_result']}, "
      f"{wall:.0f} s")
sys.exit(0 if res["checks_fail"] == 0 and res["bench_result"] == "PASS" and res["checks_pass"] else 1)
