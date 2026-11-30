// v2.0 interrupts: priority, mstatus.MIE gating, MRET re-enabling, mie masking.
// 1. With mstatus.MIE = 0, raise all three sources (CLINT msip, mtimecmp = 0,
//    EXT_IRQ) and wait until mip shows all three: none may be taken (x7 = 0).
// 2. Set MIE: the three interrupts must arrive in priority order external (11),
//    software (3), timer (7); each handler clears its own source, so each MRET
//    (which restores MIE from MPIE) lets the next one in. Records at 0x200.
// 3. With MIE = 1 but mie.MSIE = 0, a pending software interrupt shows in mip
//    (x15 = 8) and is not taken (x16 = 3).
addi  x1, x0, trap
csrrw x0, mtvec, x1
addi  x31, x0, 0x200     // record pointer
addi  x30, x0, 0         // interrupts taken
lui   x20, 0x80010       // CLINT msip
lui   x21, 0x80014       // CLINT mtimecmp (low, high)
lui   x22, 0x80001       // TOHOST (+0), EXT_IRQ (+16)
addi  x1, x0, -1
csrrw x0, mie, x1        // mie = MEIE | MTIE | MSIE = 0x888
csrrs x5, mie, x0
addi  x2, x0, 1
sw    x2, 0(x20)         // msip = 1
sw    x0, 0(x21)
sw    x0, 4(x21)         // mtimecmp = 0: timer pending
sw    x2, 16(x22)        // EXT_IRQ = 1
poll:
csrrs x3, mip, x0
bne   x3, x5, poll
addi  x7, x30, 0         // nothing taken with MIE = 0
csrrsi x0, mstatus, 8    // MIE = 1
addi  x14, x0, 3
wait3:
bne   x30, x14, wait3
// 3. software interrupt masked in mie
addi  x1, x0, 0x80
csrrw x0, mie, x1        // only MTIE
sw    x2, 0(x20)         // msip = 1
poll2:
csrrs x15, mip, x0
andi  x15, x15, 8
beq   x15, x0, poll2
addi  x0, x0, 0
addi  x0, x0, 0
addi  x16, x30, 0        // still 3
sw    x0, 0(x20)         // msip = 0
csrrci x0, mstatus, 8
addi  x8, x0, 1
sw    x8, 0(x22)         // TOHOST = 1
halt:
jal   x0, halt

trap:
csrrs x10, mcause, x0
sw    x10, 0(x31)
addi  x31, x31, 4
addi  x30, x30, 1
andi  x11, x10, 15
addi  x12, x0, 3
beq   x11, x12, clr_sw
addi  x12, x0, 7
beq   x11, x12, clr_tm
sw    x0, 16(x22)        // external: EXT_IRQ = 0
mret
clr_sw:
sw    x0, 0(x20)         // msip = 0
mret
clr_tm:
addi  x13, x0, -1
sw    x13, 4(x21)        // mtimecmp high = all ones
mret
