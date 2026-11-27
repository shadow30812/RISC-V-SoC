// riscv_test.h -- machine-mode riscv-tests environment for the v2.0 core
// (TRAP_MODE "precise").
//
// A re-implementation of riscv-test-env's "p" environment (physical memory,
// trap vector, ECALL-based pass / fail), which is not in the downloaded copy
// of riscv-tests (its env/ submodule is empty). It follows the same
// structure, so the unmodified rv32ui / rv32um / rv32uc / rv32mi sources run
// on it:
//   - _start jumps over trap_vector to reset_vector;
//   - reset_vector clears the registers, parks every hart but 0, probes the
//     optional CSRs (satp, pmp, medeleg / mideleg) under a temporary mtvec so
//     that the traps they raise on this core are skipped, installs
//     trap_vector, clears mstatus and enters the test with MRET;
//   - trap_vector ends the test on an ECALL (RVTEST_PASS / RVTEST_FAIL),
//     jumps to the test's own mtvec_handler if it defines one, and otherwise
//     fails with TESTNUM | 1337.
// Differences from riscv-test-env, imposed by this core's platform:
//   - the result goes to the TOHOST MMIO register of tests/tb_core.v
//     (0x8000_1000) instead of a .tohost memory section; the hart then spins
//     on "j ." (0x0000006F), which ends the simulation;
//   - the test runs in M-mode (the core has no U- or S-mode: mstatus.MPP is
//     hard-wired to M, so the final MRET returns to M-mode).
// Result convention (the riscv-tests HTIF convention):
//   pass: TOHOST = 1
//   fail: TOHOST = (TESTNUM << 1) | 1   (TESTNUM = gp = the failing case)
#ifndef _ENV_PHYSICAL_SINGLE_CORE_H
#define _ENV_PHYSICAL_SINGLE_CORE_H

#include "encoding.h"

#define TOHOST_ADDR 0x80001000

//-----------------------------------------------------------------------
// Begin Macro
//-----------------------------------------------------------------------

// Each variant is defined in full (not as an alias): the test sources
// #undef one and redefine it as another (e.g. RVTEST_RV64U as RVTEST_RV32U)
#define RVTEST_RV64U .macro init; .endm
#define RVTEST_RV64UF .macro init; .endm
#define RVTEST_RV64UV .macro init; .endm
#define RVTEST_RV32U .macro init; .endm
#define RVTEST_RV32UF .macro init; .endm
#define RVTEST_RV32UV .macro init; .endm
#define RVTEST_RV64M .macro init; RVTEST_ENABLE_MACHINE; .endm
#define RVTEST_RV32M .macro init; RVTEST_ENABLE_MACHINE; .endm
#define RVTEST_RV64S .macro init; RVTEST_ENABLE_MACHINE; .endm
#define RVTEST_RV32S .macro init; RVTEST_ENABLE_MACHINE; .endm

#define RVTEST_ENABLE_MACHINE                                           \
  li a0, MSTATUS_MPP & (MSTATUS_MPP >> 1);                              \
  csrs mstatus, a0;

#define INIT_XREG                                                       \
  li x1, 0;  li x2, 0;  li x3, 0;  li x4, 0;  li x5, 0;  li x6, 0;      \
  li x7, 0;  li x8, 0;  li x9, 0;  li x10, 0; li x11, 0; li x12, 0;     \
  li x13, 0; li x14, 0; li x15, 0; li x16, 0; li x17, 0; li x18, 0;     \
  li x19, 0; li x20, 0; li x21, 0; li x22, 0; li x23, 0; li x24, 0;     \
  li x25, 0; li x26, 0; li x27, 0; li x28, 0; li x29, 0; li x30, 0;     \
  li x31, 0;

#define RISCV_MULTICORE_DISABLE                                         \
  csrr a0, mhartid;                                                     \
  1: bnez a0, 1b

// Probe an optional CSR: the access traps on this core, and the temporary
// mtvec (the next aligned instruction) skips it
#define INIT_SATP                                                       \
  la t0, 1f;                                                            \
  csrw mtvec, t0;                                                       \
  csrwi satp, 0;                                                        \
  .align 2;                                                             \
1:

#define INIT_PMP                                                        \
  la t0, 1f;                                                            \
  csrw mtvec, t0;                                                       \
  li t0, -1;                                                            \
  csrw pmpaddr0, t0;                                                    \
  li t0, PMP_NAPOT | PMP_R | PMP_W | PMP_X;                             \
  csrw pmpcfg0, t0;                                                     \
  .align 2;                                                             \
1:

#define DELEGATE_NO_TRAPS                                               \
  csrwi mie, 0;                                                         \
  la t0, 1f;                                                            \
  csrw mtvec, t0;                                                       \
  csrwi medeleg, 0;                                                     \
  csrwi mideleg, 0;                                                     \
  .align 2;                                                             \
1:

#define EXTRA_TVEC_USER
#define EXTRA_TVEC_MACHINE
#define EXTRA_INIT
#define EXTRA_INIT_TIMER
#define INTERRUPT_HANDLER j other_exception

#define RVTEST_CODE_BEGIN                                               \
        .section .text.init;                                            \
        .align  6;                                                      \
        .weak mtvec_handler;                                            \
        .globl _start;                                                  \
_start:                                                                 \
        /* reset vector */                                              \
        j reset_vector;                                                 \
        .align 2;                                                       \
trap_vector:                                                            \
        /* test whether the test came from pass/fail */                 \
        csrr t5, mcause;                                                \
        li t6, CAUSE_USER_ECALL;                                        \
        beq t5, t6, write_tohost;                                       \
        li t6, CAUSE_SUPERVISOR_ECALL;                                  \
        beq t5, t6, write_tohost;                                       \
        li t6, CAUSE_MACHINE_ECALL;                                     \
        beq t5, t6, write_tohost;                                       \
        /* if an mtvec_handler is defined, jump to it */                \
        la t5, mtvec_handler;                                           \
        beqz t5, 1f;                                                    \
        jr t5;                                                          \
        /* was it an interrupt or an exception? */                      \
  1:    csrr t5, mcause;                                                \
        bgez t5, handle_exception;                                      \
        INTERRUPT_HANDLER;                                              \
handle_exception:                                                       \
        /* we don't know how to handle whatever the exception was */    \
  other_exception:                                                      \
        /* some unhandlable exception occurred */                       \
  1:    ori TESTNUM, TESTNUM, 1337;                                     \
  write_tohost:                                                         \
        li t5, TOHOST_ADDR;                                             \
        sw TESTNUM, 0(t5);                                              \
  2:    j 2b;                                                           \
reset_vector:                                                           \
        INIT_XREG;                                                      \
        RISCV_MULTICORE_DISABLE;                                        \
        INIT_SATP;                                                      \
        INIT_PMP;                                                       \
        DELEGATE_NO_TRAPS;                                              \
        li TESTNUM, 0;                                                  \
        la t0, trap_vector;                                             \
        csrw mtvec, t0;                                                 \
        csrwi mstatus, 0;                                               \
        init;                                                           \
        EXTRA_INIT;                                                     \
        EXTRA_INIT_TIMER;                                               \
        la t0, 1f;                                                      \
        csrw mepc, t0;                                                  \
        csrr a0, mhartid;                                               \
        mret;                                                           \
1:

//-----------------------------------------------------------------------
// End Macro
//-----------------------------------------------------------------------

#define RVTEST_CODE_END                                                 \
        unimp

//-----------------------------------------------------------------------
// Pass/Fail Macro
//-----------------------------------------------------------------------

#define RVTEST_PASS                                                     \
        fence;                                                          \
        li TESTNUM, 1;                                                  \
        li a7, 93;                                                      \
        li a0, 0;                                                       \
        ecall

#define TESTNUM gp
#define RVTEST_FAIL                                                     \
        fence;                                                          \
1:      beqz TESTNUM, 1b;                                               \
        sll TESTNUM, TESTNUM, 1;                                        \
        or TESTNUM, TESTNUM, 1;                                         \
        li a7, 93;                                                      \
        addi a0, TESTNUM, 0;                                            \
        ecall

//-----------------------------------------------------------------------
// Data Section Macro
//-----------------------------------------------------------------------

#define EXTRA_DATA

#define RVTEST_DATA_BEGIN                                               \
        EXTRA_DATA                                                      \
        .align 4; .global begin_signature; begin_signature:

#define RVTEST_DATA_END .align 4; .global end_signature; end_signature:

#endif
