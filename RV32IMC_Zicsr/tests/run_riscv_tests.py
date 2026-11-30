#!/usr/bin/env python3
"""ISA compliance: the official riscv-tests ISA suites on tb_core.v.

    python3 tests/run_riscv_tests.py [--only add,lw] [--ram-aw 10] [--config C]

--config rv32i (default, the v1.1 core): rv32ui in the minimal environment
below. A precise configuration (zicsr, zicsr_m, zicsr_mc; see run_tests.py)
runs every applicable suite in sw/riscv-tests/env_p, a re-implementation of
riscv-test-env's machine-mode "p" environment (trap vector, ECALL pass /
fail): rv32ui, rv32mi, and rv32um / rv32uc when the configuration has M / C.

Each rv32ui test is built against sw/riscv-tests/env/riscv_test.h (TOHOST
store + ECALL; no CSRs or traps) and sw/link.ld (linker relaxation off: the
tests use gp as TESTNUM), then:

1. RTL: tb_core.v runs it in every MMIO timing mode (the pass/fail report is an
   MMIO store); it passes when TOHOST = 1 and the hart halts on ECALL (cause 11).
2. Lockstep: the RTL commit trace (register writes, stores) and instret must
   equal those of the reference ISS (tests/iss.py) on the same images
   (tests/lockstep.py).
3. Assembler cross-check: the GNU objdump listing of .text, fed through asm.py,
   must reproduce every instruction (16- or 32-bit) (pseudo-instructions are expanded by
   GNU as; objdump -M no-aliases,numeric prints the base instructions).

Out of scope, by the core's documented execution environment:
    fence_i   Zifencei (FENCE.I halts as an illegal instruction; the I-cache is
              never invalidated by stores)
    ma_data   misaligned data accesses (performed at the aligned address, with a
              simulation assertion, rather than trapped or split)

Per-run JSON (rtl-regression-v1) in tests/results/riscv_tests/, summary in
tests/results/riscv_tests_summary.json (riscv_tests_only_summary.json for a --only run).
"""

import argparse
import concurrent.futures as cf
import json
import pathlib
import re
import subprocess
import sys
import time

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1] / "sw"))
import elf2hex  # noqa: E402
import iss  # noqa: E402
import lockstep  # noqa: E402
import run_tests as rt  # noqa: E402

RISCV_TESTS = rt.ROOT.parent / "third_party" / "riscv-tests"
ENV = rt.ROOT / "sw" / "riscv-tests"
OUT_OF_SCOPE = {"fence_i": "Zifencei", "ma_data": "misaligned data access (performed aligned, not trapped)"}
ENV_P = rt.ROOT / "sw" / "riscv-tests" / "env_p"
# Tests that keep data in .text, rebuilt from a copy with that data in .data
# (loads and stores of this Harvard core reach only the data RAM)
HARVARD_VARIANTS = {"rv32uc-rvc": ENV / "harvard" / "rvc.S"}
# Out of scope in the precise configurations (machine mode, no PMP, no debug triggers)
OUT_OF_SCOPE_P = {
    "rv32ui-fence_i": "Zifencei (and stores cannot reach the instruction RAM of this Harvard core)",
    "rv32ui-ma_data": "misaligned data access: traps (cause 4 / 6), and this test has no trap handler",
    "rv32mi-breakpoint": "debug triggers (tselect / tdata) are not implemented",
    "rv32mi-pmpaddr": "PMP is not implemented",
}


def suite_tests(suite="rv32ui"):
    mf = (RISCV_TESTS / "isa" / suite / "Makefrag").read_text()
    body = mf.split(f"{suite}_sc_tests = \\", 1)[1].split("\n\n", 1)[0]
    return [t for t in body.replace("\\", " ").split()]


def config_suites(config):
    f = rt.config_flags(config)
    if not f["precise"]:
        return ["rv32ui"] + (["rv32um"] if f["en_m"] else [])
    return ["rv32ui"] + (["rv32um"] if f["en_m"] else []) + (["rv32uc"] if f["en_c"] else []) + ["rv32mi"]


def build(name, bdir, ram_aw, suite="rv32ui", config="rv32i"):
    elf = bdir / f"{name}.elf"
    precise = rt.config_flags(config)["precise"]
    env = ENV_P if precise else ENV / "env"
    cmd = [elf2hex.PREFIX + "gcc", f"-march={rt.march(config)}", "-mabi=ilp32", "-static", "-nostdlib", "-nostartfiles",
           "-Wl,--no-relax", f"-Wl,--defsym=RAM_BYTES={4 << ram_aw}", "-T", str(rt.ROOT / "sw" / "link.ld"), "-I", str(env),
           "-I", str(RISCV_TESTS / "isa" / "macros" / "scalar"),
           str(HARVARD_VARIANTS.get(f"{suite}-{name}", RISCV_TESTS / "isa" / suite / f"{name}.S")), "-o", str(elf)]
    subprocess.run(cmd, check=True, capture_output=True, text=True)
    return elf


# objdump operand -> asm.py operand: these print an absolute target without 0x
TARGET_FORMATS = {"jal", "beq", "bne", "blt", "bge", "bltu", "bgeu", "c.j", "c.jal", "c.beqz", "c.bnez"}


