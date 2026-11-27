#!/usr/bin/env python3
"""Build and run CoreMark on the RV32I core (tests/tb_core.v), validate it,
and report CoreMark/MHz, a CPI stack and code size.

    python3 sw/coremark/coremark_run.py [--configs rv32i,...] [--opts O2,O3,Os]
                                        [--iterations N] [--ram-aw N] [--jobs N]
                                        [--sim verilator|iverilog]

Sources: the five CoreMark files from third_party/coremark (unmodified) plus
the port in this directory (core_portme.c / .h), sw/crt0.S and sw/lib/rt.c,
linked with sw/link.ld. Every file is compiled with the same flags:
build_fw.cflags(<march>, <traps>) with the optimisation level replaced and
-Werror dropped (CoreMark is third-party code), plus
-DPERFORMANCE_RUN=1 -DITERATIONS=<N> -DFLAGS_STR="<flags>".

Per configuration (tests/run_tests.CONFIGS) and optimisation level:
  * validation: CoreMark's own checks. The run must recognise its seeds
    ("2K performance run parameters"), print no list / matrix / state CRC
    error and no data-type error. The only error CoreMark may report is
    its 10-second minimum run time, which a simulation cannot meet (the
    runs here last milliseconds of simulated time); that error is shown
    in the output and the result is labelled "not an EEMBC-valid score".
    One extra run per configuration uses the validation seeds
    (-DVALIDATION_RUN=1, "2K validation run parameters").
  * CoreMark/MHz = iterations * 10^6 / cycles of the timed region (the
    port's timer: mcycle, or the testbench CYCLE register on halt-mode cores).
  * CPI stack of the timed region from tb_core.v's MARK snapshots (every
    core) and, on the precise-mode cores, from the hardware counters
    (PERF lines, mcycle / minstret / mhpmcounter3..11). The identity
    cycles = instret + sum(causes) must hold exactly for both.
  * code size: .text, .data(+rodata) and .bss of the ELF.

Simulator: Verilator by default (run_tests.compile_tb_verilator, about 80
times faster: a 10-iteration run takes seconds instead of 15 to 30 minutes);
--sim iverilog uses the reference simulator of the regressions. Both run the
same tests/tb_core.v, and the core is cycle-deterministic, so the cycle
counts must agree exactly: every run is compared with the iverilog result of
the same configuration, optimisation level and iteration count kept in
tests/results/coremark/iverilog/ (when there is one) and the comparison is
recorded ("iverilog_crosscheck").

Output: tests/results/coremark/<config>_<opt>.log and .json,
tests/results/coremark.json and coremark.md.
"""

import argparse
import concurrent.futures as cf
import json
import pathlib
import re
import subprocess
import sys
import time

HERE = pathlib.Path(__file__).resolve().parent
SW = HERE.parent
ROOT = SW.parent
CM = ROOT.parent / "third_party" / "coremark"
sys.path.insert(0, str(SW))
sys.path.insert(0, str(ROOT / "tests"))
import build_fw  # noqa: E402
import elf2hex  # noqa: E402
import lockstep  # noqa: E402
import run_tests as rt  # noqa: E402

CM_SRCS = ["core_list_join.c", "core_main.c", "core_matrix.c", "core_state.c", "core_util.c"]
CAUSES = ["icache", "dcache", "mmio", "hazard", "mispredict", "div", "trap", "wfi", "other"]
OUT = rt.RESULTS / "coremark"


def flags(config, opt):
    march, traps = rt.march(config), rt.config_flags(config)["precise"]
    f = [x for x in build_fw.cflags(march, traps) if x != "-Werror"]
    return [("-" + opt) if x == "-O2" else x for x in f], march, traps


