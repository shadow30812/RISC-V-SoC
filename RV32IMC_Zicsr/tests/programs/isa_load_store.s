// Byte / halfword loads and stores on every lane: sign and zero extension,
// write-hit merge, write-miss allocate merge, write-through to RAM (checked
// after an eviction and in RAM directly), sub-word load into a branch and
// into a load-use, store data forwarded from the previous instruction
lui  x1, 0x89ABD
addi x1, x1, -0x211      // x1 = 0x89ABCDEF
sw   x1, 0(x0)           // write miss: allocate
lb   x2, 0(x0)
lb   x3, 1(x0)
lb   x4, 2(x0)
lb   x5, 3(x0)
lbu  x6, 3(x0)
lh   x7, 0(x0)
lh   x8, 2(x0)
lhu  x9, 2(x0)
lbu  x10, 1(x0)
addi x11, x0, 0x12
sb   x11, 1(x0)          // write hit, lane 1
addi x12, x0, 0x345
sh   x12, 2(x0)          // write hit, upper half
lw   x13, 0(x0)
addi x14, x0, 0x7F
sb   x14, 4(x0)          // write miss on a fresh word: merge with RAM's old 0
lb   x15, 4(x0)
sb   x1, 11(x0)          // write miss, lane 3: low byte of x1 (0xEF)
lw   x16, 8(x0)
lh   x17, 10(x0)
lw   x18, 256(x0)        // same D-cache index as address 0: evicts it
lw   x19, 0(x0)          // reload from RAM: must hold every merged byte
lbu  x20, 1(x0)
lb   x21, 3(x0)          // sub-word load into a branch (stall until WB)
addi x22, x0, 3
bne  x21, x22, bad
lbu  x23, 2(x0)
add  x24, x23, x23       // load-use
addi x25, x0, -2
sh   x25, 12(x0)
lh   x26, 12(x0)
lhu  x27, 12(x0)
addi x28, x0, 0x5A
sb   x28, 14(x0)         // store data forwarded from the instruction in MEM
lw   x29, 12(x0)
ecall
bad:
addi x30, x0, -1
ecall
