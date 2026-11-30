// v2.0 WFI and vectored mtvec.
// 1. WFI with mstatus.MIE = 0 and mie.MTIE = 1: the hart waits until the timer
//    is pending, then continues without a trap (x3 = 0x80, x7 = 0 traps).
//    Waits are written as the privileged spec requires of portable code
//    (WFI may return early, e.g. be a NOP): wfi in a loop re-checking the event.
// 2. mtvec in vectored mode (base | 1): interrupts go to base + 4 * cause,
//    exceptions to base. Timer (7), then ECALL (exception, to base), then
//    software (3); records at 0x300, x30 = traps taken; a wrong vector
//    reaches `bad` (TOHOST = 0xBA).
addi  x30, x0, 0
addi  x31, x0, 0x300
lui   x21, 0x80014       // CLINT mtimecmp
lui   x22, 0x80001       // TOHOST
lui   x23, 0x8001C       // CLINT mtime at -8
lui   x20, 0x80010       // CLINT msip
addi  x1, x0, 0x80
csrrw x0, mie, x1        // MTIE only, MIE = 0
lw    x4, -8(x23)        // mtime low
addi  x4, x4, 100
sw    x4, 0(x21)
sw    x0, 4(x21)         // mtimecmp = mtime + 100
w1:
wfi
csrrs x3, mip, x0
andi  x3, x3, 0x80
beq   x3, x0, w1
addi  x7, x30, 0         // no trap
addi  x5, x0, -1
sw    x5, 4(x21)         // timer off
// 2. vectored
addi  x1, x0, table
addi  x1, x1, 1
csrrw x0, mtvec, x1
csrrs x6, mtvec, x0      // table | 1
addi  x1, x0, -1
csrrw x0, mie, x1
lw    x4, -8(x23)
addi  x4, x4, 60
sw    x4, 0(x21)
sw    x0, 4(x21)         // timer in 60 cycles
csrrsi x0, mstatus, 8
addi  x25, x0, 0
w2:
wfi
beq   x25, x0, w2
ecall
addi  x27, x0, 0
addi  x2, x0, 1
sw    x2, 0(x20)         // msip = 1
w3:
beq   x27, x0, w3
csrrci x0, mstatus, 8
addi  x8, x0, 1
sw    x8, 0(x22)         // TOHOST = 1
halt:
jal   x0, halt

bad:
addi  x8, x0, 0x0BA
sw    x8, 0(x22)
jal   x0, halt

table:
jal   x0, exc_h          // +0  exceptions
jal   x0, bad
jal   x0, bad
jal   x0, sw_h           // +12 machine software
jal   x0, bad
jal   x0, bad
jal   x0, bad
jal   x0, tm_h           // +28 machine timer
jal   x0, bad
jal   x0, bad
jal   x0, bad
jal   x0, bad            // +44 machine external (not raised here)

rec:                     // record mcause; x29 = return address
csrrs x10, mcause, x0
sw    x10, 0(x31)
addi  x31, x31, 4
addi  x30, x30, 1
jalr  x0, 0(x29)
exc_h:
jal   x29, rec
csrrs x11, mepc, x0
addi  x11, x11, 4
csrrw x0, mepc, x11
mret
tm_h:
jal   x29, rec
addi  x5, x0, -1
sw    x5, 4(x21)         // timer off
addi  x25, x0, 1
mret
sw_h:
jal   x29, rec
sw    x0, 0(x20)         // msip = 0
addi  x27, x0, 1
mret