def build(config, opt, iterations, ram_aw, run_kind, label=""):
    cf_, march, traps = flags(config, opt)
    bdir = SW / "build" / "coremark" / label / f"{config}_{opt}_{run_kind}"
    bdir.mkdir(parents=True, exist_ok=True)
    flag_str = " ".join(x for x in cf_ if x.startswith(("-O", "-march", "-mabi")))
    elf = bdir / "coremark.elf"
    cmd = [elf2hex.PREFIX + "gcc", *cf_, *build_fw.RT_FLAGS, "-I", str(HERE), "-I", str(CM),
           f"-D{run_kind.upper()}_RUN=1", f"-DITERATIONS={iterations}", f'-DFLAGS_STR="{flag_str}"',
           "-T", str(SW / "link.ld"), f"-Wl,--defsym=RAM_BYTES={4 << ram_aw}",
           f"-Wl,--defsym=STACK_MIN={build_fw.STACK_MIN}", f"-Wl,-Map={bdir / 'coremark.map'}",
           str(SW / "crt0.S"), str(SW / "lib" / "rt.c"), str(HERE / "core_portme.c"),
           *[str(CM / s) for s in CM_SRCS], "-lgcc", "-o", str(elf)]
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode and "does not fit" in r.stdout + r.stderr:
        return None
    if r.returncode:
        sys.exit(f"{config} {opt}: build failed\n{r.stdout}{r.stderr}")
    hexf, dhex = bdir / "coremark.hex", bdir / "coremark.data.hex"
    elf2hex.convert(elf, hexf, dhex, ram_aw)
    with open(bdir / "coremark.lst", "w") as f:
        subprocess.run([elf2hex.PREFIX + "objdump", "-d", str(elf)], stdout=f, check=True)
    sz = build_fw.sizes(elf)
    return hexf, dhex, sz, flag_str


def marks(log):
    out = {}
    for m in re.finditer(r"^MARK (\d+) (.*)$", log, re.M):
        out[int(m.group(1))] = {k: int(v) for k, v in (kv.split("=") for kv in m.group(2).split())}
    return out


def stack(d):
    """counter deltas -> CPI stack (cycles per instruction, by cause) and identity check"""
    cyc, ins = d["cycles"], d["instret"]
    return {"cycles": cyc, "instret": ins, "cpi": round(cyc / ins, 4),
            "causes": {c: d[c] for c in CAUSES},
            "cpi_by_cause": {"base": 1.0, **{c: round(d[c] / ins, 4) for c in CAUSES}},
            "identity_holds": cyc == ins + sum(d[c] for c in CAUSES)}


