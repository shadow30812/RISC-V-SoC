"""Assembler-only cross-check of asm.py on RV32IMC code (no simulation).

Builds every riscv-tests program of rv32ui, rv32um, rv32uc and rv32mi with
-march=rv32imc_zicsr (so GCC emits compressed instructions wherever it can),
disassembles .text with GNU objdump and re-assembles the listing with asm.py
(run_riscv_tests.asm_crosscheck). Every 16- and 32-bit encoding must match.

rv32ui-fence_i is skipped: it needs Zifencei, which the core does not implement.
Output: results/asm_rvc_crosscheck.json; exit status 0 only with 0 mismatches.

    python3 asm_rvc_crosscheck.py
"""

import json
import pathlib
import sys

import run_riscv_tests as rr

HERE = pathlib.Path(__file__).resolve().parent
SUITES = ("rv32ui", "rv32um", "rv32uc", "rv32mi")
SKIP = {"fence_i"}


def main():
    bdir = HERE / "build" / "xc_rvc"
    bdir.mkdir(parents=True, exist_ok=True)
    per_test = {}
    for suite in SUITES:
        for t in rr.suite_tests(suite):
            if t in SKIP:
                continue
            elf = rr.build(t, bdir, 14, suite, "zicsr_mc")
            x = rr.asm_crosscheck(elf, bdir, f"{suite}-{t}")
            per_test[f"{suite}-{t}"] = x
            if x["mismatches"]:
                print(f"FAIL  {suite}-{t}: {x.get('first_mismatch') or x.get('error')}")
    tot = {"programs": len(per_test),
           "instructions": sum(x["instructions"] for x in per_test.values()),
           "compressed": sum(x.get("compressed", 0) for x in per_test.values()),
           "reassembled_from_mnemonics": sum(x["reassembled"] for x in per_test.values()),
           "mismatches": sum(x["mismatches"] for x in per_test.values())}
    out = HERE / "results" / "asm_rvc_crosscheck.json"
    out.write_text(json.dumps({"march": "rv32imc_zicsr", "skipped": sorted(SKIP), "totals": tot,
                               "per_test": per_test}, indent=1) + "\n")
    print(f"asm_rvc_crosscheck: {tot['programs']} programs, {tot['instructions']} instructions "
          f"({tot['compressed']} compressed, {tot['reassembled_from_mnemonics']} from mnemonics), "
          f"{tot['mismatches']} mismatches -> {out.relative_to(HERE)}")
    return 0 if tot["mismatches"] == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
