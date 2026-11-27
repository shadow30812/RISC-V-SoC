// RV32I v2.1 (and v2.2) predictor bug on a core without C (RV32I docs/v2_findings.md F9), found by
// riscv-formal pc_fwd at depth 18 (rv_debug Project 8). A JALR to a target with bit 1 set traps (cause 0),
// but decode redirects fetch to that target first. The wrong-path fetch at B+2 reads the word at B (a taken
// BEQ) and decode resolves it as a branch at PC B+2: the predictor entry of B's word is trained "taken,
// target T+2". The trap handler is B itself (mtvec = B): the BEQ there hits that entry, its direction is
// right, branches have no target check (the F5 invariant), so fetch continues at T+2.
// The wrong-path instruction must reach decode before the trap redirect, which needs an I-cache hit at B:
// the sequence runs twice, and the second pass (warm cache) shows the bug.
// Correct result: x6 = T (AUIPC at T) on both passes. With the bug the second pass gives x6 = T + 2,
// and the ISS lockstep reports the mismatch.
start:
addi  x1, x0, B
csrrw x0, mtvec, x1
jalr  x5, 0x12(x0)       // target 0x12 = B+2 (base x0: decode redirects at once): misaligned, traps to B
addi  x7, x0, 7          // never executed
B:
beq   x0, x0, T          // B = 0x10
fail:
jal   x0, fail
T:
auipc x6, 0
addi  x20, x20, 1
addi  x21, x0, 2
blt   x20, x21, start    // second pass
addi  x8, x0, 1
lui   x9, 0x80001
sw    x8, 0(x9)          // TOHOST = 1
halt:
jal   x0, halt
