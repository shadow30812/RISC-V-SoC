// Shifts: SLL/SRL/SRA use rs2[4:0], SLLI/SRLI/SRAI use imm[4:0]; bit 30 selects arithmetic
lui  x1, 0x80000
addi x1, x1, 1          // x1 = 0x80000001
addi x2, x0, 33         // shift amount 33 -> rs2[4:0] = 1
sll  x3, x1, x2
srl  x4, x1, x2
sra  x5, x1, x2
slli x6, x1, 31
srli x7, x1, 31
srai x8, x1, 31
slli x9, x1, 0
srai x10, x1, 4
addi x11, x0, 0x7FF
srai x12, x11, 3
srli x13, x11, 3
addi x14, x0, -32       // 0xFFFFFFE0 -> rs2[4:0] = 0
sll  x15, x1, x14
addi x16, x0, 31
sra  x17, x1, x16
srl  x18, x1, x16
addi x19, x0, 4
sll  x20, x19, x19      // both operands forwarded from the previous instruction
lui  x21, 0xFFFFF
srai x22, x21, 12
srli x23, x21, 12
ecall
