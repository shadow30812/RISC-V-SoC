"""RISC-V assembler for directed tests and the GNU-listing cross-check.

    python3 asm.py <input.s> <output.hex>

Instructions: the 40 RV32I base instructions, the M extension (mul, mulh,
mulhsu, mulhu, div, divu, rem, remu), Zicsr (csrrw, csrrs, csrrc, csrrwi,
csrrsi, csrrci), mret, wfi, unimp, and the 27 RV32C compressed instructions
(written explicitly as c.* mnemonics; nothing is compressed automatically,
so the layout of a program is exactly what its source says).

Syntax (one instruction per line, `//` or `#` starts a comment):
    label:                      a label on its own line, or before an instruction
    add  x1, x2, x3             registers are x0..x31 (ABI names also accepted)
    addi x1, x2, -5             immediates: decimal, 0x hex, or a label (absolute address)
    lw   x1, 8(x2)              loads / stores / jalr: imm(rs1)
    jalr x1, 0(x5)              also "jalr x1, x5, 0"
    beq  x1, x2, label          branch / jal targets: a label or an absolute address
    lui  x1, 0x12345            U-type: the 20-bit upper immediate
    csrrw x1, mscratch, x2      CSR: a name (CSRS below) or a number
    csrrsi x0, mstatus, 8       CSR immediate forms: a 5-bit zimm
    fence / ecall / ebreak / mret / wfi / unimp
    c.addi x8, -3               compressed forms take the operands GNU objdump
    c.lw x8, 4(x9)              prints with -M no-aliases (rd' / rs1' / rs2' are x8..x15)
    .word 0xDEADBEEF            raw 32-bit word (e.g. an illegal encoding)
    .half 0x0001                raw 16-bit halfword

Every immediate is range-checked; an out-of-range value is an error, never
silently truncated. Output: one 8-digit hex word per line for $readmemh;
halfwords are packed little-endian (the first one in bits 15:0), and an odd
final halfword is padded with 0x0000.
"""

import sys

R, I, SHIFT, LOAD, STORE, BRANCH, JAL, JALR, U, FENCE, SYS, CSR, CSRI, WORD = range(14)

# mnemonic: (format, opcode, funct3, funct7)
OPCODES = {
    "lui":   (U, 0b0110111, None, None),
    "auipc": (U, 0b0010111, None, None),
    "jal":   (JAL, 0b1101111, None, None),
    "jalr":  (JALR, 0b1100111, 0b000, None),
    "beq":   (BRANCH, 0b1100011, 0b000, None),
    "bne":   (BRANCH, 0b1100011, 0b001, None),
    "blt":   (BRANCH, 0b1100011, 0b100, None),
    "bge":   (BRANCH, 0b1100011, 0b101, None),
    "bltu":  (BRANCH, 0b1100011, 0b110, None),
    "bgeu":  (BRANCH, 0b1100011, 0b111, None),
    "lb":    (LOAD, 0b0000011, 0b000, None),
    "lh":    (LOAD, 0b0000011, 0b001, None),
    "lw":    (LOAD, 0b0000011, 0b010, None),
    "lbu":   (LOAD, 0b0000011, 0b100, None),
    "lhu":   (LOAD, 0b0000011, 0b101, None),
    "sb":    (STORE, 0b0100011, 0b000, None),
    "sh":    (STORE, 0b0100011, 0b001, None),
    "sw":    (STORE, 0b0100011, 0b010, None),
    "addi":  (I, 0b0010011, 0b000, None),
    "slti":  (I, 0b0010011, 0b010, None),
    "sltiu": (I, 0b0010011, 0b011, None),
    "xori":  (I, 0b0010011, 0b100, None),
    "ori":   (I, 0b0010011, 0b110, None),
    "andi":  (I, 0b0010011, 0b111, None),
    "slli":  (SHIFT, 0b0010011, 0b001, 0b0000000),
    "srli":  (SHIFT, 0b0010011, 0b101, 0b0000000),
    "srai":  (SHIFT, 0b0010011, 0b101, 0b0100000),
    "add":   (R, 0b0110011, 0b000, 0b0000000),
    "sub":   (R, 0b0110011, 0b000, 0b0100000),
    "sll":   (R, 0b0110011, 0b001, 0b0000000),
    "slt":   (R, 0b0110011, 0b010, 0b0000000),
    "sltu":  (R, 0b0110011, 0b011, 0b0000000),
    "xor":   (R, 0b0110011, 0b100, 0b0000000),
    "srl":   (R, 0b0110011, 0b101, 0b0000000),
    "sra":   (R, 0b0110011, 0b101, 0b0100000),
    "or":    (R, 0b0110011, 0b110, 0b0000000),
    "and":   (R, 0b0110011, 0b111, 0b0000000),
    "fence": (FENCE, 0b0001111, 0b000, None),
    "ecall": (SYS, 0b1110011, 0b000, 0x000),
    "ebreak": (SYS, 0b1110011, 0b000, 0x001),
    # M extension
    "mul":    (R, 0b0110011, 0b000, 0b0000001),
    "mulh":   (R, 0b0110011, 0b001, 0b0000001),
    "mulhsu": (R, 0b0110011, 0b010, 0b0000001),
    "mulhu":  (R, 0b0110011, 0b011, 0b0000001),
    "div":    (R, 0b0110011, 0b100, 0b0000001),
    "divu":   (R, 0b0110011, 0b101, 0b0000001),
    "rem":    (R, 0b0110011, 0b110, 0b0000001),
    "remu":   (R, 0b0110011, 0b111, 0b0000001),
    # Zicsr and machine-mode instructions
    "csrrw":  (CSR, 0b1110011, 0b001, None),
    "csrrs":  (CSR, 0b1110011, 0b010, None),
    "csrrc":  (CSR, 0b1110011, 0b011, None),
    "csrrwi": (CSRI, 0b1110011, 0b101, None),
    "csrrsi": (CSRI, 0b1110011, 0b110, None),
    "csrrci": (CSRI, 0b1110011, 0b111, None),
    "mret":   (WORD, 0x30200073, None, None),
    "wfi":    (WORD, 0x10500073, None, None),
    "unimp":  (WORD, 0xC0001073, None, None),  # csrrw x0, cycle, x0 (a write to a read-only CSR)
}

