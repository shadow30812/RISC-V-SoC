#!/usr/bin/env python3
"""Constrained-random lockstep test for the v2.0 configurations: RTL against tests/iss.py.

    python3 tests/random_v2.py --config zicsr_m [--count N] [--seed S] [--length L] [--jobs J]

Extends tests/random_test.py's generator (which stays unchanged for the v1.1
core, so its published numbers stay reproducible) with:

* M extension (rv32im, zicsr_m, zicsr_mc): MUL / MULH / MULHSU / MULHU /
  DIV / DIVU / REM / REMU on random registers, a quarter of the time right
  after an operand is set to a corner value (0, 1, -1, -2^31, 2^31-1, a power
  of two), and products / quotients used immediately by the next instruction
  (the multiply-use interlock and divider stalls);
* precise configurations (zicsr*): a trap handler at address 4, installed in
  mtvec, with
    - CSR instructions on mscratch, mstatus (MIE set / cleared at random:
      interrupt windows open and close), mie, mtvec reads, misa, minstret,
      and the time-dependent mcycle / mip reads (values replayed from the RTL);
    - synchronous exceptions the handler skips (mepc + 4): ECALL, EBREAK,
      illegal encodings, misaligned loads / stores, load / store bus errors
      (the tb_core.v ERR window);
    - external interrupts raised at random by the testbench (+irq_rand),
      which the handler clears through EXT_IRQ, and occasional WFI;
  the program ends by disabling interrupts and spinning on "j .".
* C extension (zicsr_mc): about 30 % of the items are compressed
  instructions (every RV32C form: ALU ops on x8..x15 and on full registers,
  c.lw / c.sw / c.lwsp / c.swsp on the data window, c.beqz / c.bnez / c.j /
  c.jal forward over a few items, c.jr / c.jalr through x31), so 32-bit
  instructions land at halfword offsets and straddle words, branch targets
  sit at halfword addresses, and traps / interrupts / MRET hit compressed
  instructions. Faulting compressed instructions (c.ebreak, illegal 16-bit
  encodings, misaligned or bus-error c.lw / c.sw) are each followed by a
  c.nop: the handler cannot read instruction memory to learn the length
  (Harvard), so it always resumes at mepc + 4.

Each program runs once in a random MMIO timing mode through
tests/lockstep.py: the RTL trace (register writes, stores, trap entries) and
the retired-instruction count must equal the ISS's, event for event; the
ISS takes interrupts and time-dependent values from the RTL trace and
computes everything else itself.

Reserved registers: x24 ERR window base (0x8000_2000), x25 0x8000_1000
(TOHOST / EXT_IRQ page), x26 / x27 trap-handler temporaries, x28 data base
(0x100), x29 loop counter, x30 MMIO scratch base (0x8000_0000), x31 JALR /
CSR scratch. JSON per run in tests/results/random_<config>/, roll-up in
tests/results/random_<config>_summary.json.
"""

import argparse
import concurrent.futures as cf
import json
import random
import subprocess
import sys
import time
import pathlib

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import lockstep  # noqa: E402
import random_test as rv1  # noqa: E402
import run_tests as rt  # noqa: E402

FREE = list(range(1, 24))
CREGS = list(range(8, 16))  # the x8..x15 registers of the 3-bit compressed fields
CORNERS = [0, 1, -1, -2**31, 2**31 - 1, 1 << 16, -2, 3]


