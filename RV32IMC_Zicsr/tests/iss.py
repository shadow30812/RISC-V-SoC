#!/usr/bin/env python3
"""Reference instruction-set simulator for the RV32I core's execution environments.

Written from the RISC-V specifications (unprivileged 20191213: RV32I 2.1, M
2.0, C 2.0, Zicsr 2.0, Zicntr; privileged 20211203: machine mode), not from
the RTL. It models what software can observe on this core.

Common to both environments:

* Harvard memory: instruction RAM (from the program image) and a separate data
  RAM (optionally from a data image), each 2^ram_aw words, indexed by
  address[ram_aw+1:2] (higher address bits alias, as in ram.v).
* MMIO at address bit 31 = 1, word-only, the tb_core.v map: 64 scratch words at
  0x8000_0000, TOHOST 0x8000_1000, CONSOLE 0x8000_1004, CYCLE 0x8000_1008,
  EXT_IRQ 0x8000_1010, the bus-error window 0x8000_2000-0x8000_2FFF and the
  CLINT (msip 0x8001_0000, mtimecmp 0x8001_4000, mtime 0x8001_BFF8).
* The halt loop "jal x0, ." (0x0000006F, or c.j 0 with C) stops the run.

Halt mode (precise=False, the v1.1 core):

* ECALL (cause 11), EBREAK (3), an illegal encoding (2) and a taken control
  transfer to a target with bit 1 set (0) halt; the halting instruction has
  no architectural effect.
* Misaligned halfword / word data accesses are performed at the aligned
  address (memory.v policy) and counted.

Precise mode (precise=True, TRAP_MODE "precise"):

* Machine-mode CSRs as in src/csr.v; the same events are synchronous
  exceptions (mepc, mcause, mtval, mstatus.MPIE / MIE, jump to mtvec), plus
  misaligned loads / stores (4 / 6) and bus errors (load / store access fault
  5 / 7, in the bus-error window). ECALL and the other trapping instructions
  do not retire.
* Values the ISS cannot know (mcycle, time, mhpmcounters and mip reads;
  MMIO reads of CYCLE, mtime and EXT_IRQ) are taken, in order, from the
  RTL's "N" trace events (nondet=); interrupts are taken where the RTL took
  them, given as "X" events with mcause bit 31 set (rtl_traps=): the ISS takes
  each one when it has retired the recorded number of instructions, and
  checks the PC.

Usage as a library: Iss(imem_words, dmem_words, ...).run() -> self; then .x,
.dmem, .scratch, .tohost, .halt_cause, .branches, .instret and .trace
(commit events: ("R", pc, rd, value), ("S", pc, addr, data, be),
("X", pc, mcause, mtval, instret)).

Command line:
    python3 tests/iss.py prog.hex [--dhex data.hex] [--exp prog.exp] [--trace out.txt] [--precise] [--m] [--c]
"""

import argparse
import sys

MASK = 0xFFFFFFFF
HALT_LOOP = 0x0000006F
C_HALT_LOOP = 0xA001

# CSRs whose value depends on time (taken from the RTL trace)
NONDET_CSRS = set(range(0xB00, 0xB20)) | set(range(0xB80, 0xBA0)) | {0xC00, 0xC01, 0xC02, 0xC80, 0xC81, 0xC82, 0x344}
NONDET_CSRS -= {0xB02, 0xB82, 0xC02, 0xC82}  # minstret is deterministic
NONDET_MMIO = {0x80001008, 0x80001010, 0x8001BFF8, 0x8001BFFC}


def sext(v, bits):
    v &= (1 << bits) - 1
    return v - (1 << bits) if v >> (bits - 1) else v


def csr_exists(a):
    if a in (0x300, 0x301, 0x304, 0x305, 0x310, 0x320, 0x340, 0x341, 0x342, 0x343, 0x344,
             0xC00, 0xC01, 0xC02, 0xC80, 0xC81, 0xC82, 0xF11, 0xF12, 0xF13, 0xF14, 0xF15):
        return True
    if 0x323 <= a <= 0x33F:
        return True
    if 0xB00 <= a <= 0xB1F or 0xB80 <= a <= 0xB9F:
        return (a & 0x1F) != 1
    return False


class Halt(Exception):
    pass