# Compressed mnemonics (16-bit), encoded by encode_c
C_MNEMONICS = {
    "c.addi4spn", "c.lw", "c.sw", "c.nop", "c.addi", "c.jal", "c.li", "c.addi16sp", "c.lui", "c.srli", "c.srai",
    "c.andi", "c.sub", "c.xor", "c.or", "c.and", "c.j", "c.beqz", "c.bnez", "c.slli", "c.lwsp", "c.jr", "c.mv",
    "c.ebreak", "c.jalr", "c.add", "c.swsp", "c.unimp",
}

ABI = ["zero", "ra", "sp", "gp", "tp", "t0", "t1", "t2", "s0", "s1"] + \
      [f"a{i}" for i in range(8)] + [f"s{i}" for i in range(2, 12)] + [f"t{i}" for i in range(3, 7)]
REGS = {f"x{i}": i for i in range(32)}
REGS.update({name: i for i, name in enumerate(ABI)})
REGS["fp"] = 8

# CSR names (privileged spec 20211203 and Zicntr / Zihpm), so that listings
# naming any standard CSR (including ones this core does not implement)
# reassemble
CSRS = {
    "fflags": 0x001, "frm": 0x002, "fcsr": 0x003, "seed": 0x015,
    "cycle": 0xC00, "time": 0xC01, "instret": 0xC02, "cycleh": 0xC80, "timeh": 0xC81, "instreth": 0xC82,
    "sstatus": 0x100, "sie": 0x104, "stvec": 0x105, "scounteren": 0x106, "senvcfg": 0x10A,
    "sscratch": 0x140, "sepc": 0x141, "scause": 0x142, "stval": 0x143, "sip": 0x144, "satp": 0x180,
    "mstatus": 0x300, "misa": 0x301, "medeleg": 0x302, "mideleg": 0x303, "mie": 0x304, "mtvec": 0x305,
    "mcounteren": 0x306, "menvcfg": 0x30A, "mstatush": 0x310, "menvcfgh": 0x31A, "mcountinhibit": 0x320,
    "mscratch": 0x340, "mepc": 0x341, "mcause": 0x342, "mtval": 0x343, "mip": 0x344, "mtinst": 0x34A,
    "mtval2": 0x34B, "mseccfg": 0x747, "mseccfgh": 0x757,
    "tselect": 0x7A0, "tdata1": 0x7A1, "tdata2": 0x7A2, "tdata3": 0x7A3, "tinfo": 0x7A4, "tcontrol": 0x7A5,
    "mcontext": 0x7A8, "dcsr": 0x7B0, "dpc": 0x7B1, "dscratch0": 0x7B2, "dscratch1": 0x7B3,
    "mcycle": 0xB00, "minstret": 0xB02, "mcycleh": 0xB80, "minstreth": 0xB82,
    "mvendorid": 0xF11, "marchid": 0xF12, "mimpid": 0xF13, "mhartid": 0xF14, "mconfigptr": 0xF15,
}
for _n in range(3, 32):
    CSRS[f"hpmcounter{_n}"] = 0xC00 + _n
    CSRS[f"hpmcounter{_n}h"] = 0xC80 + _n
    CSRS[f"mhpmcounter{_n}"] = 0xB00 + _n
    CSRS[f"mhpmcounter{_n}h"] = 0xB80 + _n
    CSRS[f"mhpmevent{_n}"] = 0x320 + _n
