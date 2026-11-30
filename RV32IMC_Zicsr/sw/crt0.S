// Start-up code for C firmware on the RV32I core.
//
// Reset PC is 0. The data image is already in data RAM ($readmemh), so the
// only run-time set-up is gp, sp and a .bss clear (data RAM resets to zero in
// simulation, but firmware must not depend on it). main's return value is
// reported with the riscv-tests HTIF convention:
//   TOHOST = 1             main returned 0 (pass)
//   TOHOST = (n << 1) | 1  main returned n != 0 (fail code n)
//
// Halt-mode cores (v1.1, rv32im): ECALL then stops the hart.
//
// Precise-mode cores (built with -DTRAPS, by sw/build_fw.py for the zicsr*
// configurations): mtvec points at trap_entry, which saves the 16 caller-saved
// registers (ra, t0-t6, a0-a7) on the stack, calls
//     uint32_t trap_handler(uint32_t mcause, uint32_t mepc, uint32_t mtval)
// (C calling convention: the callee-saved registers are preserved by the
// handler itself), writes its return value to mepc, restores and MRETs. The
// default handler (weak, in sw/lib/rt.c) ends the program with fail code
// 100 + mcause for any trap. _exit reports through TOHOST, disables
// interrupts and spins on "j ." (the end-of-run loop tb_core.v detects):
// ECALL would trap here.
        .section .text.init
        .globl  _start
_start:
        .option push
        .option norelax
        la      gp, __global_pointer$
        .option pop
        la      sp, __stack_top
#ifdef TRAPS
        la      t0, trap_entry
        csrw    mtvec, t0
#endif
        la      t0, __bss_start
        la      t1, __bss_end
1:      bgeu    t0, t1, 2f
        sw      zero, 0(t0)
        addi    t0, t0, 4
        j       1b
2:      call    main
        .globl  _exit
_exit:                          // a0 = exit code
        slli    a0, a0, 1       // (0 << 1) | 1 = 1: pass
        ori     a0, a0, 1
        li      t0, 0x80001000  // TOHOST
        sw      a0, 0(t0)
#ifdef TRAPS
        csrci   mstatus, 8      // MIE = 0
3:      j       3b
#else
        ecall
#endif

#ifdef TRAPS
        .align  2               // mtvec (direct mode) needs a 4-byte aligned base
        .globl  trap_entry
trap_entry:
        addi    sp, sp, -64
        sw      ra, 0(sp)
        sw      t0, 4(sp)
        sw      t1, 8(sp)
        sw      t2, 12(sp)
        sw      a0, 16(sp)
        sw      a1, 20(sp)
        sw      a2, 24(sp)
        sw      a3, 28(sp)
        sw      a4, 32(sp)
        sw      a5, 36(sp)
        sw      a6, 40(sp)
        sw      a7, 44(sp)
        sw      t3, 48(sp)
        sw      t4, 52(sp)
        sw      t5, 56(sp)
        sw      t6, 60(sp)
        csrr    a0, mcause
        csrr    a1, mepc
        csrr    a2, mtval
        call    trap_handler
        csrw    mepc, a0
        lw      ra, 0(sp)
        lw      t0, 4(sp)
        lw      t1, 8(sp)
        lw      t2, 12(sp)
        lw      a0, 16(sp)
        lw      a1, 20(sp)
        lw      a2, 24(sp)
        lw      a3, 28(sp)
        lw      a4, 32(sp)
        lw      a5, 36(sp)
        lw      a6, 40(sp)
        lw      a7, 44(sp)
        lw      t3, 48(sp)
        lw      t4, 52(sp)
        lw      t5, 56(sp)
        lw      t6, 60(sp)
        addi    sp, sp, 64
        mret
#endif