class Trap(Exception):
    def __init__(self, cause, tval):
        super().__init__(cause)
        self.cause, self.tval = cause, tval & MASK


def expand_c(h):
    """16-bit compressed instruction -> (32-bit equivalent or None if illegal)."""
    op, f3 = h & 3, (h >> 13) & 7
    rd, rs2 = (h >> 7) & 31, (h >> 2) & 31
    rdp, rs2p = 8 + ((h >> 2) & 7), 8 + ((h >> 7) & 7)  # rd' (bits 4:2), rs1' (bits 9:7)

    def i_type(imm, rs1, f3_, rd_, opc):
        return ((imm & 0xFFF) << 20) | (rs1 << 15) | (f3_ << 12) | (rd_ << 7) | opc

    def s_type(imm, rs2_, rs1, f3_, opc):
        return (((imm >> 5) & 0x7F) << 25) | (rs2_ << 20) | (rs1 << 15) | (f3_ << 12) | ((imm & 31) << 7) | opc

    def b_type(imm, rs2_, rs1, f3_):
        imm &= 0x1FFF
        return ((((imm >> 12) & 1) << 31) | (((imm >> 5) & 0x3F) << 25) | (rs2_ << 20) | (rs1 << 15) |
                (f3_ << 12) | (((imm >> 1) & 0xF) << 8) | (((imm >> 11) & 1) << 7) | 0x63)

    def j_type(imm, rd_):
        imm &= 0x1FFFFF
        return ((((imm >> 20) & 1) << 31) | (((imm >> 1) & 0x3FF) << 21) | (((imm >> 11) & 1) << 20) |
                (((imm >> 12) & 0xFF) << 12) | (rd_ << 7) | 0x6F)

    def r_type(f7, rs2_, rs1, f3_, rd_):
        return (f7 << 25) | (rs2_ << 20) | (rs1 << 15) | (f3_ << 12) | (rd_ << 7) | 0x33

    b = lambda hi, lo: (h >> lo) & ((1 << (hi - lo + 1)) - 1)  # noqa: E731
    if h == 0:
        return None  # defined illegal
    if op == 0:
        if f3 == 0:  # C.ADDI4SPN
            imm = (b(10, 7) << 6) | (b(12, 11) << 4) | (b(5, 5) << 3) | (b(6, 6) << 2)
            if imm == 0:
                return None
            return i_type(imm, 2, 0, rdp, 0x13)
        if f3 == 2:  # C.LW
            imm = (b(5, 5) << 6) | (b(12, 10) << 3) | (b(6, 6) << 2)
            return i_type(imm, rs2p, 2, rdp, 0x03)
        if f3 == 6:  # C.SW
            imm = (b(5, 5) << 6) | (b(12, 10) << 3) | (b(6, 6) << 2)
            return s_type(imm, rdp, rs2p, 2, 0x23)
        return None
    if op == 1:
        imm6 = sext((b(12, 12) << 5) | b(6, 2), 6)
        if f3 == 0:  # C.NOP / C.ADDI (HINTs with imm 0 or rd 0 are legal)
            return i_type(imm6, rd, 0, rd, 0x13)
        if f3 == 1:  # C.JAL (RV32)
            imm = sext((b(12, 12) << 11) | (b(8, 8) << 10) | (b(10, 9) << 8) | (b(6, 6) << 7) | (b(7, 7) << 6) |
                       (b(2, 2) << 5) | (b(11, 11) << 4) | (b(5, 3) << 1), 12)
            return j_type(imm, 1)
        if f3 == 2:  # C.LI
            return i_type(imm6, 0, 0, rd, 0x13)
        if f3 == 3:
            if rd == 2:  # C.ADDI16SP
                imm = sext((b(12, 12) << 9) | (b(4, 3) << 7) | (b(5, 5) << 6) | (b(2, 2) << 5) | (b(6, 6) << 4), 10)
                if imm == 0:
                    return None
                return i_type(imm, 2, 0, 2, 0x13)
            if imm6 == 0:
                return None  # reserved
            return ((imm6 & 0xFFFFF) << 12) | (rd << 7) | 0x37  # C.LUI (rd 0: HINT)
        if f3 == 4:
            f2 = b(11, 10)
            sh = (b(12, 12) << 5) | b(6, 2)
            if f2 == 0:  # C.SRLI
                if b(12, 12):
                    return None  # RV32: shamt[5] must be 0 (reserved, NSE)
                return i_type(sh, rs2p, 5, rs2p, 0x13)
            if f2 == 1:  # C.SRAI
                if b(12, 12):
                    return None
                return i_type(0x400 | sh, rs2p, 5, rs2p, 0x13)
            if f2 == 2:  # C.ANDI
                return i_type(imm6, rs2p, 7, rs2p, 0x13)
            if b(12, 12):
                return None  # C.SUBW / C.ADDW: RV64 only
            f = b(6, 5)
            return r_type(0x20 if f == 0 else 0, rdp, rs2p, {0: 0, 1: 4, 2: 6, 3: 7}[f], rs2p)
        if f3 == 5:  # C.J
            imm = sext((b(12, 12) << 11) | (b(8, 8) << 10) | (b(10, 9) << 8) | (b(6, 6) << 7) | (b(7, 7) << 6) |
                       (b(2, 2) << 5) | (b(11, 11) << 4) | (b(5, 3) << 1), 12)
            return j_type(imm, 0)
        if f3 in (6, 7):  # C.BEQZ / C.BNEZ
            imm = sext((b(12, 12) << 8) | (b(6, 5) << 6) | (b(2, 2) << 5) | (b(11, 10) << 3) | (b(4, 3) << 1), 9)
            return b_type(imm, 0, rs2p, 0 if f3 == 6 else 1)
        return None
    if op == 2:
        if f3 == 0:  # C.SLLI
            if b(12, 12):
                return None
            return i_type(b(6, 2), rd, 1, rd, 0x13)
        if f3 == 2:  # C.LWSP
            if rd == 0:
                return None
            imm = (b(3, 2) << 6) | (b(12, 12) << 5) | (b(6, 4) << 2)
            return i_type(imm, 2, 2, rd, 0x03)
        if f3 == 4:
            if not b(12, 12):
                if rs2 == 0:  # C.JR
                    if rd == 0:
                        return None
                    return i_type(0, rd, 0, 0, 0x67)
                return r_type(0, rs2, 0, 0, rd)  # C.MV (rd 0: HINT)
            if rs2 == 0:
                if rd == 0:
                    return 0x00100073  # C.EBREAK
                return i_type(0, rd, 0, 1, 0x67)  # C.JALR
            return r_type(0, rs2, rd, 0, rd)  # C.ADD
        if f3 == 6:  # C.SWSP
            imm = (b(8, 7) << 6) | (b(12, 9) << 2)
            return s_type(imm, rs2, 2, 2, 0x23)
        return None
    return None


