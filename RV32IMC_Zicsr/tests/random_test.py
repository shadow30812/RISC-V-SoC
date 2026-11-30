#!/usr/bin/env python3
"""Constrained-random differential test: RTL (tests/tb_core.v) against tests/iss.py.

    python3 tests/random_test.py [--count N] [--seed S] [--length L] [--jobs J]

Each seed generates one program (asm.py syntax) that uses all 40 RV32I
instructions: register-register and immediate ALU operations on random
registers (dense back-to-back dependencies), LUI / AUIPC, byte / halfword /
word loads and stores on random lanes over a small data window (D-cache
hits, misses and conflict evictions: addresses 256 bytes apart share an
index), word MMIO accesses to the scratch window, forward branches of all six
kinds, counted backward loops, forward JAL / JALR with random links, FENCE,
and a final ECALL. The program runs in the ISS, which produces the expected
final state and the commit trace; the RTL runs it in a random MMIO timing mode
with +trace, and both the register-write stream and the store stream must
match the ISS exactly, event for event.

Reserved registers: x28 data base (0x100), x29 loop counter, x30 MMIO base
(0x8000_0000), x31 scratch for JALR targets; every other register is random.
JSON per run in tests/results/random/, roll-up in tests/results/random_summary.json.
"""

import argparse
import concurrent.futures as cf
import json
import pathlib
import random
import subprocess
import sys
import time

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import iss  # noqa: E402
import run_tests as rt  # noqa: E402

R_OPS = ["add", "sub", "sll", "slt", "sltu", "xor", "srl", "sra", "or", "and"]
I_OPS = ["addi", "slti", "sltiu", "xori", "ori", "andi"]
SH_OPS = ["slli", "srli", "srai"]
BR_OPS = ["beq", "bne", "blt", "bge", "bltu", "bgeu"]
LOADS = {"lb": 1, "lh": 2, "lw": 4, "lbu": 1, "lhu": 2}
STORES = {"sb": 1, "sh": 2, "sw": 4}
FREE = [r for r in range(1, 28)]  # x1..x27 random
DATA_BASE = 0x100


