// v2.0 bus errors (MMIO accesses to 0x8000_2000.. complete with mmio_err).
// The fault is known when the access completes in MEM; the trap is taken on
// the next cycle, so the younger instruction then in MEM must be squashed
// (no register write, no store): it runs exactly once, after the handler.
//   load  0x8000_2004: cause 5, mtval = address; rd (x2) keeps 0x77
//   store 0x8000_2008: cause 7, mtval = address
// x7 counts executions of the instruction behind the faulting load (1), the
// store behind it reaches MMIO scratch[0] once (the lockstep trace would show
// a second store), and the load's dependant sees the old x2 (x5 = 0xEE).
// Records (mcause, mepc, mtval) at 0x400.
addi  x1, x0, trap
csrrw x0, mtvec, x1
addi  x31, x0, 0x400
lui   x9, 0x80002        // ERR region
lui   x8, 0x80000        // MMIO scratch
addi  x2, x0, 0x77
addi  x7, x0, 0
f_lw:
lw    x2, 4(x9)
addi  x7, x7, 1
sw    x7, 0(x8)
add   x5, x2, x2
f_sw:
sw    x5, 8(x9)
sw    x5, 4(x8)
lw    x6, 4(x8)
addi  x1, x0, 1
lui   x3, 0x80001
sw    x1, 0(x3)          // TOHOST = 1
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