for _n in range(16):
    CSRS[f"pmpcfg{_n}"] = 0x3A0 + _n
for _n in range(64):
    CSRS[f"pmpaddr{_n}"] = 0x3B0 + _n


class AsmError(Exception):
    pass


def reg(tok):
    t = tok.lower()
    if t not in REGS:
        raise AsmError(f"bad register '{tok}'")
    return REGS[t]


def creg(tok):
    """compressed 3-bit register field: x8..x15 only"""
    r = reg(tok)
    if not 8 <= r <= 15:
        raise AsmError(f"register '{tok}' is not one of x8..x15 (compressed rd' / rs1' / rs2')")
    return r - 8


def value(tok, labels):
    if tok in labels:
        return labels[tok]
    try:
        return int(tok, 0)
    except ValueError:
        raise AsmError(f"bad immediate or unknown label '{tok}'") from None


def csr_num(tok, labels):
    t = tok.lower()
    if t in CSRS:
        return CSRS[t]
    v = value(tok, labels)
    if not 0 <= v <= 0xFFF:
        raise AsmError(f"CSR number {v:#x} out of range [0, 0xfff]")
    return v


def signed(val, bits, what):
    lo, hi = -(1 << (bits - 1)), (1 << (bits - 1)) - 1
    if not lo <= val <= hi:
        raise AsmError(f"{what} {val} out of range [{lo}, {hi}]")
    return val & ((1 << bits) - 1)


def unsigned(val, bits, what, multiple=1):
    if not 0 <= val < (1 << bits) or val % multiple:
        raise AsmError(f"{what} {val} out of range [0, {(1 << bits) - multiple}]"
                       + (f" or not a multiple of {multiple}" if multiple > 1 else ""))
    return val


def mem_operand(toks, labels):
    """'imm(rs1)' already split into [imm, rs1] by the tokenizer."""
    if len(toks) != 2:
        raise AsmError("expected imm(rs1)")
    return value(toks[0], labels), reg(toks[1])


def size_of(mnem):
    return 2 if (mnem in C_MNEMONICS or mnem == ".half") else 4


def bit(v, hi, lo=None):
    """bits hi..lo of v (lo defaults to hi)"""
    lo = hi if lo is None else lo
    return (v >> lo) & ((1 << (hi - lo + 1)) - 1)


