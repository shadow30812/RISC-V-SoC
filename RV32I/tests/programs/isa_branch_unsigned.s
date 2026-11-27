// BLTU / BGEU, with a signed/unsigned disagreement, equal operands, an EX-stage
// dependency (loop) and a load-to-branch dependency
lui  x1, 0x80000        // 0x80000000: unsigned large, signed negative
addi x2, x0, 1
addi x10, x0, 0
bltu x1, x2, bad        // not taken
addi x10, x10, 1
bltu x2, x1, t1         // taken
jal  x0, bad
t1:
addi x10, x10, 2
bgeu x2, x1, bad        // not taken
bgeu x1, x2, t2         // taken
jal  x0, bad
t2:
addi x10, x10, 4
bgeu x2, x2, t3         // equal: taken
jal  x0, bad
t3:
bltu x2, x2, bad        // equal: not taken
addi x10, x10, 8
blt  x1, x2, t4         // signed: taken
jal  x0, bad
t4:
addi x10, x10, 16
addi x3, x0, 0
addi x4, x0, 5
loop:
addi x3, x3, 1
bltu x3, x4, loop       // operand from the instruction in EX: branch stall
sw   x1, 0(x0)
lw   x5, 0(x0)
bgeu x5, x2, t5         // operand from a load in MEM: stall until WB
jal  x0, bad
t5:
addi x10, x10, 32
ecall
bad:
addi x10, x0, -1
ecall