class Gen:
    def __init__(self, seed, length):
        self.r = random.Random(seed)
        self.n = length
        self.lines = []
        self.label_id = 0

    def reg(self):
        return f"x{self.r.choice(FREE)}"

    def src(self):
        # operands: mostly random registers, sometimes x0
        return "x0" if self.r.random() < 0.05 else self.reg()

    def label(self):
        self.label_id += 1
        return f"L{self.label_id}"

    def imm12(self):
        c = self.r.random()
        if c < 0.3:
            return self.r.randint(-16, 16)
        if c < 0.5:
            return self.r.choice([-2048, -1, 0, 1, 2047, 0x7FF, -0x800])
        return self.r.randint(-2048, 2047)

    def emit(self, s):
        self.lines.append(s)

    def alu(self):
        c = self.r.random()
        if c < 0.4:
            self.emit(f"{self.r.choice(R_OPS)} {self.reg()}, {self.src()}, {self.src()}")
        elif c < 0.7:
            self.emit(f"{self.r.choice(I_OPS)} {self.reg()}, {self.src()}, {self.imm12()}")
        elif c < 0.85:
            self.emit(f"{self.r.choice(SH_OPS)} {self.reg()}, {self.src()}, {self.r.randint(0, 31)}")
        elif c < 0.95:
            self.emit(f"lui {self.reg()}, {self.r.randint(0, 0xFFFFF):#x}")
        else:
            self.emit(f"auipc {self.reg()}, {self.r.randint(0, 0xFFFFF):#x}")

    def mem(self):
        # data window: x28 + [0, 1024), so offsets 0 and 256/512/768 conflict in the D-cache
        c = self.r.random()
        if c < 0.12:
            off = self.r.randrange(0, 64, 4)
            if self.r.random() < 0.5:
                self.emit(f"sw {self.src()}, {off}(x30)")
            else:
                self.emit(f"lw {self.reg()}, {off}(x30)")
            return
        if c < 0.55:
            op = self.r.choice(list(STORES))
            size = STORES[op]
            off = self.r.randrange(0, 1024, size) if self.r.random() < 0.5 else \
                self.r.choice([0, 256, 512, 768]) + self.r.randrange(0, 16, size)
            self.emit(f"{op} {self.src()}, {off}(x28)")
        else:
            op = self.r.choice(list(LOADS))
            size = LOADS[op]
            off = self.r.randrange(0, 1024, size) if self.r.random() < 0.5 else \
                self.r.choice([0, 256, 512, 768]) + self.r.randrange(0, 16, size)
            self.emit(f"{op} {self.reg()}, {off}(x28)")

    def dispatch(self):
        """Inside a loop: one JALR whose target alternates with the loop counter,
        so the BTB holds the other target on every second pass."""
        la, lb, lsel, ljoin = self.label(), self.label(), self.label(), self.label()
        t = self.reg()
        rd = self.reg() if self.r.random() < 0.7 else "x0"
        self.emit(f"addi x31, x0, {la}")
        self.emit(f"andi {t}, x29, 1")
        self.emit(f"beq {t}, x0, {lsel}")
        self.emit(f"addi x31, x0, {lb}")
        self.emit(f"{lsel}:")
        self.emit(f"jalr {rd}, 0(x31)")
        self.emit(f"{la}:")
        self.alu()
        self.emit(f"jal x0, {ljoin}")
        self.emit(f"{lb}:")
        self.alu()
        self.emit(f"{ljoin}:")

    def mmio_burst(self):
        """2-4 consecutive word MMIO accesses (back-to-back once the code is warm)."""
        for _ in range(self.r.randint(2, 4)):
            off = self.r.randrange(0, 64, 4)
            if self.r.random() < 0.5:
                self.emit(f"sw {self.src()}, {off}(x30)")
            else:
                self.emit(f"lw {self.reg()}, {off}(x30)")

    def body(self, k, allow_ctrl=True, in_loop=False):
        """k straight-line-ish items (no backward control flow)."""
        for _ in range(k):
            c = self.r.random()
            if in_loop and c < 0.06:
                self.dispatch()
            elif in_loop and c < 0.12:
                self.mmio_burst()
            elif c < 0.50:
                self.alu()
            elif c < 0.80:
                self.mem()
            elif c < 0.88 and allow_ctrl:
                # forward branch over 1..4 instructions
                lab = self.label()
                self.emit(f"{self.r.choice(BR_OPS)} {self.src()}, {self.src()}, {lab}")
                for _ in range(self.r.randint(1, 4)):
                    self.alu()
                self.emit(f"{lab}:")
            elif c < 0.93 and allow_ctrl:
                lab = self.label()
                rd = self.reg() if self.r.random() < 0.7 else "x0"
                self.emit(f"jal {rd}, {lab}")
                for _ in range(self.r.randint(0, 3)):
                    self.alu()
                self.emit(f"{lab}:")
            elif c < 0.98 and allow_ctrl:
                # forward JALR through a register; half of the time rs1 + imm is odd
                # (label + 1), so the target is only right if bit 0 is cleared
                lab = self.label()
                rd = self.reg() if self.r.random() < 0.7 else "x0"
                self.emit(f"addi x31, x0, {lab}")
                self.emit(f"jalr {rd}, {1 if self.r.random() < 0.5 else 0}(x31)")
                for _ in range(self.r.randint(0, 3)):
                    self.alu()
                self.emit(f"{lab}:")
            else:
                self.emit("fence")

    def program(self):
        self.emit(f"addi x28, x0, {DATA_BASE}")
        self.emit("lui x30, 0x80000")
        # seed some registers with non-trivial values
        for rr in self.r.sample(FREE, 8):
            self.emit(f"lui x{rr}, {self.r.randint(0, 0xFFFFF):#x}")
            self.emit(f"addi x{rr}, x{rr}, {self.imm12()}")
        done = 0
        while done < self.n:
            if self.r.random() < 0.15:
                # counted loop: the body may branch forward but never writes x29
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
        self.emit("ecall")
        return "\n".join(self.lines) + "\n"


def read_trace(path):
    rs, ss = [], []
    for ln in open(path):
        f = ln.split()
        if not f:
            continue
        if f[0] == "R":
            rs.append((int(f[1], 16), int(f[2]), int(f[3], 16)))
        elif f[0] == "S":
            ss.append((int(f[1], 16), int(f[2], 16), int(f[3], 16), int(f[4], 16)))
    return rs, ss