def encode_c(pc, mnem, ops, labels):
    """16-bit encodings of the RV32C instructions (unprivileged spec, chapter 16)."""

    def nops(n):
        if len(ops) != n:
            raise AsmError(f"'{mnem}' takes {n} operands, got {len(ops)}")

    def ci(f3, rd, imm6, op):  # CI format: imm[5] at 12, imm[4:0] at 6:2
        return (f3 << 13) | (bit(imm6, 5) << 12) | (rd << 7) | (bit(imm6, 4, 0) << 2) | op

    def cj(f3, off):
        o = signed(off, 12, "jump offset") if off % 2 == 0 else None
        if o is None:
            raise AsmError(f"jump offset {off} is odd")
        return ((f3 << 13) | (bit(o, 11) << 12) | (bit(o, 4) << 11) | (bit(o, 9, 8) << 9) | (bit(o, 10) << 8) |
                (bit(o, 6) << 7) | (bit(o, 7) << 6) | (bit(o, 3, 1) << 3) | (bit(o, 5) << 2) | 0b01)

    if mnem == "c.unimp":
        nops(0)
        return 0x0000
    if mnem == "c.nop":
        nops(0)
        return 0x0001
    if mnem == "c.ebreak":
        nops(0)
        return 0x9002
    if mnem == "c.addi4spn":  # c.addi4spn rd', sp, nzuimm
        nops(3)
        if reg(ops[1]) != 2:
            raise AsmError("c.addi4spn adds to sp")
        imm = unsigned(value(ops[2], labels), 10, "c.addi4spn immediate", 4)
        if imm == 0:
            raise AsmError("c.addi4spn immediate must be non-zero")
        return ((bit(imm, 5, 4) << 11) | (bit(imm, 9, 6) << 7) | (bit(imm, 2) << 6) | (bit(imm, 3) << 5) |
                (creg(ops[0]) << 2) | 0b00)
    if mnem in ("c.lw", "c.sw"):  # c.lw rd', off(rs1')
        nops(3)
        off = unsigned(value(ops[1], labels), 7, "offset", 4)
        r = creg(ops[0])
        return (((0b010 if mnem == "c.lw" else 0b110) << 13) | (bit(off, 5, 3) << 10) | (creg(ops[2]) << 7) |
                (bit(off, 2) << 6) | (bit(off, 6) << 5) | (r << 2) | 0b00)
    if mnem in ("c.addi", "c.li"):
        nops(2)
        imm = signed(value(ops[1], labels), 6, "immediate")
        return ci(0b000 if mnem == "c.addi" else 0b010, reg(ops[0]), imm, 0b01)
    if mnem in ("c.jal", "c.j"):
        nops(1)
        return cj(0b001 if mnem == "c.jal" else 0b101, value(ops[0], labels) - pc)
    if mnem == "c.addi16sp":  # c.addi16sp sp, nzimm
        nops(2)
        if reg(ops[0]) != 2:
            raise AsmError("c.addi16sp adds to sp")
        v = value(ops[1], labels)
        if v % 16 or v == 0:
            raise AsmError(f"c.addi16sp immediate {v} must be a non-zero multiple of 16")
        imm = signed(v, 10, "c.addi16sp immediate")
        return ((0b011 << 13) | (bit(imm, 9) << 12) | (2 << 7) | (bit(imm, 4) << 6) | (bit(imm, 6) << 5) |
                (bit(imm, 8, 7) << 3) | (bit(imm, 5) << 2) | 0b01)
    if mnem == "c.lui":  # c.lui rd, nzimm (the 20-bit value objdump prints, or a signed 6-bit one)
        nops(2)
        v = value(ops[1], labels)
        if 0xFFFE0 <= v <= 0xFFFFF:
            v -= 0x100000
        imm = signed(v, 6, "c.lui immediate")
        if v == 0:
            raise AsmError("c.lui immediate must be non-zero")
        return ci(0b011, reg(ops[0]), imm, 0b01)
    if mnem in ("c.srli", "c.srai", "c.andi"):
        nops(2)
        r = creg(ops[0])
        if mnem == "c.andi":
            imm = signed(value(ops[1], labels), 6, "immediate")
            f2 = 0b10
        else:
            imm = unsigned(value(ops[1], labels), 5, "shift amount")
            f2 = 0b00 if mnem == "c.srli" else 0b01
        return (0b100 << 13) | (bit(imm, 5) << 12) | (f2 << 10) | (r << 7) | (bit(imm, 4, 0) << 2) | 0b01
    if mnem in ("c.sub", "c.xor", "c.or", "c.and"):
        nops(2)
        f = {"c.sub": 0, "c.xor": 1, "c.or": 2, "c.and": 3}[mnem]
        return (0b100011 << 10) | (creg(ops[0]) << 7) | (f << 5) | (creg(ops[1]) << 2) | 0b01
    if mnem in ("c.beqz", "c.bnez"):
        nops(2)
        off = value(ops[1], labels) - pc
        if off % 2:
            raise AsmError(f"branch offset {off} is odd")
        o = signed(off, 9, "branch offset")
        return (((0b110 if mnem == "c.beqz" else 0b111) << 13) | (bit(o, 8) << 12) | (bit(o, 4, 3) << 10) |
                (creg(ops[0]) << 7) | (bit(o, 7, 6) << 5) | (bit(o, 2, 1) << 3) | (bit(o, 5) << 2) | 0b01)
    if mnem == "c.slli":
        nops(2)
        sh = unsigned(value(ops[1], labels), 5, "shift amount")
        return ci(0b000, reg(ops[0]), sh, 0b10)
    if mnem in ("c.lwsp", "c.swsp"):  # c.lwsp rd, off(sp)
        nops(3)
        if reg(ops[2]) != 2:
            raise AsmError(f"{mnem} addresses through sp")
        off = unsigned(value(ops[1], labels), 8, "offset", 4)
        if mnem == "c.lwsp":
            rd = reg(ops[0])
            if rd == 0:
                raise AsmError("c.lwsp rd must not be x0")
            return (0b010 << 13) | (bit(off, 5) << 12) | (rd << 7) | (bit(off, 4, 2) << 4) | (bit(off, 7, 6) << 2) | 0b10
        return (0b110 << 13) | (bit(off, 5, 2) << 9) | (bit(off, 7, 6) << 7) | (reg(ops[0]) << 2) | 0b10
    if mnem in ("c.jr", "c.jalr"):
        nops(1)
        r = reg(ops[0])
        if r == 0:
            raise AsmError(f"{mnem} rs1 must not be x0")
        return (0b100 << 13) | ((0 if mnem == "c.jr" else 1) << 12) | (r << 7) | 0b10
    if mnem in ("c.mv", "c.add"):
        nops(2)
        rs2 = reg(ops[1])
        if rs2 == 0:
            raise AsmError(f"{mnem} rs2 must not be x0")
        return (0b100 << 13) | ((0 if mnem == "c.mv" else 1) << 12) | (reg(ops[0]) << 7) | (rs2 << 2) | 0b10
    raise AsmError(f"internal: unhandled compressed instruction {mnem}")


