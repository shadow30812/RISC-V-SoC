// JALR: call/return, bit-0 clearing, rd == rs1, link forwarding into an ALU
// op and into a branch, a register-indirect call whose target alternates
// (BTB target mispredicts), and JALR operands from EX and from a load
addi  x10, x0, 0         // 0x00
jal   x1, func_a         // 0x04  call, link 0x08
addi  x10, x10, 1        // 0x08  return lands here
auipc x5, 0              // 0x0C  x5 = 0x0C
jalr  x6, 21(x5)         // 0x10  (0x0C + 21) & ~1 = 0x20, link 0x14
jal   x0, bad            // 0x14
jal   x0, bad            // 0x18
jal   x0, bad            // 0x1C
addi  x10, x10, 2        // 0x20
auipc x7, 0              // 0x24  x7 = 0x24
jalr  x7, 12(x7)         // 0x28  rd == rs1: target from the old x7 = 0x30; x7 = 0x2C
jal   x0, bad            // 0x2C
addi  x10, x10, 4        // 0x30
// link value used by the very next instructions (ALU, then a branch)
addi  x8, x0, link_tgt
jalr  x21, 0(x8)         // operand from the instruction in EX
link_tgt:
addi  x22, x21, 0        // link forwarded from MEM
beq   x21, x0, bad       // link as a branch operand
// indirect call with alternating targets, 6 iterations
addi  x11, x0, 0
addi  x12, x0, 6
addi  x15, x0, 0
addi  x16, x0, 0
call_loop:
andi  x13, x11, 1
addi  x14, x0, tgt_even
beq   x13, x0, do_call
addi  x14, x0, tgt_odd
do_call:
jalr  x1, 0(x14)
addi  x11, x11, 1
bne   x11, x12, call_loop
// target from a load
addi  x17, x0, after_load
sw    x17, 64(x0)
lw    x18, 64(x0)
jalr  x0, 0(x18)
jal   x0, bad
after_load:
addi  x10, x10, 8
ecall
func_a:
addi  x20, x1, 0         // JAL link used in the callee
jalr  x0, 0(x1)          // return
tgt_even:
addi  x15, x15, 1
jalr  x0, 0(x1)
tgt_odd:
addi  x16, x16, 1
jalr  x0, 0(x1)
bad:
addi  x10, x0, -1
ecall