def one(seed, length, vvp, outdir, ram_aw=rt.DEFAULT_RAM_AW):
    g = Gen(seed, length)
    src = g.program()
    name = f"rand_{seed}"
    s_path, hexf, chkf = rt.BUILD / f"{name}.s", rt.BUILD / f"{name}.hex", rt.BUILD / f"{name}.chk"
    s_path.write_text(src)
    r = subprocess.run([sys.executable, str(rt.ROOT / "asm.py"), str(s_path), str(hexf)],
                       capture_output=True, text=True, stdin=subprocess.DEVNULL)
    if r.returncode:
        raise RuntimeError(f"seed {seed}: assembly failed: {r.stdout}{r.stderr}")
    sim = iss.Iss(iss.read_hex(hexf), None, ram_aw).run()
    if sim.halt_cause != 11:
        raise RuntimeError(f"seed {seed}: generator produced a program that halts with cause {sim.halt_cause}")
    checks = [f"0 {i} {sim.x[i]:08x}" for i in range(1, 32)]
    checks += [f"5 {i} {sim.scratch[i]:08x}" for i in range(16)]
    checks += [f"2 0 {sim.branches:08x}", "3 0 0000000b"]
    chkf.write_text("\n".join(checks) + "\n")

    rr = random.Random(seed * 7919)
    mode = rr.choice(list(rt.MMIO_MODES))
    trace = rt.BUILD / f"{name}.rtl.trace"
    d = rt.run_one(vvp, name, hexf, chkf, mode, {**rt.MMIO_MODES[mode], "trace": str(trace)}, seed, outdir, ram_aw)
    rtl_r, rtl_s = read_trace(trace)
    iss_r = [(e[1], e[2], e[3]) for e in sim.trace if e[0] == "R"]
    iss_s = [(e[1], e[2], e[3], e[4]) for e in sim.trace if e[0] == "S"]

    def first_diff(a, b):
        for i, (x, y) in enumerate(zip(a, b)):
            if x != y:
                return i, x, y
        return (min(len(a), len(b)), a[len(b)] if len(a) > len(b) else None,
                b[len(a)] if len(b) > len(a) else None) if len(a) != len(b) else None

    dr, ds = first_diff(rtl_r, iss_r), first_diff(rtl_s, iss_s)
    d["test"] = "random"
    d["config"].pop("trace", None)
    d["counts"].update(trace_reg_events=len(iss_r), trace_store_events=len(iss_s),
                       trace_mismatches=int(dr is not None) + int(ds is not None),
                       iss_instret=sim.instret)
    if d["counts"]["instret"] != sim.instret:
        d["counts"]["trace_mismatches"] += 1
        dr = dr or ("instret", d["counts"]["instret"], sim.instret)
    if dr or ds:
        d["result"] = "FAIL"
        d["first_failure"] = d["first_failure"] or f"trace mismatch: regs {dr}, stores {ds}"
    d["mix"] = {op: sum(1 for ln in src.splitlines() if ln.split() and ln.split()[0] == op)
                for op in sorted(set(R_OPS + I_OPS + SH_OPS + BR_OPS + list(LOADS) + list(STORES) +
                                     ["lui", "auipc", "jal", "jalr", "fence", "ecall"]))}
    (outdir / f"{d['run_id']}.json").write_text(json.dumps(d, indent=1) + "\n")
    return d


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--count", type=int, default=200)
    ap.add_argument("--seed", type=int, default=1000)
    ap.add_argument("--length", type=int, default=250)
    ap.add_argument("--jobs", type=int, default=4)
    ap.add_argument("--ram-aw", type=int, default=rt.DEFAULT_RAM_AW)
    a = ap.parse_args()
    t0 = time.time()
    vvp = rt.compile_tb(a.ram_aw)
    outdir = rt.RESULTS / "random"
    outdir.mkdir(parents=True, exist_ok=True)
    results = []
    with cf.ThreadPoolExecutor(max_workers=a.jobs) as ex:
        for d in ex.map(lambda s: one(s, a.length, vvp, outdir, a.ram_aw), range(a.seed, a.seed + a.count)):
            results.append(d)
            if d["result"] != "PASS":
                print(f"FAIL {d['run_id']}: {d['first_failure']}", flush=True)
    keys = ["instret", "branches", "mispredicts", "target_mispredicts", "mmio_reads", "mmio_writes",
            "mmio_wait_cycles", "mmio_back_to_back", "trace_reg_events", "trace_store_events",
            "trace_mismatches", "mismatches", "assert_failures", "check_failures"]
    totals = {k: sum(d["counts"].get(k) or 0 for d in results) for k in keys}
    totals["cycles"] = sum(d["timing"]["cycles"] or 0 for d in results)
    totals["runs"] = len(results)
    totals["pass"] = sum(d["result"] == "PASS" for d in results)
    totals["fail"] = totals["runs"] - totals["pass"]
    mix = {}
    for d in results:
        for k, v in d["mix"].items():
            mix[k] = mix.get(k, 0) + v
    summary = {"schema": "rtl-regression-summary-v1", "project": "rv32i", "suite": "random",
               "wall_s": round(time.time() - t0, 1), "ram_addr_width": a.ram_aw, "seeds": [a.seed, a.seed + a.count - 1],
               "tools": {"iverilog": rt.tool_version(["iverilog", "-V"]), "python": sys.version.split()[0]},
               "totals": totals, "static_instruction_mix": mix,
               "failed_runs": [{"run_id": d["run_id"], "seed": d["seed"], "failure": d["first_failure"]}
                               for d in results if d["result"] != "PASS"]}
    (rt.RESULTS / "random_summary.json").write_text(json.dumps(summary, indent=1) + "\n")
    missing = [k for k, v in mix.items() if v == 0]
    print(f"random: {totals['pass']}/{totals['runs']} passed, {totals['instret']} instructions, "
          f"{totals['trace_reg_events']} register writes and {totals['trace_store_events']} stores compared, "
          f"{totals['target_mispredicts']} JALR target mispredicts, {totals['mmio_back_to_back']} back-to-back MMIO"
          + (f"; never generated: {missing}" if missing else ""))
    return 0 if totals["fail"] == 0 else 1


if __name__ == "__main__":
    raise SystemExit(main())