def encode(pc, mnem, ops, labels):
    if mnem in (".word", ".half"):
        if len(ops) != 1:
            raise AsmError(f"{mnem} takes one value")
        v = value(ops[0], labels)
        bits = 32 if mnem == ".word" else 16
        if not -(1 << (bits - 1)) <= v < (1 << bits):
            raise AsmError(f"{mnem} value {v} out of {bits}-bit range")
        return v & ((1 << bits) - 1)
    if mnem in C_MNEMONICS:
        return encode_c(pc, mnem, ops, labels)
    if mnem not in OPCODES:
        raise AsmError(f"unknown instruction '{mnem}'")
    fmt, opc, f3, f7 = OPCODES[mnem]

    def nops(n):
        if len(ops) != n:
            raise AsmError(f"'{mnem}' takes {n} operands, got {len(ops)}")

    if fmt == R:
        nops(3)
        return (f7 << 25) | (reg(ops[2]) << 20) | (reg(ops[1]) << 15) | (f3 << 12) | (reg(ops[0]) << 7) | opc
    if fmt == I:
        nops(3)
        imm = signed(value(ops[2], labels), 12, "immediate")
        return (imm << 20) | (reg(ops[1]) << 15) | (f3 << 12) | (reg(ops[0]) << 7) | opc
    if fmt == SHIFT:
        nops(3)
        sh = value(ops[2], labels)
        if not 0 <= sh <= 31:
            raise AsmError(f"shift amount {sh} out of range [0, 31]")
        return (f7 << 25) | (sh << 20) | (reg(ops[1]) << 15) | (f3 << 12) | (reg(ops[0]) << 7) | opc
    if fmt == LOAD:
        nops(3)
        off, rs1 = mem_operand(ops[1:], labels)
        imm = signed(off, 12, "offset")
        return (imm << 20) | (rs1 << 15) | (f3 << 12) | (reg(ops[0]) << 7) | opc
    if fmt == STORE:
        nops(3)
        off, rs1 = mem_operand(ops[1:], labels)
        imm = signed(off, 12, "offset")
        return ((imm >> 5) << 25) | (reg(ops[0]) << 20) | (rs1 << 15) | (f3 << 12) | ((imm & 0x1F) << 7) | opc
    if fmt == BRANCH:
        nops(3)
        off = value(ops[2], labels) - pc
        if off % 2:
            raise AsmError(f"branch offset {off} is odd")
        imm = signed(off, 13, "branch offset")
        return (((imm >> 12) & 1) << 31) | (((imm >> 5) & 0x3F) << 25) | (reg(ops[1]) << 20) | \
               (reg(ops[0]) << 15) | (f3 << 12) | (((imm >> 1) & 0xF) << 8) | (((imm >> 11) & 1) << 7) | opc
    if fmt == JAL:
        nops(2)
        off = value(ops[1], labels) - pc
        if off % 2:
            raise AsmError(f"jump offset {off} is odd")
        imm = signed(off, 21, "jump offset")
        return (((imm >> 20) & 1) << 31) | (((imm >> 1) & 0x3FF) << 21) | (((imm >> 11) & 1) << 20) | \
               (((imm >> 12) & 0xFF) << 12) | (reg(ops[0]) << 7) | opc
    if fmt == JALR:
        nops(3)
        if ops[1].lower() in REGS and ops[2].lower() not in REGS:  # jalr rd, rs1, imm
            rs1, off = reg(ops[1]), value(ops[2], labels)
        else:  # jalr rd, imm(rs1)
            off, rs1 = mem_operand(ops[1:], labels)
        imm = signed(off, 12, "offset")
        return (imm << 20) | (rs1 << 15) | (f3 << 12) | (reg(ops[0]) << 7) | opc
    if fmt == U:
        nops(2)
        v = value(ops[1], labels)
        if not 0 <= v <= 0xFFFFF:
            raise AsmError(f"upper immediate {v:#x} out of range [0, 0xfffff]")
        return (v << 12) | (reg(ops[0]) << 7) | opc
    if fmt == FENCE:
        # Operands (pred, succ) are accepted and ignored: always "fence iorw, iorw"
        return (0b1111 << 24) | (0b1111 << 20) | opc
    if fmt == SYS:
        nops(0)
        return (f7 << 20) | opc
    if fmt == CSR:  # csrrw rd, csr, rs1
        nops(3)
        return (csr_num(ops[1], labels) << 20) | (reg(ops[2]) << 15) | (f3 << 12) | (reg(ops[0]) << 7) | opc
    if fmt == CSRI:  # csrrwi rd, csr, zimm
        nops(3)
        zimm = unsigned(value(ops[2], labels), 5, "zimm")
        return (csr_num(ops[1], labels) << 20) | (zimm << 15) | (f3 << 12) | (reg(ops[0]) << 7) | opc
    if fmt == WORD:
        nops(0)
        return opc
    raise AsmError("internal: unhandled format")