def enc_csr(f3, csr, rs1, rd):
    return (csr << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | 0x73


M_OPS = ["mul", "mulh", "mulhsu", "mulhu", "div", "divu", "rem", "remu"]
CSR_OPS = {1: "csrrw", 2: "csrrs", 3: "csrrc", 5: "csrrwi", 6: "csrrsi", 7: "csrrci"}


class GenV2(rv1.Gen):
    def __init__(self, seed, length, config):
        super().__init__(seed, length)
        f = rt.config_flags(config)
        self.precise, self.en_m, self.en_c = f["precise"], f["en_m"], f["en_c"]
        self.mix = {}
        # random external interrupts about every irq_rand cycles (0: none, and then no WFI)
        self.irq_rand = self.r.choice([0, 60, 150, 400]) if self.precise else 0

    def count(self, k):
        self.mix[k] = self.mix.get(k, 0) + 1

    def reg(self):
        return f"x{self.r.choice(FREE)}"

    def word(self, w, what):
        self.count(what)
        self.emit(f".word 0x{w & 0xFFFFFFFF:08x}")

    def ins(self, text, what):
        self.count(what)
        self.emit(text)

    def csr(self, f3, csr, src, rd, what):
        """CSR instruction; src is a register number (f3 < 4) or a zimm"""
        self.ins(f"{CSR_OPS[f3]} x{rd}, {csr:#x}, {f'x{src}' if f3 < 4 else src}", what)

    def li(self, rd, v):
        v &= 0xFFFFFFFF
        hi, lo = (v + 0x800) >> 12 & 0xFFFFF, v & 0xFFF
        lo = lo - 0x1000 if lo >= 0x800 else lo
        self.emit(f"lui x{rd}, {hi:#x}")
        self.emit(f"addi x{rd}, x{rd}, {lo}")

    def muldiv(self):
        rd, rs1, rs2 = (self.r.choice(FREE) for _ in range(3))
        if self.r.random() < 0.25:
            self.li(self.r.choice((rs1, rs2)), self.r.choice(CORNERS))
        f3 = self.r.randrange(8)
        self.ins(f"{M_OPS[f3]} x{rd}, x{rs1}, x{rs2}", M_OPS[f3])
        if self.r.random() < 0.4:  # use the result immediately
            self.emit(f"add x{self.r.choice(FREE)}, x{rd}, x{self.r.choice(FREE)}")

    def csr_op(self):
        c = self.r.random()
        rd = self.r.choice(FREE + [0])
        if c < 0.35:  # mscratch, every form
            f3 = self.r.choice([1, 2, 3, 5, 6, 7])
            src = self.r.choice(FREE + [0]) if f3 < 4 else self.r.randrange(32)
            self.csr(f3, 0x340, src, rd, "csr_mscratch")
        elif c < 0.55:  # open / close the interrupt window (mstatus.MIE)
            self.csr(6 if self.r.random() < 0.6 else 7, 0x300, 8, rd, "csr_mstatus_mie")
        elif c < 0.65:
            self.csr(2, self.r.choice([0x301, 0x305, 0x304, 0xF14]), 0, rd, "csr_read")
        elif c < 0.80:
            self.csr(2, 0xB02, 0, rd, "csr_minstret")
        elif c < 0.92:
            self.csr(2, self.r.choice([0xB00, 0xC00, 0xC01]), 0, rd, "csr_time")
        else:
            self.csr(2, 0x344, 0, rd, "csr_mip")

    # ------------------------------------------------------------ compressed (EN_C)
    def creg(self):
        return f"x{self.r.choice(CREGS)}"

    def nz(self, lo, hi, step=1):
        return self.r.choice([v for v in range(lo, hi + 1, step) if v != 0])

    def compressed(self, allow_ctrl=True):
        r = self.r
        c = r.random()
        full = [x for x in FREE if x != 2]  # sp (x2) is the c.*sp base
        rd = f"x{r.choice(full)}"
        if c < 0.08:
            self.ins(f"c.addi {rd}, {self.nz(-32, 31)}", "c.addi")
        elif c < 0.14:
            self.ins(f"c.li {rd}, {r.randint(-32, 31)}", "c.li")
        elif c < 0.19:
            v = self.nz(-32, 31)
            self.ins(f"c.lui {rd}, {v & 0xFFFFF if v < 0 else v:#x}", "c.lui")
        elif c < 0.23:
            self.ins(f"c.addi16sp x2, {self.nz(-512, 496, 16)}", "c.addi16sp")
        elif c < 0.27:
            self.ins(f"c.addi4spn {self.creg()}, x2, {r.randrange(4, 1024, 4)}", "c.addi4spn")
        elif c < 0.32:
            self.ins(f"c.slli {rd}, {r.randint(1, 31)}", "c.slli")
        elif c < 0.37:
            self.ins(f"{r.choice(['c.srli', 'c.srai'])} {self.creg()}, {r.randint(1, 31)}", "c.shift")
        elif c < 0.41:
            self.ins(f"c.andi {self.creg()}, {r.randint(-32, 31)}", "c.andi")
        elif c < 0.50:
            self.ins(f"{r.choice(['c.sub', 'c.xor', 'c.or', 'c.and'])} {self.creg()}, {self.creg()}", "c.alu")
        elif c < 0.56:
            self.ins(f"c.mv {rd}, x{r.choice(FREE)}", "c.mv")
        elif c < 0.62:
            self.ins(f"c.add {rd}, x{r.choice(FREE)}", "c.add")
        elif c < 0.72:  # c.lw / c.sw: a prime register points into the data window
            b = self.creg()
            self.emit(f"addi {b}, x28, {r.randrange(0, 640, 4)}")
            op = r.choice(["c.lw", "c.sw"])
            other = self.creg()
            self.ins(f"{op} {other}, {r.randrange(0, 128, 4)}({b})", op)
        elif c < 0.80:  # c.lwsp / c.swsp: sp points into the data window
            self.emit(f"addi x2, x28, {r.randrange(0, 512, 4)}")
            if r.random() < 0.5:
                self.ins(f"c.lwsp {rd}, {r.randrange(0, 256, 4)}(x2)", "c.lwsp")
            else:
                self.ins(f"c.swsp x{r.choice(FREE)}, {r.randrange(0, 256, 4)}(x2)", "c.swsp")
        elif not allow_ctrl or c < 0.84:
            self.ins("c.nop", "c.nop")
        elif c < 0.90:  # forward compressed branch
            lab = self.label()
            self.ins(f"{r.choice(['c.beqz', 'c.bnez'])} {self.creg()}, {lab}", "c.branch")
            for _ in range(r.randint(1, 3)):
                self.compressed(allow_ctrl=False) if r.random() < 0.5 else self.alu()
            self.emit(f"{lab}:")
        elif c < 0.95:  # c.j / c.jal (link x1)
            lab = self.label()
            op = r.choice(["c.j", "c.jal"])
            self.ins(f"{op} {lab}", op)
            for _ in range(r.randint(0, 2)):
                self.compressed(allow_ctrl=False) if r.random() < 0.5 else self.alu()
            self.emit(f"{lab}:")
        else:  # c.jr / c.jalr through x31
            lab = self.label()
            op = r.choice(["c.jr", "c.jalr"])
            self.emit(f"addi x31, x0, {lab}")
            self.ins(f"{op} x31", op)
            for _ in range(r.randint(0, 2)):
                self.alu()
            self.emit(f"{lab}:")

    def cfault(self):
        """a faulting compressed instruction, padded with c.nop (the handler resumes at mepc + 4)"""
        r = self.r
        c = r.random()
        if c < 0.25:
            self.ins("c.ebreak", "c.ebreak")
        elif c < 0.5:
            self.word16(r.choice([0x0000, 0x6101, 0x1082, 0x9C21, 0x2002]), "c.illegal")
        else:
            b, other = self.creg(), self.creg()
            op = r.choice(["c.lw", "c.sw"])
            if c < 0.75:
                self.emit(f"addi {b}, x28, {r.choice([1, 2, 3])}")  # misaligned base
                self.ins(f"{op} {other}, {r.randrange(0, 64, 4)}({b})", f"misaligned_{op}")
            else:
                self.emit(f"addi {b}, x24, 0")  # ERR window
                self.ins(f"{op} {other}, {r.randrange(0, 64, 4)}({b})", f"bus_error_{op}")
        self.emit("c.nop")

    def word16(self, h, what):
        self.count(what)
        self.emit(f".half 0x{h:04x}")

    def fault(self):
        if self.en_c and self.r.random() < 0.4:
            self.cfault()
            return
        c = self.r.random()
        if c < 0.2:
            self.count("ecall")
            self.emit("ecall")
        elif c < 0.3:
            self.count("ebreak")
            self.emit("ebreak")
        elif c < 0.45:
            self.word(self.r.choice([0x00000000, 0xFFFFFFFF, 0x0000707F, enc_csr(1, 0x7C0, 0, 1),
                                     enc_csr(1, 0xC00, 1, 0)]), "illegal")
        elif c < 0.75:  # misaligned
            op = self.r.choice(["lw", "lh", "lhu", "sw", "sh"])
            off = self.r.choice([1, 2, 3]) if op in ("lw", "sw") else self.r.choice([1, 3])
            self.count(f"misaligned_{op}")
            if op[0] == "l":
                self.emit(f"{op} {self.reg()}, {off}(x28)")
            else:
                self.emit(f"{op} {self.src()}, {off}(x28)")
        else:  # bus error
            off = self.r.randrange(0, 64, 4)
            if self.r.random() < 0.5:
                self.count("bus_error_load")
                self.emit(f"lw {self.reg()}, {off}(x24)")
            else:
                self.count("bus_error_store")
                self.emit(f"sw {self.src()}, {off}(x24)")

    def body(self, k, allow_ctrl=True, in_loop=False):
        for _ in range(k):
            if self.en_c and self.r.random() < 0.3:
                self.compressed(allow_ctrl)
                continue
            c = self.r.random()
            if self.en_m and c < 0.12:
                self.muldiv()
            elif self.precise and c < 0.20:
                self.csr_op()
            elif self.precise and c < 0.25:
                self.fault()
            elif self.precise and self.irq_rand and c < 0.26:
                self.ins("wfi", "wfi")
            else:
                super().body(1, allow_ctrl, in_loop)

    def program(self):
        if self.precise:
            self.emit("jal x0, start")
            # trap handler at address 4: interrupts clear EXT_IRQ, exceptions skip the instruction
            self.emit("handler:")
            self.ins("csrrs x26, mcause, x0", "h")
            self.emit("blt x26, x0, irq")
            self.ins("csrrs x27, mepc, x0", "h")
            self.emit("addi x27, x27, 4")
            self.ins("csrrw x0, mepc, x27", "h")
            self.emit("sw x26, 252(x30)")                      # record the cause (a store event)
            self.ins("mret", "h")
            self.emit("irq:")
            self.emit("sw x0, 16(x25)")                        # EXT_IRQ = 0
            self.ins("mret", "h")
            self.emit("start:")
            # the handler's base registers first: an interrupt may arrive as soon as MIE is set
            self.emit("lui x25, 0x80001")
            self.emit("lui x24, 0x80002")
            self.emit("lui x30, 0x80000")
            self.emit("addi x31, x0, handler")
            self.ins("csrrw x0, mtvec, x31", "h")
            self.li(31, 0x800)
            self.ins("csrrs x0, mie, x31", "h")  # MEIE
            self.ins("csrrsi x0, mstatus, 8", "h")  # MIE
        self.emit(f"addi x28, x0, {rv1.DATA_BASE}")
        self.emit("lui x30, 0x80000")
        for rr in self.r.sample(FREE, 8):
            self.emit(f"lui x{rr}, {self.r.randint(0, 0xFFFFF):#x}")
            self.emit(f"addi x{rr}, x{rr}, {self.imm12()}")
        done = 0
        while done < self.n:
            if self.r.random() < 0.15:
                iters = self.r.randint(2, 5)
                lab = self.label()
                self.emit(f"addi x29, x0, {iters}")
                self.emit(f"{lab}:")
                k = self.r.randint(3, 10)
                self.body(k, in_loop=True)
                self.emit("addi x29, x29, -1")
                self.emit(f"bne x29, x0, {lab}")
                done += k + 3
            else:
                k = self.r.randint(5, 15)
                self.body(k)
                done += k
        if self.precise:
            self.ins("csrrci x0, mstatus, 8", "h")
            self.emit("end:")
            self.emit("jal x0, end")
        else:
            self.emit("ecall")
        return "\n".join(self.lines) + "\n"


def one(seed, length, vvp, outdir, config, ram_aw=rt.DEFAULT_RAM_AW):
    g = GenV2(seed, length, config)
    src = g.program()
    name = f"rand_{config}_{seed}"
    bdir = rt.BUILD / f"random_{config}"
    bdir.mkdir(parents=True, exist_ok=True)
    s_path, hexf = bdir / f"{name}.s", bdir / f"{name}.hex"
    s_path.write_text(src)
    r = subprocess.run([sys.executable, str(rt.ROOT / "asm.py"), str(s_path), str(hexf)],
                       capture_output=True, text=True, stdin=subprocess.DEVNULL)
    if r.returncode:
        raise RuntimeError(f"seed {seed}: assembly failed: {r.stdout}{r.stderr}")
    rr = random.Random(seed * 7919)
    mode = rr.choice(list(rt.MMIO_MODES))
    extra = {"irq_rand": g.irq_rand} if g.irq_rand else {}
    checks = "8 0 0\n" if g.precise else "3 0 0000000b\n"
    rows = lockstep.run_image(vvp, name, hexf, None, ram_aw, outdir, bdir, modes=(mode,), checks=checks,
                              config=config, plus_extra=extra, seeds=(seed,))
    d = rows[0]
    d["test"] = "random"
    d["mix"] = g.mix
    (outdir / f"{d['run_id']}.json").write_text(json.dumps(d, indent=1) + "\n")
    return d


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--config", default="zicsr_m", choices=[c for c in rt.CONFIGS if c != "rv32i"])
    ap.add_argument("--count", type=int, default=200)
    ap.add_argument("--seed", type=int, default=2000)
    ap.add_argument("--length", type=int, default=250)
    ap.add_argument("--jobs", type=int, default=4)
    ap.add_argument("--ram-aw", type=int, default=rt.DEFAULT_RAM_AW)
    a = ap.parse_args()
    t0 = time.time()
    vvp = rt.compile_tb(a.ram_aw, config=a.config)
    outdir = rt.RESULTS / f"random_{a.config}"
    outdir.mkdir(parents=True, exist_ok=True)
    results = []
    with cf.ThreadPoolExecutor(max_workers=a.jobs) as ex:
        for d in ex.map(lambda s: one(s, a.length, vvp, outdir, a.config, a.ram_aw), range(a.seed, a.seed + a.count)):
            results.append(d)
            if d["result"] != "PASS":
                print(f"FAIL {d['run_id']}: {d['first_failure']}", flush=True)
    keys = ["instret", "mmio_reads", "mmio_writes", "mmio_wait_cycles", "trace_reg_events", "trace_store_events",
            "trace_trap_events", "trace_nondet_values", "trace_mismatches", "traps", "interrupts", "mmio_errors",
            "assert_failures", "check_failures"]
    totals = {k: sum(d["counts"].get(k) or 0 for d in results) for k in keys}
    totals["cycles"] = sum(d["timing"]["cycles"] or 0 for d in results)
    totals["runs"] = len(results)
    totals["pass"] = sum(d["result"] == "PASS" for d in results)
    totals["fail"] = totals["runs"] - totals["pass"]
    mix = {}
    for d in results:
        for k, v in d["mix"].items():
            mix[k] = mix.get(k, 0) + v
    summary = {"schema": "rtl-regression-summary-v1", "project": "rv32i", "suite": f"random_{a.config}",
               "config": a.config, "wall_s": round(time.time() - t0, 1), "ram_addr_width": a.ram_aw,
               "seeds": [a.seed, a.seed + a.count - 1],
               "tools": {"iverilog": rt.tool_version(["iverilog", "-V"]), "python": sys.version.split()[0]},
               "totals": totals, "static_mix_v2": mix,
               "failed_runs": [{"run_id": d["run_id"], "seed": d["seed"], "failure": d["first_failure"]}
                               for d in results if d["result"] != "PASS"]}
    (rt.RESULTS / f"random_{a.config}_summary.json").write_text(json.dumps(summary, indent=1) + "\n")
    print(f"random {a.config}: {totals['pass']}/{totals['runs']} passed, {totals['instret']} instructions, "
          f"{totals['trace_reg_events']} register writes, {totals['trace_store_events']} stores, "
          f"{totals['trace_trap_events']} traps ({totals['interrupts']} interrupts) compared; "
          f"{totals['trace_nondet_values']} replayed values")
    return 0 if totals["fail"] == 0 else 1


if __name__ == "__main__":
    raise SystemExit(main())