def run(config, opt, iterations, ram_aw, sim, run_kind="performance", rtl_dir=None, defines=(), label=""):
    """label: a variant of the core (rtl_dir / defines, e.g. tests/icache_study.py); its
    logs and JSON go to tests/results/coremark/<label>/ and it is not cross-checked"""
    # a build too large for the RAM (rv32i -O3: no M, so every multiply is a libgcc call)
    # is retried with the next RAM size; the size used is recorded
    b = build(config, opt, iterations, ram_aw, run_kind, label)
    if b is None:
        ram_aw += 1
        b = build(config, opt, iterations, ram_aw, run_kind, label)
        if b is None:
            sys.exit(f"{config} {opt}: does not fit in RAM_ADDR_WIDTH {ram_aw}")
    hexf, dhex, sz, flag_str = b
    vvp = rt.compile_tb(ram_aw, rtl_dir=rtl_dir, tag=("_" + label) if label else "", config=config,
                        defines=defines, sim=sim)
    chk = hexf.with_suffix(".chk")
    # main returned 0: TOHOST = 1 (and, on a halt-mode core, the hart halted at crt0's ECALL)
    chk.write_text(lockstep.PASS_CHECKS_PRECISE if rt.config_flags(config)["precise"] else lockstep.PASS_CHECKS)
    t0 = time.time()
    r = subprocess.run([*rt.sim_cmd(vvp), f"+hex={hexf}", f"+dhex={dhex}", f"+chk={chk}",
                        "+max_cycles=400000000"], capture_output=True, text=True)
    wall = time.time() - t0
    log = r.stdout + r.stderr
    tag = f"{config}_{opt}" + ("" if run_kind == "performance" else "_" + run_kind)
    out = OUT / label if label else OUT
    out.mkdir(parents=True, exist_ok=True)
    (out / f"{tag}.log").write_text(log)

    known = {"performance": "2K performance run parameters", "validation": "2K validation run parameters"}[run_kind]
    crc_err = re.findall(r"ERROR! (?:list|matrix|state) crc.*", log)
    type_err = re.findall(r"ERROR: .*", log)
    other_err = [ln for ln in re.findall(r"ERROR!.*", log) if "crc" not in ln and "10 secs" not in ln]
    tb_pass = "RESULT: PASS" in log
    validated = known in log and not crc_err and not type_err and not other_err and tb_pass
    m = re.search(r"^PORT cycles (\d+)", log, re.M)
    cycles = int(m.group(1)) if m else None
    crcs = dict(re.findall(r"^\[0\](crc\w+)\s*: (0x[0-9a-f]+)", log, re.M))
    seedcrc = re.search(r"^seedcrc\s*: (0x[0-9a-f]+)", log, re.M)

    mk = marks(log)
    tb_stack = None
    if 1 in mk and 2 in mk:
        delta = {k: mk[2][k] - mk[1][k] for k in mk[1]}
        delta["cycles"] = delta.pop("cycle")
        delta.update({c: delta.pop("c_" + c) for c in CAUSES})
        tb_stack = stack(delta)
    hw_stack = None
    perf = {k: int(v) for k, v in re.findall(r"^PERF (\w+) (\d+)", log, re.M)}
    if perf:
        hw_stack = stack(perf)

    d = {"config": config, "march": rt.march(config), "opt": opt, "run": run_kind, "iterations": iterations,
         "flags": flag_str, "ram_aw": ram_aw,
         "validated_crc": validated, "eembc_valid": False,
         "duration_error_only": "10 secs" in log and validated,
         "crc_errors": crc_err, "type_errors": type_err, "other_errors": other_err,
         "seedcrc": seedcrc.group(1) if seedcrc else None, "crcs": crcs,
         "cycles": cycles,
         "coremark_per_mhz": round(iterations * 1e6 / cycles, 4) if cycles else None,
         "size": {"text": sz["text_bytes"], "data": sz["data_bytes"], "bss": sz["bss_bytes"]},
         "cpi_stack_tb": tb_stack, "cpi_stack_hw": hw_stack,
         "tb_pass": tb_pass, "simulator": "iverilog" if str(vvp).endswith(".vvp") else "verilator",
         "wall_s": round(wall, 1)}
    ref = OUT / "iverilog" / f"{tag}.json"
    if d["simulator"] == "verilator" and ref.exists() and not label:
        r_ = json.loads(ref.read_text())
        if r_["iterations"] == iterations and r_["ram_aw"] == ram_aw:
            same = (r_["cycles"] == cycles and r_["crcs"] == crcs and
                    (r_["cpi_stack_tb"] or {}).get("causes") == (tb_stack or {}).get("causes"))
            d["iverilog_crosscheck"] = {"cycles_iverilog": r_["cycles"], "identical": same}
    if label:
        d["variant"] = {"label": label, "rtl_dir": str(rtl_dir) if rtl_dir else None, "defines": list(defines)}
    (out / f"{tag}.json").write_text(json.dumps(d, indent=1) + "\n")
    return d


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--configs", default=",".join(rt.CONFIGS))
    ap.add_argument("--opts", default="O2,O3,Os")
    ap.add_argument("--iterations", type=int, default=10)
    ap.add_argument("--ram-aw", type=int, default=12)
    ap.add_argument("--jobs", type=int, default=4)
    ap.add_argument("--no-validation-run", action="store_true")
    ap.add_argument("--sim", default="verilator", choices=["verilator", "iverilog"])
    a = ap.parse_args()
    configs, opts = a.configs.split(","), a.opts.split(",")
    for c in configs:  # build each bench once, before the parallel runs
        rt.compile_tb(a.ram_aw, config=c, sim=a.sim)
    jobs = [(c, o, "performance") for c in configs for o in opts]
    if not a.no_validation_run:
        jobs += [(c, opts[0], "validation") for c in configs]
    with cf.ThreadPoolExecutor(max_workers=a.jobs) as ex:
        res = list(ex.map(lambda j: run(j[0], j[1], a.iterations, a.ram_aw, a.sim, j[2]), jobs))
    ok = True
    for d in res:
        s = d["cpi_stack_hw"] or d["cpi_stack_tb"]
        ident = all(x["identity_holds"] for x in (d["cpi_stack_tb"], d["cpi_stack_hw"]) if x)
        xc = d.get("iverilog_crosscheck")
        ok &= d["validated_crc"] and ident and (xc is None or xc["identical"])
        print(f"{d['config']:9s} {d['opt']:3s} {d['run']:11s} validated {d['validated_crc']!s:5s} "
              f"CoreMark/MHz {d['coremark_per_mhz']}  CPI {s['cpi'] if s else '-'}  text {d['size']['text']}"
              f"  identity {ident}  ({d['wall_s']} s)"
              + (f"  iverilog cycles {'identical' if xc['identical'] else 'DIFFER'}" if xc else ""))
    perf = [d for d in res if d["run"] == "performance"]
    summary = {"schema": "coremark-v1", "iterations": a.iterations, "ram_aw": a.ram_aw, "simulator": a.sim,
               "coremark_commit": coremark_commit(),
               "note": "simulation runs: CRC-validated by CoreMark itself, shorter than the 10 s an "
                       "EEMBC-valid score requires", "runs": res}
    (rt.RESULTS / "coremark.json").write_text(json.dumps(summary, indent=1) + "\n")
    write_md(perf, [d for d in res if d["run"] == "validation"], a)
    return 0 if ok else 1