def assemble_lines(lines, name="<input>"):
    """-> list of (address, size, encoding)"""
    # Pass 1: strip comments, record labels (sizes are known from the mnemonics)
    items = []
    labels = {}
    pc = 0
    for n, line in enumerate(lines, 1):
        line = line.split("//")[0].split("#")[0].strip()
        while ":" in line:
            lname, line = line.split(":", 1)
            lname, line = lname.strip(), line.strip()
            if not lname.replace("_", "").replace(".", "").isalnum() or lname in labels:
                raise SystemExit(f"{name}:{n}: bad or duplicate label '{lname}'")
            labels[lname] = pc
        if not line:
            continue
        parts = line.replace(",", " ").replace("(", " ").replace(")", " ").split()
        mnem = parts[0].lower()
        items.append((n, pc, mnem, parts[1:]))
        pc += size_of(mnem)

    # Pass 2: encode
    out = []
    for n, pc, mnem, ops in items:
        try:
            out.append((pc, size_of(mnem), encode(pc, mnem, ops, labels)))
        except AsmError as e:
            raise SystemExit(f"{name}:{n}: {e}: {mnem} {', '.join(ops)}")
    return out


def to_words(items):
    """pack (address, size, encoding) into little-endian 32-bit words"""
    halves = []
    for _, size, enc in items:
        halves += [enc & 0xFFFF, enc >> 16] if size == 4 else [enc]
    if len(halves) % 2:
        halves.append(0)
    return [halves[i] | (halves[i + 1] << 16) for i in range(0, len(halves), 2)]


def assemble(input_file, output_file):
    with open(input_file) as f:
        items = assemble_lines(f.readlines(), input_file)
    words = to_words(items)
    with open(output_file, "w") as f:
        for w in words:
            f.write(f"{w:08X}\n")
    n16 = sum(1 for it in items if it[1] == 2)
    print(f"Successfully assembled {len(items)} instructions ({n16} compressed) to {output_file}")


if __name__ == "__main__":
    if len(sys.argv) != 3:
        print(
            "Usage: python assembler.py <input.s> <output.hex>\n\nContinue with default?: [Y/n]"
        )
        choice = input().strip().lower()
        if choice != "n":
            assemble("imem.s", "imem.hex")

    else:
        assemble(sys.argv[1], sys.argv[2])
