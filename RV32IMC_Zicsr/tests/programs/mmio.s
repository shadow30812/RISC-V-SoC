// MMIO with wait states: back-to-back stores and loads (mmio_req stays high
// across two instructions), MMIO load-use and load-to-branch, MMIO interleaved
// with D-cache accesses, a read-modify-write loop, and TOHOST
lui  x5, 0x80000         // MMIO scratch base
addi x1, x0, 0x11
addi x2, x0, 0x22
sw   x1, 0(x5)
sw   x2, 4(x5)
lw   x3, 0(x5)
lw   x4, 4(x5)
add  x6, x3, x4          // MMIO load-use
sw   x6, 8(x5)
lw   x7, 8(x5)
beq  x7, x6, ok1         // MMIO load into a branch
jal  x0, bad
ok1:
sw   x6, 0(x0)
sw   x7, 12(x5)
lw   x8, 0(x0)
lw   x9, 12(x5)
add  x10, x8, x9
addi x11, x0, 5
mloop:
lw   x12, 16(x5)
addi x12, x12, 1
sw   x12, 16(x5)
addi x11, x11, -1
bne  x11, x0, mloop
lw   x13, 16(x5)
// Warm loop (3 passes; from the second pass every instruction hits in the
// I-cache, so the MMIO accesses below reach MEM in consecutive cycles)
addi x16, x0, 3
addi x17, x0, 0
b2b_loop:
sw   x16, 20(x5)
sw   x17, 24(x5)
lw   x18, 20(x5)
lw   x19, 24(x5)
add  x17, x17, x18       // x17 += pass counter (3, 2, 1)
addi x16, x16, -1
bne  x16, x0, b2b_loop
lui  x14, 0x80001        // TOHOST
addi x15, x0, 1
sw   x15, 0(x14)
ecall
bad:
addi x10, x0, -1
ecall
