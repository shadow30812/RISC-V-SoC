// Minimal riscv-tests environment for this core (replaces riscv-test-env/p).
//
// The core has no CSRs, traps or privilege modes: every test runs bare at
// address 0 in machine-mode-free RV32I. A test reports through TOHOST
// (MMIO 0x8000_1000, the tb_core.v map) and then stops the hart with ECALL
// (halt cause 11):
//   pass: TOHOST = 1
//   fail: TOHOST = (TESTNUM << 1) | 1   (TESTNUM = gp = the failing case)
// which is the riscv-tests HTIF convention, so a failure names its case.
#ifndef _ENV_RV32I_CORE_H
#define _ENV_RV32I_CORE_H

#define RVTEST_RV32U .macro init; .endm
#define RVTEST_RV64U RVTEST_RV32U

#define TESTNUM gp
#define TOHOST_ADDR 0x80001000

#define RVTEST_CODE_BEGIN                                               \
        .section .text.init;                                            \
        .align  2;                                                      \
        .globl _start;                                                  \
_start:                                                                 \
        init;

#define RVTEST_CODE_END                                                 \
        unimp

#define RVTEST_PASS                                                     \
        fence;                                                          \
        li      TESTNUM, 1;                                             \
        li      t5, TOHOST_ADDR;                                        \
        sw      TESTNUM, 0(t5);                                         \
        ecall

#define RVTEST_FAIL                                                     \
        fence;                                                          \
1:      beqz    TESTNUM, 1b;                                            \
        sll     TESTNUM, TESTNUM, 1;                                    \
        or      TESTNUM, TESTNUM, 1;                                    \
        li      t5, TOHOST_ADDR;                                        \
        sw      TESTNUM, 0(t5);                                         \
        ecall

#define EXTRA_DATA

#define RVTEST_DATA_BEGIN                                               \
        EXTRA_DATA                                                      \
        .align 4; .global begin_signature; begin_signature:

#define RVTEST_DATA_END .align 4; .global end_signature; end_signature:

#endif
