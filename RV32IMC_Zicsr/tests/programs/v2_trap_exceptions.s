// v2.0 precise exceptions. Every synchronous exception the core raises traps
// to `trap`, which records (mcause, mepc, mtval) at data RAM 0x100 + 12 n and
// resumes at mepc + 4. The trapping instruction must not change any state:
// the misaligned load leaves x2 = 0, the misaligned store leaves word 0 at 0,
// the misaligned JALR leaves its link register x5 = 0.
//   0x0C ecall                     cause 11, mtval 0
//   0x10 ebreak                    cause 3,  mtval = pc
//   0x14 .word 0                   cause 2,  mtval = the instruction (0)
//   0x18 lw  (address 1)           cause 4,  mtval = address
//   0x20 sh  (address 3)           cause 6,  mtval = address
//   0x24 csrrw to mvendorid (RO)   cause 2,  mtval = the instruction
//   0x30 jalr to 0x36              cause 0,  mtval = target
addi  x1, x0, trap
csrrw x0, mtvec, x1
addi  x31, x0, 0x100
ecall
ebreak
.word 0x00000000
lw    x2, 1(x0)
addi  x3, x0, 0x55
sh    x3, 3(x0)
csrrw x0, mvendorid, x3
addi  x4, x0, tgt
addi  x4, x4, 2
jalr  x5, 0(x4)
tgt:
csrrs x6, mstatus, x0    // after MRET: MPP = 11, MPIE = 1, MIE = 0
csrrs x7, mcause, x0     // the last trap's cause
addi  x8, x0, 1
lui   x9, 0x80001
sw    x8, 0(x9)          // TOHOST = 1
halt:
jal   x0, halt

trap:
csrrs x10, mcause, x0
csrrs x11, mepc, x0
csrrs x12, mtval, x0
sw    x10, 0(x31)
sw    x11, 4(x31)
sw    x12, 8(x31)
addi  x31, x31, 12
addi  x11, x11, 4
csrrw x0, mepc, x11
mret