class Iss:
    def __init__(self, imem, dmem=None, ram_aw=10, max_steps=1_000_000, precise=False, en_m=False, en_c=False,
                 nondet=None, rtl_traps=None):
        self.depth = 1 << ram_aw
        self.ram_aw = ram_aw
        self.imem = (list(imem) + [0] * self.depth)[: self.depth]
        self.dmem = (list(dmem or []) + [0] * self.depth)[: self.depth]
        self.x = [0] * 32
        self.pc = 0
        self.scratch = [0] * 64
        self.tohost = None
        self.console = []
        self.halt_cause = None  # None: stopped by the halt loop (or not stopped)
        self.halted = False
        self.branches = 0  # branch / JAL / JALR executions (each resolves once in the core)
        self.instret = 0
        self.misaligned = 0
        self.max_steps = max_steps
        self.trace = []
        self.precise, self.en_m, self.en_c = precise, en_m, en_c
        # machine-mode state (precise mode)
        self.mie_bit = self.mpie = 0
        self.mie_reg = 0
        self.mtvec = self.mscratch = self.mepc = self.mtval = 0
        self.mcause = 0
        self.mcountinhibit = 0
        self.minstret = 0
        self.ext_irq = self.msip = 0
        self.mtimecmp = 0xFFFFFFFFFFFFFFFF
        self.nondet = list(nondet or [])
        self.nd_i = 0
        # RTL trap entries (pc, mcause, mtval, instret); the interrupts among them
        self.irqs = [t for t in (rtl_traps or []) if t[1] >> 31]
        self.irq_i = 0
        self.traps = 0
        self.interrupts = 0

    # -------------------------------------------------------------- memory
    def widx(self, addr):
        return (addr >> 2) & (self.depth - 1)

    def fetch16(self, addr):
        w = self.imem[self.widx(addr)]
        return (w >> 16) & 0xFFFF if addr & 2 else w & 0xFFFF

    def take_nondet(self, pc, what):
        if self.nd_i >= len(self.nondet):
            raise RuntimeError(f"pc {pc:#x}: {what} needs an RTL value, none left")
        npc, v = self.nondet[self.nd_i]
        if npc != pc:
            raise RuntimeError(f"pc {pc:#x}: {what}: next RTL value is for pc {npc:#x}")
        self.nd_i += 1
        return v

    def check_misaligned(self, addr, size, store):
        if (size == 1 and addr & 1) or (size == 2 and addr & 3):
            if self.precise:
                raise Trap(6 if store else 4, addr)
            self.misaligned += 1

    def load(self, pc, addr, f3):
        size = f3 & 3
        self.check_misaligned(addr, size, False)
        if addr >> 31:
            if self.precise and (addr >> 12) == 0x80002:
                raise Trap(5, addr)
            word = self.mmio_read(pc, addr & ~3)
        else:
            word = self.dmem[self.widx(addr)]
        lane = addr & 3
        if size == 0:
            v = (word >> (8 * lane)) & 0xFF
            return v if f3 & 4 else sext(v, 8) & MASK
        if size == 1:
            v = (word >> (16 * (lane >> 1))) & 0xFFFF
            return v if f3 & 4 else sext(v, 16) & MASK
        return word

    def store(self, pc, addr, f3, data):
        size = f3 & 3
        self.check_misaligned(addr, size, True)
        lane = addr & 3
        if size == 0:
            be, d = 1 << lane, (data & 0xFF) * 0x01010101
        elif size == 1:
            be, d = (0xC if lane & 2 else 0x3), (data & 0xFFFF) * 0x00010001
        else:
            be, d = 0xF, data
        if addr >> 31:
            if self.precise and (addr >> 12) == 0x80002:
                raise Trap(7, addr)
            self.mmio_write(addr & ~3, data)  # MMIO is word-only: raw rs2
            self.trace.append(("S", pc, addr & MASK, data & MASK, 0xF))
            return
        i = self.widx(addr)
        old = self.dmem[i]
        new = 0
        for b in range(4):
            src = d if be >> b & 1 else old
            new |= src & (0xFF << (8 * b))
        self.dmem[i] = new
        self.trace.append(("S", pc, addr & MASK, d & MASK, be))

    def mmio_read(self, pc, addr):
        if addr in NONDET_MMIO and self.precise:
            return self.take_nondet(pc, f"MMIO read {addr:#x}")
        if addr >> 8 == 0x800000:
            return self.scratch[(addr >> 2) & 63]
        if addr == 0x80001000:
            return self.tohost or 0
        if addr == 0x80010000:
            return self.msip
        if addr == 0x80014000:
            return self.mtimecmp & MASK
        if addr == 0x80014004:
            return self.mtimecmp >> 32
        return 0

    def mmio_write(self, addr, data):
        if addr >> 8 == 0x800000:
            self.scratch[(addr >> 2) & 63] = data & MASK
        elif addr == 0x80001000:
            self.tohost = data & MASK
        elif addr == 0x80001004:
            self.console.append(chr(data & 0xFF))
        elif addr == 0x80001010:
            self.ext_irq = data & 1
        elif addr == 0x80010000:
            self.msip = data & 1
        elif addr == 0x80014000:
            self.mtimecmp = (self.mtimecmp & ~MASK) | (data & MASK)
        elif addr == 0x80014004:
            self.mtimecmp = (self.mtimecmp & MASK) | ((data & MASK) << 32)

    # -------------------------------------------------------------- CSRs
    def mstatus(self):
        return (3 << 11) | (self.mpie << 7) | (self.mie_bit << 3)

    def misa(self):
        return 0x40000100 | (0x1000 if self.en_m else 0) | (0x4 if self.en_c else 0)

    def csr_read(self, pc, a):
        if a in NONDET_CSRS:
            return self.take_nondet(pc, f"CSR {a:#x}")
        return {
            0x300: self.mstatus(), 0x301: self.misa(), 0x304: self.mie_reg,
            0x305: self.mtvec & ~2, 0x320: self.mcountinhibit, 0x340: self.mscratch,
            0x341: self.mepc & ~(1 if self.en_c else 3), 0x342: self.mcause, 0x343: self.mtval,
            0xB02: self.minstret & MASK, 0xC02: self.minstret & MASK,
            0xB82: self.minstret >> 32, 0xC82: self.minstret >> 32,
        }.get(a, 0)

    def csr_write(self, a, v):
        v &= MASK
        if a == 0x300:
            self.mie_bit, self.mpie = (v >> 3) & 1, (v >> 7) & 1
        elif a == 0x304:
            self.mie_reg = v & 0x888
        elif a == 0x305:
            self.mtvec = v & ~2
        elif a == 0x320:
            self.mcountinhibit = v & 0xFFD
        elif a == 0x340:
            self.mscratch = v
        elif a == 0x341:
            self.mepc = v & ~1
        elif a == 0x342:
            self.mcause = v & 0x8000000F
        elif a == 0x343:
            self.mtval = v
        elif a == 0xB02:
            self.minstret = (self.minstret & ~MASK) | v
            return True
        elif a == 0xB82:
            self.minstret = (self.minstret & MASK) | (v << 32)
            return True
        return False

    # ------------------------------------------------------------ execute
    def wreg(self, pc, rd, v):
        if rd:
            self.x[rd] = v & MASK
            self.trace.append(("R", pc, rd, v & MASK))

    def halt(self, cause, tval=0):
        if self.precise:
            raise Trap(cause, tval)
        self.halt_cause = cause
        self.halted = True
        raise Halt

    def take_trap(self, pc, cause, tval, intr=False):
        mcause = (0x80000000 if intr else 0) | cause
        self.trace.append(("X", pc, mcause, tval & MASK, self.instret))
        self.traps += 1
        self.interrupts += intr
        self.mepc = pc
        self.mcause = mcause
        self.mtval = tval & MASK
        self.mpie, self.mie_bit = self.mie_bit, 0
        base = self.mtvec & ~3
        self.pc = base + 4 * cause if (intr and self.mtvec & 1) else base

    def step(self):
        pc = self.pc
        # an interrupt the RTL took before this instruction
        if self.irq_i < len(self.irqs) and self.irqs[self.irq_i][3] == self.instret:
            ipc, mcause = self.irqs[self.irq_i][0], self.irqs[self.irq_i][1]
            if ipc != pc:
                raise RuntimeError(f"RTL took interrupt {mcause:#x} at pc {ipc:#x}, ISS is at pc {pc:#x}")
            self.irq_i += 1
            self.take_trap(pc, mcause & 0xF, 0, intr=True)
            return
        try:
            self.execute(pc)
        except Trap as t:
            self.take_trap(pc, t.cause, t.tval)

    def execute(self, pc):
        lo = self.fetch16(pc)
        if self.en_c and lo & 3 != 3:
            if lo == C_HALT_LOOP:
                raise Halt
            inst, ilen = expand_c(lo), 2
            if inst is None:
                self.halt(2, lo)
        else:
            inst, ilen = lo | (self.fetch16(pc + 2) << 16), 4
        if inst == HALT_LOOP:
            raise Halt
        op, rd, f3 = inst & 0x7F, (inst >> 7) & 31, (inst >> 12) & 7
        rs1, rs2, f7 = (inst >> 15) & 31, (inst >> 20) & 31, inst >> 25
        a, b = self.x[rs1], self.x[rs2]
        imm_i = sext(inst >> 20, 12)
        imm_s = sext(((inst >> 25) << 5) | ((inst >> 7) & 31), 12)
        imm_b = sext((((inst >> 31) & 1) << 12) | (((inst >> 7) & 1) << 11) |
                     (((inst >> 25) & 0x3F) << 5) | (((inst >> 8) & 0xF) << 1), 13)
        imm_u = inst & 0xFFFFF000
        imm_j = sext((((inst >> 31) & 1) << 20) | (((inst >> 12) & 0xFF) << 12) |
                     (((inst >> 20) & 1) << 11) | (((inst >> 21) & 0x3FF) << 1), 21)
        nxt = (pc + ilen) & MASK
        bad = inst if ilen == 4 else lo
        no_minstret_inc = False

        def jump(target):
            target &= MASK
            if target & 2 and not self.en_c:
                self.halt(0, target)
            return target

        if op == 0b0110111:  # LUI
            self.wreg(pc, rd, imm_u)
        elif op == 0b0010111:  # AUIPC
            self.wreg(pc, rd, pc + imm_u)
        elif op == 0b1101111:  # JAL
            self.branches += 1
            t = jump(pc + imm_j)
            self.wreg(pc, rd, nxt)
            nxt = t
        elif op == 0b1100111:  # JALR
            if f3:
                self.halt(2, bad)
            self.branches += 1
            t = jump((a + imm_i) & ~1)
            self.wreg(pc, rd, nxt)
            nxt = t
        elif op == 0b1100011:  # branches
            sa, sb = sext(a, 32), sext(b, 32)
            conds = {0: a == b, 1: a != b, 4: sa < sb, 5: sa >= sb, 6: a < b, 7: a >= b}
            if f3 not in conds:
                self.halt(2, bad)
            self.branches += 1
            if conds[f3]:
                nxt = jump(pc + imm_b)
        elif op == 0b0000011:  # loads
            if f3 in (3, 6, 7):
                self.halt(2, bad)
            self.wreg(pc, rd, self.load(pc, (a + imm_i) & MASK, f3))
        elif op == 0b0100011:  # stores
            if f3 > 2:
                self.halt(2, bad)
            self.store(pc, (a + imm_s) & MASK, f3, b)
        elif op == 0b0110011 and f7 == 1 and self.en_m:  # M extension
            sa, sb = sext(a, 32), sext(b, 32)
            if f3 == 0:
                v = a * b
            elif f3 == 1:
                v = (sa * sb) >> 32
            elif f3 == 2:
                v = (sa * b) >> 32
            elif f3 == 3:
                v = (a * b) >> 32
            elif f3 == 4:  # DIV: rounds toward zero; x / 0 = -1; -2^31 / -1 = -2^31
                if b == 0:
                    v = -1
                elif sa == -2**31 and sb == -1:
                    v = sa
                else:
                    q = abs(sa) // abs(sb)
                    v = q if (sa < 0) == (sb < 0) else -q
            elif f3 == 5:  # DIVU
                v = MASK if b == 0 else a // b
            elif f3 == 6:  # REM
                if b == 0:
                    v = sa
                elif sa == -2**31 and sb == -1:
                    v = 0
                else:
                    r = abs(sa) % abs(sb)
                    v = -r if sa < 0 else r
            else:  # REMU
                v = a if b == 0 else a % b
            self.wreg(pc, rd, v)
        elif op in (0b0010011, 0b0110011):  # OP-IMM, OP
            is_imm = op == 0b0010011
            if is_imm:
                if f3 == 1 and f7 != 0:
                    self.halt(2, bad)
                if f3 == 5 and f7 not in (0, 0x20):
                    self.halt(2, bad)
                y = imm_i & MASK
            else:
                if not (f7 == 0 or (f7 == 0x20 and f3 in (0, 5))):
                    self.halt(2, bad)
                y = b
            sh = y & 31
            alt = f7 == 0x20
            if f3 == 0:
                v = a - y if (alt and not is_imm) else a + y
            elif f3 == 1:
                v = a << sh
            elif f3 == 2:
                v = int(sext(a, 32) < sext(y, 32))
            elif f3 == 3:
                v = int(a < y)
            elif f3 == 4:
                v = a ^ y
            elif f3 == 5:
                v = (sext(a, 32) >> sh) if alt else (a >> sh)
            elif f3 == 6:
                v = a | y
            else:
                v = a & y
            self.wreg(pc, rd, v)
        elif op == 0b0001111:  # FENCE (no-op); FENCE.I is Zifencei
            if f3 != 0:
                self.halt(2, bad)
        elif op == 0b1110011:
            if inst == 0x00000073:
                self.halt(11, 0)
            if inst == 0x00100073:
                self.halt(3, pc)
            if not self.precise:
                self.halt(2, bad)
            if inst == 0x30200073:  # MRET
                self.mie_bit, self.mpie = self.mpie, 1
                nxt = self.mepc & ~(1 if self.en_c else 3)
            elif inst == 0x10500073:  # WFI: a no-op here (the RTL waits for an interrupt)
                pass
            elif f3 in (1, 2, 3, 5, 6, 7):
                csr = inst >> 20
                src = rs1 if f3 & 4 else a  # zimm or rs1 value
                writes = (f3 & 3) == 1 or rs1 != 0
                if not csr_exists(csr) or ((csr >> 10) == 3 and writes):
                    self.halt(2, bad)
                old = self.csr_read(pc, csr)
                if writes:
                    new = src if (f3 & 3) == 1 else (old | src) if (f3 & 3) == 2 else (old & ~src)
                    no_minstret_inc = self.csr_write(csr, new)
                self.wreg(pc, rd, old)
            else:
                self.halt(2, bad)
        else:
            self.halt(2, bad)
        self.instret += 1
        if not no_minstret_inc and not (self.mcountinhibit >> 2) & 1:
            self.minstret = (self.minstret + 1) & 0xFFFFFFFFFFFFFFFF
        self.pc = nxt

    def run(self):
        try:
            for _ in range(self.max_steps):
                self.step()
            raise RuntimeError(f"no halt after {self.max_steps} instructions (pc {self.pc:#x})")
        except Halt:
            pass
        return self


