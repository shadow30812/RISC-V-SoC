// ECALL halts only after every older instruction completed, including a slow
// MMIO store and a D-cache write miss right before it; nothing younger runs
lui  x5, 0x80000
addi x1, x0, 0x55
sw   x1, 0(x0)           // write miss (stalls MEM)
sw   x1, 0(x5)           // MMIO store (stalls MEM in the wait modes)
addi x2, x0, 7
ecall
addi x3, x0, 1
sw   x3, 4(x0)
sw   x3, 4(x5)
