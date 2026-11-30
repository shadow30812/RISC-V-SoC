// FENCE is an architectural no-op; EBREAK halts with cause 3 and nothing after it executes
addi  x1, x0, 1
fence
addi  x2, x1, 1
sw    x2, 0(x0)
fence
lw    x3, 0(x0)
ebreak
addi  x4, x0, 9
sw    x4, 4(x0)
