#!/usr/bin/env python3
"""Write tests/programs/v2_rvc_fetch.s / .exp: C-extension fetch and trap cases.

Each case needs an instruction at a particular alignment, so the program is
laid out here (every c.* / .half item is 2 bytes, everything else 4) and
c.nop padding puts each case where it must be; the expected link values,
mepc and mtval are the computed addresses.

  A  two compressed instructions in one word, then a 32-bit instruction that
     straddles two words (its first half comes from the carry buffer)
  B  a jump to a compressed instruction in the upper half of a word
  C  a jump to a 32-bit instruction in the upper half (the fill cycle), and a
     loop whose backward branch targets one (fill on every pass)
  D  links: c.jal and c.jalr write PC + 2, a 32-bit jal at an upper-half PC
     writes PC + 4
  E  traps on compressed / upper-half instructions: c.ebreak (mepc = mtval =
     its PC), two reserved 16-bit encodings (C.ADDI16SP with a zero
     immediate, C.LWSP with rd = x0; mtval = the encoding), a misaligned
     c.lw (cause 4, mtval = the address), an ECALL at an upper-half PC;
     the handler records (mcause, mepc, mtval) at 0x600 and resumes at
     mepc + 4, so each compressed fault is followed by a c.nop
  F  MRET to a compressed instruction in the upper half of a word
  G  two compressed branches in one word (the predictor is indexed by
     PC[8:1], so they have separate entries), in a 4-pass loop
  H  two compressed branches in one word that are both taken, on alternate
     passes, to different targets: if they shared a predictor entry, the
     second would be predicted taken with the first one's target, the
     direction would be right and only JALR targets are checked, so it
     would go to the wrong place (mutant bp_word_index, findings F5).
     G alone cannot show that: its first branch is never taken.

    python3 tests/gen_rvc_fetch.py
"""

import pathlib

REC = 0x600


class Layout:
    def __init__(self):
        self.items, self.pc, self.labels = [], 0, {}

    def emit(self, text):
        t = text.split("//")[0].strip()
        size = 0 if (not t or t.endswith(":")) else 2 if (t.startswith("c.") or t.startswith(".half")) else 4
        if t.endswith(":"):
            self.labels[t[:-1]] = self.pc
        self.items.append(text)
        self.pc += size
        return self.pc - size

    def align(self, mod4):
        """pad with c.nop until PC % 4 == mod4 (0 or 2)"""
        while self.pc % 4 != mod4:
            self.emit("c.nop")


