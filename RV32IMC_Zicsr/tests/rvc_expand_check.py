#!/usr/bin/env python3
"""Exhaustive check of src/rvc_expand.v (the RV32C expander).

tests/tb_rvc_expand.v dumps the expansion of every 16-bit value with
bits 1:0 != 11 (49152 halfwords). Two independent references:

1. iss.expand_c (the reference ISS's own expander): equal 32-bit word and
   equal legality for every halfword.
2. GNU objdump (binutils, -march=rv32ic object files): with aliases on,
   objdump prints a compressed instruction in its 32-bit form, so the
   listing of each halfword and the listing of the RTL's expansion, placed
   at the same address, must read the same; a halfword the RTL calls
   illegal must not be a known instruction to objdump either. Two documented
   exceptions: HINT encodings, which GNU prints in their c.* form (HINT_FORMS
   rewrites them to the expansion's listing), and reserved encodings GNU's
   disassembler still decodes (reserved_gnu_decodes()).

    python3 tests/rvc_expand_check.py
Output: tests/results/rvc_expand_check.json.
"""

import json
import pathlib
import re
import subprocess
import sys

HERE = pathlib.Path(__file__).resolve().parent
ROOT = HERE.parent
sys.path.insert(0, str(ROOT / "sw"))
import elf2hex  # noqa: E402
import iss  # noqa: E402

BDIR = HERE / "build" / "rvc"


# GNU prints HINT encodings (rd = x0, or a zero shift amount) in their c.* form,
# and C.MV as the alias "mv"; each rule rewrites GNU's text to the listing of
# the spec's expansion (same architectural effect: rd = x0 writes are dropped)
HINT_FORMS = [
    (r"^c\.nop (\S+)$", r"li zero,\1"),                      # C.ADDI x0, imm
    (r"^c\.li zero,(\S+)$", r"li zero,\1"),                  # C.LI x0, imm
    (r"^li zero,0$", "nop"),                                   # C.LI x0, 0 = addi x0, x0, 0
    (r"^c\.lui zero,(\S+)$", r"lui zero,\1"),                # C.LUI x0, imm
    (r"^c\.slli zero,(\S+)$", r"slli zero,zero,\1"),         # C.SLLI x0, shamt
    (r"^c\.(slli|srli|srai)64 (\S+)$", r"\1 \2,\2,0x0"),       # shift by 0
    (r"^c\.(mv|add) zero,(\S+)$", r"add zero,zero,\2"),       # C.MV / C.ADD to x0
    (r"^mv (\S+),(\S+)$", r"add \1,zero,\2"),                 # C.MV = add rd, x0, rs2
    (r"^addi (\S+),\1,0$", r"mv \1,\1"),                       # C.ADDI rd, 0 (objdump: mv)
]


def reserved_gnu_decodes(c):
    """reserved RV32C encodings that GNU's disassembler still decodes (Spike and
    this core trap them): a shift amount with bit 5 set (C.SLLI / C.SRLI / C.SRAI;
    reserved for custom extensions on RV32), and C.ADDI16SP with a zero immediate"""
    q, f3 = c & 3, (c >> 13) & 7
    shift = c >> 12 & 1 and ((q == 2 and f3 == 0) or (q == 1 and f3 == 4 and (c >> 10) & 3 in (0, 1)))
    addi16sp_zero = q == 1 and f3 == 3 and (c >> 7) & 31 == 2 and (c & 0x107C) == 0
    return bool(shift or addi16sp_zero)


def rtl_dump():
    BDIR.mkdir(parents=True, exist_ok=True)
    vvp, out = BDIR / "tb_rvc_expand.vvp", BDIR / "rtl.txt"
    subprocess.run(["iverilog", "-g2005", "-Wall", "-o", str(vvp), str(ROOT / "src" / "rvc_expand.v"),
                    str(HERE / "tb_rvc_expand.v")], check=True)
    subprocess.run(["vvp", "-n", str(vvp), f"+out={out}"], check=True, capture_output=True)
    rows = []
    for ln in out.read_text().split("\n"):
        if ln.strip():
            c, inst, il = ln.split()
            rows.append((int(c, 16), int(inst, 16), il == "1"))
    return rows


def listing(lines, name):
    """assemble .insn lines (one entry per 4 bytes) -> {address: 'mnemonic operands'}"""
    s, o = BDIR / f"{name}.s", BDIR / f"{name}.o"
    s.write_text(".text\n" + "\n".join(lines) + "\n")
    subprocess.run([elf2hex.PREFIX + "gcc", "-march=rv32ic", "-mabi=ilp32", "-c", str(s), "-o", str(o)], check=True)
    out = subprocess.run([elf2hex.PREFIX + "objdump", "-d", str(o)], capture_output=True, text=True,
                         check=True).stdout
    res = {}
    for ln in out.splitlines():
        m = re.match(r"^\s*([0-9a-f]+):\s+([0-9a-f]{8}|[0-9a-f]{4})\s+(.*)$", ln)
        if m and int(m.group(1), 16) % 4 == 0:
            res[int(m.group(1), 16)] = re.sub(r"\s+", " ", m.group(3).split("#")[0].strip())
    return res


def main():
    rows = rtl_dump()
    hint_rules = [(re.compile(a), b) for a, b in HINT_FORMS]
    iss_bad = [(c, inst, il) for c, inst, il in rows
               if (iss.expand_c(c) is None) != il or (not il and iss.expand_c(c) != inst)]
    # GNU: halfword k at address 4k (padded with c.nop), expansion at the same address
    # (.insn, not .half / .word: objdump only disassembles bytes marked as instructions)
    lst_c = listing([f".insn 2, 0x{c:04x}\n.insn 2, 0x0001" for c, _, _ in rows], "rvc_half")
    lst_x = listing([f".insn 4, 0x{(inst if not il else 0x13):08x}" for _, inst, il in rows], "rvc_expanded")
    unknown = re.compile(r"^(\.insn|\.short|\.2byte|unknown|0x)")
    gnu_bad, gnu_legal_but_rtl_illegal = [], []
    for k, (c, inst, il) in enumerate(rows):
        a = 4 * k
        tc = lst_c.get(a, "?")
        if il:
            # the all-zero halfword is "unimp" to GNU (the defined-illegal instruction)
            if not (unknown.match(tc) or tc == "unimp" or reserved_gnu_decodes(c)):
                gnu_legal_but_rtl_illegal.append((c, tc))
        else:
            for rx, rep in hint_rules:
                tc = rx.sub(rep, tc)
            if tc != lst_x.get(a, "?"):
                gnu_bad.append((c, tc, lst_x.get(a, "?")))
    res = {"halfwords": len(rows), "illegal": sum(il for _, _, il in rows),
           "iss_differences": len(iss_bad),
           "gnu_text_differences": len(gnu_bad),
           "gnu_known_but_rtl_illegal": len(gnu_legal_but_rtl_illegal),
           "examples": {"iss": [f"{c:04x}" for c, _, _ in iss_bad[:10]],
                        "gnu": [f"{c:04x}: '{a}' vs '{b}'" for c, a, b in gnu_bad[:20]],
                        "gnu_known": [f"{c:04x}: '{t}'" for c, t in gnu_legal_but_rtl_illegal[:20]]}}
    (HERE / "results" / "rvc_expand_check.json").write_text(json.dumps(res, indent=1) + "\n")
    print(json.dumps(res, indent=1))
    ok = not iss_bad and not gnu_bad and not gnu_legal_but_rtl_illegal
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