def coremark_commit():
    try:
        return subprocess.run(["git", "-C", str(CM), "rev-parse", "HEAD"], capture_output=True,
                              text=True).stdout.strip() or None
    except OSError:
        return None


def write_md(perf, val, a):
    md = ["# CoreMark on the RV32I core (simulation)", "",
          f"sw/coremark/coremark_run.py, {a.iterations} iterations, RAM_ADDR_WIDTH {a.ram_aw}, "
          f"simulator {a.sim}. "
          "CRC-validated by CoreMark's own checks; not an EEMBC-valid score (a simulation cannot "
          "run the required 10 s).", "",
          "| config | -march | opt | CoreMark/MHz | CPI | .text bytes | RAM_ADDR_WIDTH | validated |",
          "| --- | --- | --- | --- | --- | --- | --- | --- |"]
    for d in perf:
        s = d["cpi_stack_hw"] or d["cpi_stack_tb"]
        md.append(f"| {d['config']} | {d['march']} | -{d['opt']} | {d['coremark_per_mhz']} | "
                  f"{s['cpi'] if s else '-'} | {d['size']['text']} | {d['ram_aw']} | {'yes' if d['validated_crc'] else 'NO'} |")
    md += ["", "## CPI stack (cycles per instruction by cause, timed region; tb MARK counters)", "",
           "| config | opt | CPI | " + " | ".join(CAUSES) + " |", "| --- | --- | --- | " + "--- | " * len(CAUSES)]
    for d in perf:
        s = d["cpi_stack_tb"]
        if s:
            md.append(f"| {d['config']} | -{d['opt']} | {s['cpi']} | " +
                      " | ".join(f"{s['cpi_by_cause'][c]}" for c in CAUSES) + " |")
    xcs = [d for d in perf if d.get("iverilog_crosscheck")]
    if xcs:
        md += ["", "Cross-check against iverilog (same bench, same build): " + ", ".join(
            f"{d['config']} -{d['opt']} {'identical' if d['iverilog_crosscheck']['identical'] else 'DIFFERENT'}"
            for d in xcs)]
    md += ["", "Validation-seed runs: " + ", ".join(
        f"{d['config']} {'ok' if d['validated_crc'] else 'FAIL'}" for d in val)]
    (rt.RESULTS / "coremark.md").write_text("\n".join(md) + "\n")


if __name__ == "__main__":
    raise SystemExit(main())
