// Set-less-than, signed and unsigned; SLTIU sign-extends its immediate, then compares unsigned
lui   x1, 0x80000       // 0x80000000 (most negative)
addi  x2, x0, 1
slt   x3, x1, x2
sltu  x4, x1, x2
slt   x5, x2, x1
sltu  x6, x2, x1
slti  x7, x1, 0
sltiu x8, x1, -1        // 0x80000000 < 0xFFFFFFFF
addi  x9, x0, -1
sltiu x10, x9, -1       // equal
sltiu x11, x0, 1        // seqz x0
sltiu x12, x2, 1
slt   x13, x2, x2
sltu  x14, x0, x9       // snez
slti  x15, x9, -1
slti  x16, x9, 0
sltiu x17, x2, 0x7FF
sltiu x18, x9, 0x7FF
sltu  x19, x9, x1
slt   x20, x9, x1
slt   x21, x1, x9
ecall
