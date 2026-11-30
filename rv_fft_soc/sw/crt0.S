// Start-up code for rv_fft_soc firmware (RV32I v1.1 core).
//
// As deps/rv32imc_zicsr/sw/crt0.S (gp, sp, .bss clear, main), but the result goes to
// TIMER.TEST, the SoC's test-signature register (docs/memory_map.md 8.1):
//   main returns 0                         -> TEST = 0x600D_C0DE (PASS)
//   main returns (code << 16) | index != 0 -> TEST = 0xFA00_0000 | that (FAIL)
// then ECALL halts the hart (cause 11).
//
// Precise-mode cores (v2 / v2m / v2mc, built with -DTRAPS: scripts/soclib.py
// CORES): mtvec points at trap_entry, which saves the 16 caller-saved
// registers, calls
//     uint32_t trap_handler(uint32_t mcause, uint32_t mepc, uint32_t mtval)
// and resumes at its return value (as deps/rv32imc_zicsr/sw/crt0.S). The default
// handler (weak, sw/lib/soc_rt.c) ends the run with a FAIL signature for any
// trap. After the signature _exit disables interrupts and spins on "j .":
// an ECALL there would trap, not halt.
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
_exit:                          // a0 = 0 or (code << 16) | index
        li      t0, 0x8004001C  // TIMER.TEST
        bnez    a0, 3f
        li      t1, 0x600DC0DE
        j       4f
3:      li      t1, 0x00FFFFFF
        and     t1, a0, t1
        li      t2, 0xFA000000
        or      t1, t1, t2
4:      sw      t1, 0(t0)
#ifdef TRAPS
        csrci   mstatus, 8      // MIE = 0
5:      j       5b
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
