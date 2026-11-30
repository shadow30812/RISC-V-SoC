// encoding.h -- the RISC-V privileged-architecture constants that the
// riscv-tests rv32ui / rv32um / rv32uc / rv32mi sources use.
//
// Written for this core from the RISC-V Privileged Specification (version
// 20211203); it replaces riscv-test-env's encoding.h, which is not in the
// downloaded copy of riscv-tests (its env/ submodule is empty). Values are
// the spec's field positions and exception codes; names follow the spec and
// riscv-test-env so the unmodified test sources assemble.
#ifndef RISCV_ENCODING_H
#define RISCV_ENCODING_H

// mstatus / sstatus fields
#define MSTATUS_SIE   0x00000002
#define MSTATUS_MIE   0x00000008
#define MSTATUS_SPIE  0x00000020
#define MSTATUS_MPIE  0x00000080
#define MSTATUS_SPP   0x00000100
#define MSTATUS_MPP   0x00001800
#define MSTATUS_FS    0x00006000
#define MSTATUS_MPRV  0x00020000
#define MSTATUS_SUM   0x00040000
#define MSTATUS_MXR   0x00080000
#define MSTATUS_TVM   0x00100000
#define MSTATUS_TW    0x00200000
#define MSTATUS_TSR   0x00400000

#define SSTATUS_SIE   MSTATUS_SIE
#define SSTATUS_SPIE  MSTATUS_SPIE
#define SSTATUS_SPP   MSTATUS_SPP
#define SSTATUS_FS    MSTATUS_FS
#define SSTATUS_SUM   MSTATUS_SUM
#define SSTATUS_MXR   MSTATUS_MXR
#define SSTATUS_UXL   0  // RV64 only; never used on RV32

// privilege levels
#define PRV_U 0
#define PRV_S 1
#define PRV_M 3

// mip / mie bits
#define MIP_SSIP (1 << 1)
#define MIP_MSIP (1 << 3)
#define MIP_STIP (1 << 5)
#define MIP_MTIP (1 << 7)
#define MIP_SEIP (1 << 9)
#define MIP_MEIP (1 << 11)

// satp (RV32): MODE is bit 31
#define SATP_MODE      0x80000000
#define SATP_MODE_OFF  0
#define SATP_MODE_SV32 1
#define SATP_MODE_SV39 8

// PMP configuration bits
#define PMP_R     0x01
#define PMP_W     0x02
#define PMP_X     0x04
#define PMP_A     0x18
#define PMP_TOR   0x08
#define PMP_NA4   0x10
#define PMP_NAPOT 0x18

// debug trigger match control (mcontrol)
#define MCONTROL_LOAD    (1 << 0)
#define MCONTROL_STORE   (1 << 1)
#define MCONTROL_EXECUTE (1 << 2)
#define MCONTROL_U       (1 << 3)
#define MCONTROL_S       (1 << 4)
#define MCONTROL_M       (1 << 6)

// synchronous exception codes (mcause with bit 31 clear)
#define CAUSE_MISALIGNED_FETCH    0x0
#define CAUSE_FETCH_ACCESS        0x1
#define CAUSE_ILLEGAL_INSTRUCTION 0x2
#define CAUSE_BREAKPOINT          0x3
#define CAUSE_MISALIGNED_LOAD     0x4
#define CAUSE_LOAD_ACCESS         0x5
#define CAUSE_MISALIGNED_STORE    0x6
#define CAUSE_STORE_ACCESS        0x7
#define CAUSE_USER_ECALL          0x8
#define CAUSE_SUPERVISOR_ECALL    0x9
#define CAUSE_VIRTUAL_SUPERVISOR_ECALL 0xa
#define CAUSE_MACHINE_ECALL       0xb
#define CAUSE_FETCH_PAGE_FAULT    0xc
#define CAUSE_LOAD_PAGE_FAULT     0xd
#define CAUSE_STORE_PAGE_FAULT    0xf

// interrupt codes (mcause with bit 31 set)
#define IRQ_M_SOFT  3
#define IRQ_M_TIMER 7
#define IRQ_M_EXT   11

#endif