def read_hex(path):
    return [int(ln.split()[0], 16) for ln in open(path) if ln.strip() and not ln.startswith("@")]


def check_exp(sim, exp_path):
    errs = []
    for n, line in enumerate(open(exp_path), 1):
        f = line.split("#")[0].split()
        if not f:
            continue
        k = f[0]
        if k in ("MODES", "TOP", "CONFIG", "IRQ"):
            continue
        if k[0] in "xX":
            got, want, what = sim.x[int(k[1:])], int(f[1], 0) & MASK, k
        elif k == "M":
            got, want, what = sim.dmem[sim.widx(int(f[1], 0))], int(f[2], 0) & MASK, f"M[{f[1]}]"
        elif k == "B":
            got, want, what = sim.branches, int(f[1], 0), "branches"
        elif k == "H":
            got, want, what = sim.halt_cause, int(f[1], 0), "halt cause"
        elif k == "T":
            got, want, what = sim.tohost, int(f[1], 0) & MASK, "tohost"
        elif k == "IO":
            got, want, what = sim.scratch[int(f[1], 0) // 4], int(f[2], 0) & MASK, f"IO[{f[1]}]"
        elif k == "TRAPS":
            got, want, what = sim.traps, int(f[1], 0), "traps"
        elif k == "IRQS":
            got, want, what = sim.interrupts, int(f[1], 0), "interrupts"
        else:
            errs.append(f"{exp_path}:{n}: bad line")
            continue
        if got != want:
            errs.append(f"{what}: expected {want:#x}, ISS has {got if got is None else hex(got)}")
    return errs


def write_trace(sim, path):
    with open(path, "w") as f:
        for e in sim.trace:
            if e[0] == "R":
                f.write(f"R {e[1]:08x} {e[2]} {e[3]:08x}\n")
            elif e[0] == "S":
                f.write(f"S {e[1]:08x} {e[2]:08x} {e[3]:08x} {e[4]:x}\n")
            else:
                f.write(f"X {e[1]:08x} {e[2]:08x} {e[3]:08x} {e[4]}\n")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("hex")
    ap.add_argument("--dhex")
    ap.add_argument("--exp")
    ap.add_argument("--trace")
    ap.add_argument("--ram-aw", type=int, default=10)
    ap.add_argument("--precise", action="store_true")
    ap.add_argument("--m", action="store_true")
    ap.add_argument("--c", action="store_true")
    a = ap.parse_args()
    sim = Iss(read_hex(a.hex), read_hex(a.dhex) if a.dhex else None, a.ram_aw, precise=a.precise,
              en_m=a.m, en_c=a.c).run()
    print(f"halt cause {sim.halt_cause}, pc {sim.pc:#010x}, instret {sim.instret}, branches {sim.branches}, "
          f"tohost {sim.tohost}, misaligned {sim.misaligned}, traps {sim.traps}")
    if a.trace:
        write_trace(sim, a.trace)
    if a.exp:
        errs = check_exp(sim, a.exp)
        for e in errs:
            print("MISMATCH", e)
        return 1 if errs else 0
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
