// v2.0 one-instruction interrupt windows (docs/v2_findings.md, T3).
// The privileged specification (3.1.9) requires the interrupt conditions to
// be evaluated immediately after an explicit write to mstatus or mie, so a
// pending interrupt must be taken by the instruction right after the write
// that enables it, even when the next instruction disables it again:
// 1. msip pending, mie.MSIE = 1:   csrrsi mstatus, MIE ; csrrci mstatus, MIE
// 2. msip pending, mstatus.MIE = 1: csrrs mie, MSIE    ; csrrc mie, MSIE
// The handler records mepc at 0x300 / 0x304 and clears msip: both must be the
// disabling instruction (x12 = x13 = 0 after subtracting its address) and two
// interrupts must be taken (x25 = 2). Each window runs twice and only the
// second, warm pass has the interrupt pending: on a cold pass the one-word
// I-cache lines put a miss between the two CSR instructions, so the enabling
// write would have committed before the next one reached ID anyway (T1).
addi  x1, x0, trap
csrrw x0, mtvec, x1
addi  x31, x0, 0x300     // record pointer
addi  x25, x0, 0         // interrupts taken
lui   x20, 0x80010       // CLINT msip
lui   x22, 0x80001       // TOHOST
addi  x2, x0, 1
addi  x3, x0, 8          // MSIE
// 1. mstatus.MIE window
csrrw x0, mie, x3        // mie = MSIE, mstatus.MIE = 0
addi  x26, x0, 2
p1:
csrrsi x0, mstatus, 8
win1:
csrrci x0, mstatus, 8
addi  x26, x26, -1
beq   x26, x0, d1
sw    x2, 0(x20)         // msip = 1 for the second pass (MIE = 0: not taken)
jal   x0, p1
d1:
// 2. mie window
csrrw x0, mie, x0        // mie = 0
csrrsi x0, mstatus, 8    // mstatus.MIE = 1
addi  x26, x0, 2
p2:
csrrs x0, mie, x3
win2:
csrrc x0, mie, x3
addi  x26, x26, -1
beq   x26, x0, d2
sw    x2, 0(x20)         // msip = 1 for the second pass (mie = 0: not taken)
jal   x0, p2
d2:
csrrci x0, mstatus, 8
sw    x0, 0(x20)         // msip = 0 (a missed interrupt must not leak into the end)
lw    x10, 0x300(x0)
addi  x11, x0, win1
sub   x12, x10, x11      // 0: taken at the csrrci right after the enabling csrrsi
lw    x10, 0x304(x0)
addi  x11, x0, win2
sub   x13, x10, x11      // 0: taken at the csrrc right after the enabling csrrs
sw    x2, 0(x22)         // TOHOST = 1
halt:
jal   x0, halt

trap:
csrrs x10, mepc, x0
sw    x10, 0(x31)
addi  x31, x31, 4
addi  x25, x25, 1
sw    x0, 0(x20)         // msip = 0
mret