def objdump_lines(elf):
    """-> [(addr, size, encoding, mnemonic, operands)] for .text (16- and 32-bit instructions)"""
    out = subprocess.run([elf2hex.PREFIX + "objdump", "-d", "-M", "no-aliases,numeric", "-j", ".text", str(elf)],
                         capture_output=True, text=True, check=True).stdout
    res = []
    elided = False
    for ln in out.splitlines():
        if ln.strip() == "...":  # objdump elides a run of zero bytes (e.g. alignment padding)
            elided = True
            continue
        m = re.match(r"^\s*([0-9a-f]+):\s+([0-9a-f]{8}|[0-9a-f]{4})\s+(\S+)\s*(.*)$", ln)
        if m:
            addr = int(m.group(1), 16)
            if elided and res:
                gap = res[-1][0] + res[-1][1]
                res += [(a, 2, 0, "(elided)", "") for a in range(gap, addr, 2)]
            elided = False
            ops = m.group(4).split("#")[0]
            ops = re.sub(r"<[^>]*>", "", ops).strip()
            res.append((addr, len(m.group(2)) // 2, int(m.group(2), 16), m.group(3), ops))
    return res


def asm_crosscheck(elf, bdir, name):
    """Reassemble GNU's listing of .text with asm.py; every encoding must match"""
    lines = objdump_lines(elf)
    asm = asm_module()
    src = []
    native = 0
    pc = 0
    for addr, size, word, mnem, ops in lines:
        if addr != pc:
            return {"instructions": len(lines), "reassembled": 0, "mismatches": 1,
                    "error": f".text not contiguous at {addr:#x}"}
        pc += size
        if mnem in TARGET_FORMATS:
            parts = [p.strip() for p in ops.split(",")]
            parts[-1] = "0x" + parts[-1]
            ops = ", ".join(parts)
        if mnem == "fence" and word == 0x0FF0000F:
            ops = ""
        known = mnem in asm.OPCODES or mnem in asm.C_MNEMONICS
        if known:
            src.append(f"{mnem} {ops}")
            native += 1
        else:  # an encoding asm.py has no mnemonic for (e.g. FENCE.I)
            src.append(f".word 0x{word:08x}" if size == 4 else f".half 0x{word:04x}")
    (bdir / f"{name}.objdump.s").write_text("\n".join(src) + "\n")
    try:
        got = asm.assemble_lines(src, name)
    except SystemExit as e:
        return {"instructions": len(lines), "reassembled": native, "mismatches": 1, "error": str(e)[-300:]}
    real = [ln for ln in lines if ln[3] != "(elided)"]
    bad = [(lines[i][0], lines[i][2], g[2], src[i]) for i, g in zip(range(len(lines)), got)
           if (g[1], g[2]) != lines[i][1:3]]
    return {"instructions": len(real), "reassembled": native,
            "compressed": sum(1 for ln in real if ln[1] == 2),
            "mismatches": len(bad) + abs(len(got) - len(lines)),
            "first_mismatch": (f"{bad[0][0]:#x}: gas {bad[0][1]:08x} asm.py {bad[0][2]:08x} ({bad[0][3]})"
                               if bad else None)}


_ASM = None


def asm_module():
    global _ASM
    if _ASM is None:
        sys.path.insert(0, str(rt.ROOT))
        import asm  # noqa: E402
        _ASM = asm
    return _ASM


def asm_mnemonics():
    a = asm_module()
    return set(a.OPCODES) | a.C_MNEMONICS


def run_test(vvp, name, ram_aw, outdir, bdir, modes=None, suite="rv32ui", config="rv32i"):
    tag = name if suite == "rv32ui" else f"{suite}-{name}"
    elf = build(name, bdir, ram_aw, suite, config) if suite == "rv32ui" else build_as(tag, name, bdir, ram_aw, suite, config)
    hexf, dhex = bdir / f"{tag}.hex", bdir / f"{tag}.data.hex"
    img = elf2hex.convert(elf, hexf, dhex, ram_aw)
    xc = asm_crosscheck(elf, bdir, tag)
    return lockstep.run_image(vvp, f"{suite}-{name}", hexf, dhex, ram_aw, outdir, bdir, modes,
                              extra={"image": img, "asm_crosscheck": xc}, config=config)


def build_as(tag, name, bdir, ram_aw, suite, config):
    elf = build(name, bdir, ram_aw, suite, config)
    out = bdir / f"{tag}.elf"
    elf.replace(out)
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--only", default="")
    ap.add_argument("--ram-aw", type=int, default=rt.DEFAULT_RAM_AW)
    ap.add_argument("--jobs", type=int, default=4)
    ap.add_argument("--config", default="rv32i", choices=list(rt.CONFIGS))
    a = ap.parse_args()
    t0 = time.time()
    precise = rt.config_flags(a.config)["precise"]
    tests, skipped, oos = [], [], {}
    for suite in config_suites(a.config):
        for t in suite_tests(suite):
            key = f"{suite}-{t}"
            reason = OUT_OF_SCOPE_P.get(key) if precise else OUT_OF_SCOPE.get(t)
            if reason:
                skipped.append(key)
                oos[key] = reason
            elif not a.only or t in a.only.split(",") or key in a.only.split(","):
                tests.append((suite, t))
    vvp = rt.compile_tb(a.ram_aw, config=a.config)
    tag = "riscv_tests" + ("" if a.config == "rv32i" else f"_{a.config}")
    outdir = rt.RESULTS / tag
    bdir = rt.BUILD / tag
    for d in (outdir, bdir):
        d.mkdir(parents=True, exist_ok=True)
    per_test = {}
    with cf.ThreadPoolExecutor(max_workers=a.jobs) as ex:
        futs = {(su, t): ex.submit(run_test, vvp, t, a.ram_aw, outdir, bdir, None, su, a.config) for su, t in tests}
        for (su, t), f in futs.items():
            rows = f.result()
            per_test[f"{su}-{t}"] = rows
            ok = all(d["result"] == "PASS" for d in rows)
            xc = rows[0]["asm_crosscheck"]
            fails = [d for d in rows if d["result"] != "PASS"]
            print(f"{'PASS' if ok else 'FAIL'}  {su}-{t:16s} {len(rows)} modes, {rows[0]['counts']['instret']:5d} instr, "
                  f"{rows[0]['timing']['cycles']:6d} cycles (wait0), trace {rows[0]['counts']['trace_reg_events']}r/"
                  f"{rows[0]['counts']['trace_store_events']}s/{rows[0]['counts']['trace_trap_events']}x, asm.py "
                  f"{xc['reassembled']}/{xc['instructions']} words, {xc['mismatches']} diff"
                  + (f"\n      {fails[0]['run_id']}: {fails[0]['first_failure']}" if fails else "")
                  + (f"\n      asm.py: {xc.get('first_mismatch') or xc.get('error')}" if xc['mismatches'] else ""),
                  flush=True)
    runs = [d for rows in per_test.values() for d in rows]
    xcs = [rows[0]["asm_crosscheck"] for rows in per_test.values()]
    suites = {}
    for k, rows in per_test.items():
        su = k.split("-", 1)[0]
        e = suites.setdefault(su, {"tests": 0, "passed": 0})
        e["tests"] += 1
        e["passed"] += all(d["result"] == "PASS" for d in rows)
    summary = {
        "schema": "rtl-regression-summary-v1", "project": "rv32i",
        "suite": "riscv_tests_rv32ui" if a.config == "rv32i" else f"riscv_tests_{a.config}",
        "config": a.config, "environment": "env_p (machine mode)" if precise else "minimal (halt on ECALL)",
        "wall_s": round(time.time() - t0, 1),
        "source": {"repo": "https://github.com/riscv-software-src/riscv-tests",
                   "commit": subprocess.run(["git", "-C", str(RISCV_TESTS), "rev-parse", "HEAD"],
                                            capture_output=True, text=True).stdout.strip()},
        "tools": {"iverilog": rt.tool_version(["iverilog", "-V"]),
                  "gcc": rt.tool_version([elf2hex.PREFIX + "gcc", "--version"]), "python": sys.version.split()[0]},
        "tests": len(per_test),
        "tests_passed": sum(all(d["result"] == "PASS" for d in rows) for rows in per_test.values()),
        "per_suite": suites,
        "out_of_scope": oos if not a.only else {k: v for k, v in oos.items() if k.split("-", 1)[1] in a.only},
        "totals": {"runs": len(runs), "pass": sum(d["result"] == "PASS" for d in runs),
                   "fail": sum(d["result"] != "PASS" for d in runs),
                   "instret": sum(d["counts"]["instret"] or 0 for d in runs),
                   "trace_mismatches": sum(d["counts"]["trace_mismatches"] for d in runs),
                   "trap_events": sum(d["counts"]["trace_trap_events"] for d in runs),
                   "asm_words_checked": sum(x["reassembled"] for x in xcs),
                   "asm_words_total": sum(x["instructions"] for x in xcs),
                   "asm_mismatches": sum(x["mismatches"] or 0 for x in xcs)},
        "failed_runs": [{"run_id": d["run_id"], "failure": d["first_failure"]} for d in runs if d["result"] != "PASS"],
    }
    # a filtered run (--only) must not replace the full suite's roll-up
    (rt.RESULTS / (f"{tag}_only_summary.json" if a.only else f"{tag}_summary.json")).write_text(
        json.dumps(summary, indent=1) + "\n")
    t = summary["totals"]
    per = ", ".join(f"{k} {v['passed']}/{v['tests']}" for k, v in suites.items())
    print(f"{a.config}: {summary['tests_passed']}/{summary['tests']} tests ({per}), "
          f"{t['pass']}/{t['runs']} runs passed; {t['trace_mismatches']} trace mismatches; asm.py reproduced "
          f"{t['asm_words_checked'] - t['asm_mismatches']}/{t['asm_words_checked']} gas words; out of scope: {', '.join(oos)}")
    return 0 if t["fail"] == 0 and t["asm_mismatches"] == 0 else 1


if __name__ == "__main__":
    raise SystemExit(main())
