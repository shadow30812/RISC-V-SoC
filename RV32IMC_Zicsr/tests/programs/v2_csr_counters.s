// v2.0 Zicsr: read-modify-write semantics, WARL fields, counters.
// 1. mscratch through all six CSR instructions (old value returned; CSRRS /
//    CSRRC with x0 / zimm 0 only read).
// 2. WARL fields, all-ones written: mepc bits 1:0 read 0 (no C), mtvec bit 1
//    reads 0, mcause keeps bit 31 and a 4-bit code, mstatus keeps MIE / MPIE
//    and reads MPP = 11, mie keeps MSIE / MTIE / MEIE; misa MXL = 1 and I.
// 3. Counters: with every counter stopped (mcountinhibit = all ones, reads
//    0xFFD), mcycle = minstret + mhpmcounter3..11 (one-hot cycle accounting);
//    minstret advances by the instructions retired between two reads; with
//    mcountinhibit.IR / .CY set, minstret and mcycle hold.
lui    x1, 0x12345
addi   x1, x1, 0x678
csrrw  x2, mscratch, x1
addi   x3, x0, 0xF0
csrrs  x4, mscratch, x3
csrrc  x5, mscratch, x3
csrrwi x6, mscratch, 0x1F
csrrsi x7, mscratch, 0
csrrci x8, mscratch, 5
csrrs  x9, mscratch, x0
addi   x10, x0, -1
csrrw  x0, mepc, x10
csrrs  x11, mepc, x0
csrrw  x0, mtvec, x10
csrrs  x12, mtvec, x0
csrrw  x0, mcause, x10
csrrs  x13, mcause, x0
csrrw  x0, mstatus, x10
csrrs  x14, mstatus, x0
csrrw  x0, mstatus, x0
csrrw  x0, mie, x10
csrrs  x15, mie, x0
csrrw  x0, mie, x0
csrrs  x16, misa, x0
srli   x16, x16, 30
csrrs  x17, misa, x0
srli   x17, x17, 8
andi   x17, x17, 1
csrrs  x18, mhartid, x0
// 3a. invariant, all counters stopped
csrrw  x0, mcountinhibit, x10
csrrs  x27, mcountinhibit, x0
csrrs  x28, mcycle, x0
csrrs  x29, minstret, x0
sub    x28, x28, x29
csrrs  x29, mhpmcounter3, x0
sub    x28, x28, x29
csrrs  x29, mhpmcounter4, x0
sub    x28, x28, x29
csrrs  x29, mhpmcounter5, x0
sub    x28, x28, x29
csrrs  x29, mhpmcounter6, x0
sub    x28, x28, x29
csrrs  x29, mhpmcounter7, x0
sub    x28, x28, x29
csrrs  x29, mhpmcounter8, x0
sub    x28, x28, x29
csrrs  x29, mhpmcounter9, x0
sub    x28, x28, x29
csrrs  x29, mhpmcounter10, x0
sub    x28, x28, x29
csrrs  x29, mhpmcounter11, x0
sub    x28, x28, x29
csrrw  x0, mcountinhibit, x0
// 3b. minstret counts the two instructions between the reads, plus the first read
csrrs  x19, minstret, x0
addi   x0, x0, 0
addi   x0, x0, 0
csrrs  x20, minstret, x0
sub    x20, x20, x19
csrrs  x30, instret, x0      // user alias: x19 read, 2 addi, x20 read, sub = 5
sub    x30, x30, x19
// 3c. IR and CY inhibited
addi   x21, x0, 5
csrrw  x0, mcountinhibit, x21
csrrs  x22, minstret, x0
csrrs  x23, mcycle, x0
addi   x0, x0, 0
csrrs  x24, minstret, x0
csrrs  x25, mcycle, x0
sub    x24, x24, x22
sub    x25, x25, x23
csrrs  x26, mcountinhibit, x0
csrrw  x0, mcountinhibit, x0
addi   x1, x0, 1
lui    x3, 0x80001
sw     x1, 0(x3)
halt:
jal    x0, halt