def main():
    L = Layout()
    e = L.emit
    e("addi  x1, x0, trap")
    e("csrrw x0, mtvec, x1")
    e(f"addi  x31, x0, 0x{REC:X}")
    e("// A: two compressed in one word, then a straddling 32-bit instruction")
    L.align(0)
    e("c.li   x8, 5")
    e("c.addi x8, 3")
    e("c.li   x9, 1")
    a_straddle = e("addi  x10, x8, 100")
    assert a_straddle % 4 == 2
    e("c.mv   x11, x10")
    e("// B: jump to an upper-half compressed instruction")
    e("jal   x0, tB")
    L.align(0)
    e("c.li  x12, 31")             # skipped (lower half of the target's word)
    e("tB:")
    assert L.labels["tB"] % 4 == 2
    e("c.li  x12, 7")
    e("// C: jump to an upper-half 32-bit instruction; loop with an upper-half 32-bit target")
    e("jal   x0, tC")
    L.align(0)
    e("c.li  x13, 9")
    e("tC:")
    e("addi  x13, x0, 77")
    assert L.labels["tC"] % 4 == 2
    e("addi  x14, x0, 3")
    e("addi  x15, x0, 0")
    L.align(0)
    e("c.nop")
    e("Lc:")
    e("addi  x15, x15, 1")
    assert L.labels["Lc"] % 4 == 2
    e("addi  x14, x14, -1")
    e("bne   x14, x0, Lc")
    e("// D: links")
    L.align(2)
    d_cjal = e("c.jal tD1")
    e("c.li  x1, 0")               # skipped
    e("tD1:")
    e("addi  x16, x1, 0")          # c.jal link
    e("addi  x5, x0, tD2")
    L.align(0)
    d_cjalr = e("c.jalr x5")
    e("c.li  x1, 0")               # skipped
    e("tD2:")
    e("addi  x17, x1, 0")          # c.jalr link
    L.align(2)
    d_jal = e("jal   x1, tD3")
    e("tD3:")
    e("addi  x18, x1, 0")          # 32-bit jal link at an upper-half PC
    e("// E: traps")
    L.align(2)
    e_ebreak = e("c.ebreak")
    e("c.nop")
    L.align(0)
    e_ill = e(".half 0x6101")     # c.addi16sp sp, 0: reserved
    e("c.nop")
    e_ill2 = e(".half 0x4002")    # c.lwsp x0, 0(sp): reserved (rd = x0)
    e("c.nop")
    e("addi  x8, x0, 0x102")
    e_mis = e("c.lw  x9, 0(x8)")  # misaligned load
    e("c.nop")
    L.align(2)
    e_ecall = e("ecall")
    e("// F: MRET to an upper-half compressed instruction")
    e("addi  x5, x0, tF")
    e("csrrw x0, mepc, x5")
    e("mret")
    L.align(0)
    e("c.li  x19, 1")              # skipped
    e("tF:")
    e("c.li  x19, 9")
    assert L.labels["tF"] % 4 == 2
    e("csrrci x0, mstatus, 8")    # MRET set MIE from MPIE: clear it again
    e("// G: two compressed branches in one word")
    e("addi  x14, x0, 4")
    e("addi  x9, x0, 0")
    e("addi  x20, x0, 0")
    e("Lg:")
    e("addi  x20, x20, 1")
    e("c.addi x14, -1")
    L.align(0)
    g_word = e("c.bnez x9, bad")  # never taken
    e("c.bnez x14, Lg")            # taken three times
    e("// H: two taken compressed branches in one word, different targets")
    e("addi  x14, x0, 4")
    e("addi  x8, x0, 0")
    e("addi  x24, x0, 0")
    e("addi  x25, x0, 0")
    e("Lh:")
    e("addi  x24, x24, 1")
    e("addi  x14, x14, -1")
    e("xori  x8, x8, 1")           # 1, 0, 1, 0: the first branch is taken on passes 1 and 3
    L.align(0)
    h_word = e("c.bnez x8, Th")    # taken on odd passes
    e("c.bnez x14, Lh")            # reached on passes 2 and 4: taken on pass 2 only
    e("jal   x0, Hd")
    e("Th:")
    e("addi  x25, x25, 1")
    e("bne   x14, x0, Lh")
    e("Hd:")
    e("addi  x1, x0, 1")
    e("lui   x3, 0x80001")
    e("sw    x1, 0(x3)")
    e("halt:")
    e("jal   x0, halt")
    e("bad:")
    e("addi  x1, x0, 0x0BA")
    e("lui   x3, 0x80001")
    e("sw    x1, 0(x3)")
    e("jal   x0, halt")
    e("trap:")
    for t in ["csrrs x21, mcause, x0", "csrrs x22, mepc, x0", "csrrs x23, mtval, x0", "sw    x21, 0(x31)",
              "sw    x22, 4(x31)", "sw    x23, 8(x31)", "addi  x31, x31, 12", "addi  x22, x22, 4",
              "csrrw x0, mepc, x22", "mret"]:
        e(t)
    assert g_word % 4 == 0 and h_word % 4 == 0

    here = pathlib.Path(__file__).resolve().parent / "programs"
    hdr = [f"// Generated by tests/gen_rvc_fetch.py: C-extension fetch and trap cases (see there)."]
    (here / "v2_rvc_fetch.s").write_text("\n".join(hdr + L.items) + "\n")
    recs = [(3, e_ebreak, e_ebreak), (2, e_ill, 0x6101), (2, e_ill2, 0x4002), (4, e_mis, 0x102), (11, e_ecall, 0)]
    exp = ["# Generated by tests/gen_rvc_fetch.py", "CONFIG zicsr_mc",
           "x10 108", "x11 108", "x12 7", "x13 77", "x15 3",
           f"x16 0x{d_cjal + 2:X}", f"x17 0x{d_cjalr + 2:X}", f"x18 0x{d_jal + 4:X}",
           "x19 9", "x20 4", "x24 4", "x25 2", f"x31 0x{REC + 12 * len(recs):X}"]
    for n, (cause, pc, tval) in enumerate(recs):
        exp += [f"M 0x{REC + 12 * n:X} {cause}", f"M 0x{REC + 12 * n + 4:X} 0x{pc:X}",
                f"M 0x{REC + 12 * n + 8:X} 0x{tval:X}"]
    exp += [f"TRAPS {len(recs)}", "IRQS 0", "T 1"]
    (here / "v2_rvc_fetch.exp").write_text("\n".join(exp) + "\n")
    import sys
    sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))
    import asm
    got = asm.assemble_lines((here / "v2_rvc_fetch.s").read_text().splitlines(), "v2_rvc_fetch.s")
    assert got[-1][0] + got[-1][1] == L.pc, "layout model disagrees with asm.py"
    print(f"v2_rvc_fetch: {L.pc} bytes, cases at A 0x{a_straddle:X}, D 0x{d_cjal:X}, E 0x{e_ebreak:X}, G 0x{g_word:X}, H 0x{h_word:X}")


if __name__ == "__main__":
    main()
