// v2.0 divider abort: an older instruction traps while a DIV / REM is running
// in EX. The divide is flushed (divider aborted) and, after the handler
// resumes at mepc + 4, executes again from scratch with the right result.
//   bus-error load, then div / rem (abort in mid-division)
//   misaligned store (trap at MEM), then divu / remu
//   div / rem with a dependant immediately behind (late-result interlock)
// The handler starts with its own division (7 / 7 = 1, x22): if the abort
// were ignored, the divider would still be busy with the flushed division and
// hand its result (0x12492272) to the handler's DIV.
// The body runs twice (x28): on the first pass the instructions behind the
// faulting ones are still being fetched (I-cache misses), so only the second,
// warm pass has the division in EX when the trap is taken.
addi  x1, x0, trap
csrrw x0, mtvec, x1
addi  x30, x0, 0
addi  x28, x0, 2
lui   x9, 0x80002        // ERR region
lui   x13, 0x7FFFF
addi  x13, x13, 0x123    // 0x7FFFF123: a long division (few leading zeros)
addi  x14, x0, 7
again:
addi  x22, x0, 0
lw    x2, 0(x9)
div   x15, x13, x14
rem   x16, x13, x14
sw    x14, 2(x0)
divu  x17, x13, x14
remu  x18, x13, x14
div   x19, x13, x14
add   x20, x19, x19
rem   x21, x13, x14
beq   x21, x16, same
addi  x30, x30, 100
same:
addi  x28, x28, -1
bne   x28, x0, again
addi  x1, x0, 1
lui   x3, 0x80001
sw    x1, 0(x3)
halt:
jal   x0, halt

trap:
div   x22, x14, x14      // a new division a few cycles after the abort: 1
addi  x30, x30, 1
csrrs x11, mepc, x0
addi  x11, x11, 4
csrrw x0, mepc, x11
mret
