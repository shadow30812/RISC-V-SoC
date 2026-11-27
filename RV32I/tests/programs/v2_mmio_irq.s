// v2.0 interrupts during MMIO traffic. The testbench raises the external
// interrupt at random (IRQ in the .exp: about every 40 cycles while it is
// low); the handler lowers it through EXT_IRQ and counts in x29. Meanwhile a
// 64-pass loop does MMIO read-modify-write on the 16 scratch words (load,
// store, reload, load-use) and stores a running sum to data RAM 0x100.. .
// Every interrupt lands between instructions with MMIO accesses waiting or
// in flight; the final state must not depend on where they land, and the
// lockstep trace checks every commit and every trap entry against iss.py.
addi  x1, x0, trap
csrrw x0, mtvec, x1
lui   x22, 0x80001       // TOHOST (+0), EXT_IRQ (+16)
lui   x8, 0x80000        // MMIO scratch
addi  x29, x0, 0
lui   x1, 1
srli  x1, x1, 1          // 0x800 = mie.MEIE
csrrw x0, mie, x1
csrrsi x0, mstatus, 8
addi  x10, x0, 64
addi  x11, x0, 0
loop:
andi  x12, x10, 15
slli  x12, x12, 2
add   x13, x8, x12
lw    x14, 0(x13)
addi  x14, x14, 3
sw    x14, 0(x13)
lw    x15, 0(x13)
add   x11, x11, x15
sw    x11, 0x100(x12)
addi  x10, x10, -1
bne   x10, x0, loop
csrrci x0, mstatus, 8
addi  x1, x0, 1
sw    x1, 0(x22)
halt:
jal   x0, halt

trap:
sw    x0, 16(x22)        // EXT_IRQ = 0
addi  x29, x29, 1
mret
