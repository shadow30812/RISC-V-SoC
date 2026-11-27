// Writes to x0 by every instruction type are discarded and never forwarded
lui   x0, 0x12345
auipc x0, 1
addi  x0, x0, 5
add   x1, x0, x0
addi  x2, x0, 0x77
sw    x2, 0(x0)
lw    x0, 0(x0)
add   x3, x0, x0         // would see 0x77 if the load to x0 were forwarded
jal   x0, l1
l1:
auipc x4, 0
jalr  x0, 12(x4)
addi  x5, x0, 1          // skipped
add   x6, x0, x0
beq   x0, x0, l3
addi  x7, x0, 1          // skipped
l3:
ecall
