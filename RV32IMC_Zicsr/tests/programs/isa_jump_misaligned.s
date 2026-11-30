// A taken control transfer to a target with bit 1 set halts (cause 0) without
// writing rd; a not-taken branch with such a target does not
addi  x1, x0, 3          // 0x00
beq   x1, x0, 0x0E       // 0x04: target 0x0E, not taken: no halt
auipc x5, 0              // 0x08: x5 = 8
jalr  x2, 6(x5)          // 0x0C: (8 + 6) & ~1 = 0x0E: halt
addi  x3, x0, 1
