# RV32IMC_Zicsr v2.0: precise traps, interrupts, CSRs and counters

This document explains how the v2.0 core (`TRAP_MODE = "precise"`) takes
exceptions and interrupts, why it was built this way, what it costs, where
it deviates from the simplest reading of the privileged specification, and
which test covers each part. File references are to `src/` and `tests/`.

## 1. What "precise" means here

A trap is *precise* when, at the moment the handler starts:

1. every instruction older than the trapping one has completed, with all of
   its effects (register writes, stores, MMIO accesses, CSR writes);
2. the trapping instruction and every younger one have had **no**
   architectural effect at all;
3. `mepc` holds the address of the trapping instruction (for an interrupt:
   of the first instruction that has not executed).

The v1.1 core had no traps: ECALL, EBREAK, illegal instructions and
misaligned jump targets *halted* the hart. `TRAP_MODE = "halt"` keeps that
behaviour bit for bit (every v1.1 number is reproduced in that mode); the
precise mode adds the machinery below.

## 2. The commit point is MEM

Every side effect of an instruction in this pipeline happens in MEM or WB:
stores and MMIO accesses in MEM, register writes in WB. Nothing in IF, ID or
EX changes architectural state (branch-predictor updates are not
architectural). So MEM is the last point at which an instruction can still
be cancelled without undoing anything; `csr.v` decides there.

- An instruction that will trap carries an exception flag, a cause and an
  `mtval` value from the stage that detected the problem down to MEM. Each
  stage that detects an exception also suppresses that instruction's own
  effects (`issue = 0` in decode, `ex_mem_read/write/reg_write` forced low
  in execute).
- When it reaches MEM (and MEM is not stalled), `csr.v` writes `mepc`,
  `mcause`, `mtval`, `mstatus.MPIE <= MIE`, `MIE <= 0`, and raises
  `redirect` with the handler address. `redirect` flushes IF/ID, ID/EX and
  EX/MEM in the same cycle, so the younger instructions behind it never
  reach MEM.
- MRET is handled at the same point (`mret_now`): `MIE <= MPIE`, `MPIE <= 1`,
  redirect to `mepc`.

**Alternatives considered.**

| Option | Why not |
| --- | --- |
| Commit in WB | One more stage of cancellable state: stores and MMIO already happen in MEM, so they would need a store buffer that WB releases. More logic for no benefit. |
| Imprecise traps (take the trap where it is detected) | Firmware could not resume after a trap (ECALL as a system call, skipping an illegal instruction), and riscv-tests' `rv32mi` suite requires precise `mepc`. |
| Reorder buffer | The pipeline is in order, so it already retires in order; a ROB would add area and nothing else. |

**Cost.** One exception flag, a 4-bit cause and a 32-bit `mtval` per
pipeline register; the redirect path into fetch, which has priority over
everything including a stall (`fetch.v`).

## 3. Exception sources

| Detected in | Exception | mcause | mtval |
| --- | --- | --- | --- |
| ID (`decode.v`) | illegal instruction (any unimplemented encoding, an unknown or read-only CSR written, a reserved compressed encoding) | 2 | the instruction (16-bit encoding for a compressed one, `if_id_cinst`) |
| ID | EBREAK / C.EBREAK | 3 | its PC |
| ID | ECALL | 11 | 0 |
| ID | taken jump or branch to a target that is not 4-byte aligned (without C only: with C every target is 2-byte aligned, since JALR clears bit 0 and branch / JAL offsets are even) | 0 | the target |
| EX (`execute.v`) | misaligned load / store (`mis_exc`) | 4 / 6 | the address |
| MEM (`memory.v`, `csr.v`) | MMIO bus error (`mmio_err` with `mmio_ready`) | 5 / 7 | the address |

**The bus error is the one late case.** The access completes in MEM before
the core knows it failed, so the trap cannot be taken in that cycle. Instead
`memory.v` raises `mem_fault`; the faulting load does not write `rd`; and
`csr.v` sets `fault_pending` for one cycle, during which the younger
instruction then in MEM is squashed (no memory access, no register write) and
the trap is taken with `mepc` = the faulting instruction's PC (`fault_pc`).
Test: `tests/programs/v2_bus_error.s` (loads and stores into the
0x8000_2000 ERR window of `tb_core.v`), mutant `bus_err_cause_swap`.

## 4. Interrupts: tagged in ID

Interrupts are attached to an *instruction*, not to a cycle. When an
enabled interrupt is pending (`irq_pend_en = mstatus.MIE && |(mip & mie)`)
and no CSR instruction or MRET is in EX or MEM (`csr_in_flight`: one of
them could still change `mstatus` or `mie`), the next instruction to leave
ID is tagged as interrupted instead of executing (`irq_tag` in
`decode.v`). It travels to MEM like an excepting instruction and the trap
is taken there with `mepc` = its PC.

**The window right after an enabling write (finding T3).** Holding the tag
off is not enough on its own. The privileged specification (3.1.9)
requires the interrupt conditions to be evaluated *immediately* after an
explicit write to `mstatus` or `mie`, so in

    csrrsi x0, mstatus, 8      // MIE = 1
    csrrci x0, mstatus, 8      // MIE = 0

a pending interrupt must be taken at the `csrrci`. With only the hold-off,
the `csrrci` passed through ID while the `csrrsi` was still in flight (not
tagged); by the time the `csrrsi` committed, the `csrrci` was itself in
flight, so the following instruction was not tagged either, and then MIE
was 0 again. The window never opened. `sw/lib/csr.h` `wait_while_eq()`
compiles to exactly this pair around its WFI (WFI wakes, MIE is set and
cleared, WFI wakes again at once because the interrupt is still pending),
and `irqtest.c` spun there until the cycle limit. Fix: while an interrupt
input is high and a CSR instruction or MRET is in flight, the instruction
in ID waits (`irq_wait` in `decode.v`, a stall like WFI's) until it has
committed, then is tagged or not according to the new `mstatus` / `mie`.

- Cost: at most 2 cycles (plus any MEM stall of the CSR instruction), and
  only while an interrupt line is high, i.e. never in code that runs
  without pending interrupts. Charged to the `trap` counter.
- Why "an interrupt line is high" and not "an enabled interrupt is
  pending": a write to `mie` can enable an interrupt that `mie & mip`
  does not show yet.
- Alternative: flush and refetch after every write to `mstatus` / `mie`
  (several cores do this). Costs 3 cycles on every such write whether or
  not anything is pending, and needs a redirect from MEM for a non-trap
  instruction.
- Test: `tests/programs/v2_irq_window.s` (both an `mstatus` window and a
  `mie` window; each must take its interrupt with `mepc` = the disabling
  instruction), mutant `irq_window_missed` (the old behaviour), detected
  only by that test: random_v2 never generates the pair.

Why this is precise: every instruction older than the tagged one is ahead
of it in the pipeline and completes normally before it reaches MEM; the
tagged one has no effects (`issue = 0`); everything younger is flushed by
the redirect.

Consequences, all deliberate:

- **An MMIO access in progress is never interrupted.** The access is older
  than the tagged instruction, so it completes first. (Interrupting it
  would require either aborting a bus transaction or replaying an MMIO
  read, which can have side effects.)
- **A divide in progress delays the interrupt.** The divider occupies EX for
  up to 36 cycles and the tagged instruction waits behind it. Measured by
  `tests/irq_latency.py`: the worst case from "takeable" to the first
  handler instruction is 32 cycles on the M configurations, against 15
  without M (table in §8).
- **Priority** when several are pending: external (11) > software (3) >
  timer (7), the specification's order. Test:
  `tests/programs/v2_irq_priority.s`, mutant `irq_priority`.
- **Vectored mode** (`mtvec.MODE = 1`): interrupts go to BASE + 4 × cause,
  exceptions to BASE. Test: `v2_wfi_vectored.s`, mutant `mtvec_vector_all`.

**Deviation: no re-check at MEM.** Once an instruction is tagged, the trap
is taken even if the interrupt input drops before the instruction reaches
MEM (two or three cycles later). The handler then finds `mip` clear. Level-
sensitive sources in this design (CLINT `msip`, `mtime >= mtimecmp`,
`EXT_IRQ`) only drop when software clears them, and software cannot run
during those cycles, so this cannot happen with the sources used here; a
source that deasserts on its own would see a spurious entry, which a
handler must tolerate anyway (the specification allows interrupts to be
taken late). The alternative (re-check at MEM and replay the instruction if
the interrupt is gone) needs a replay path from MEM, which nothing else in
the core needs.

**Alternative considered: sample interrupts at MEM.** Taking the interrupt
on whatever instruction is in MEM would interrupt an MMIO access in
progress and would need that instruction to be cancelled after it may
already have touched the bus. Tagging in ID avoids both.

### WFI

WFI waits in ID (`wfi_stall`) until any interrupt is pending in
`mip & mie`, regardless of `mstatus.MIE` (the specification's wake-up
condition), then completes as a no-op. WFI itself is never tagged, so an
interrupt taken at a WFI has `mepc` = the instruction after it. The
WFI-sleep cycles are counted by `mhpmcounter10`. Tests:
`v2_wfi_vectored.s` (124 cycles in WFI confirmed), `sw/tests/irqtest.c`;
mutant control `wfi_as_nop` (a WFI that does not wait is architecturally
invisible to a correct wait loop, so no test can kill it, as intended).

**Firmware rule (found the hard way).** `while (!flag) wfi();` can lose a
wake-up: an interrupt between the test and the WFI is handled, the WFI then
sleeps with nothing left to wake it. `sw/lib/csr.h` `wait_while_eq()`
tests the flag with `mstatus.MIE` cleared and executes WFI still disabled
(WFI wakes on a pending interrupt even with MIE = 0), then re-enables.
An early `irqtest.c` hung on exactly this race.

## 5. CSR instructions

CSR reads and writes happen in MEM, at the commit point. The old value
reaches `rd` through the load-data path of `memory.v`, so for forwarding a
CSR read is a *late* result exactly like a load (`id_ex_late`), and the
load-use interlock covers it. The write happens in the same cycle, after
the instruction is known not to trap.

- Unknown CSR, or a write to a read-only one: illegal instruction (cause 2),
  detected in ID by `csr_map` (`csr.v`). Test: riscv-tests `rv32mi-csr` /
  `illegal`, mutant `csr_ro_writable`.
- Serialisation: an instruction behind a CSR write sees the new value
  (it reads the CSR later, in MEM). Interrupt tagging is held off while a
  CSR instruction or MRET is in EX or MEM (`csr_in_flight`), so an
  instruction that clears `mstatus.MIE` really prevents the next
  instruction from being interrupted; and, while an interrupt is pending,
  the next instruction waits in ID for the CSR instruction to commit
  (`irq_wait`, §4), so one that sets it really lets the next one be
  interrupted.

## 6. Counters

`mcycle`, `minstret` and `mhpmcounter3..11` (`EN_PERF = 1`). Every cycle
in which no instruction retires is charged to exactly **one** cause by a
fixed priority (`perf_cause` in `rv32i_core.v`):

| counter | cause |
| --- | --- |
| mhpmcounter3 | I-cache miss (fetch bubble) |
| mhpmcounter4 | D-cache miss (MEM stall, RAM address) |
| mhpmcounter5 | MMIO wait (MEM stall, MMIO address) |
| mhpmcounter6 | late-result (load / CSR / multiply) use or branch-operand interlock |
| mhpmcounter7 | branch / jump mispredict flush |
| mhpmcounter8 | divider busy |
| mhpmcounter9 | trap entry, MRET, bus-error squash |
| mhpmcounter10 | WFI sleep |
| mhpmcounter11 | other (reset fill, halt drain) |

So `mcycle = minstret + Σ mhpmcounter3..11` holds exactly, and
`tests/tb_core.v` checks `retire + popcount(perf_cause) == 1` in every
cycle of every simulation. This identity turns CoreMark from one number
into an explanation (`sw/coremark/coremark_run.py`, CPI stack).

**Counter rule for `mcountinhibit` (finding F1, `docs/v2_findings.md`).**
An instruction that writes `mcountinhibit` is counted under the value it
writes (`inhibit_now` in `csr.v`), as Spike does. This keeps the identity
exact even across inhibit writes, and lets firmware take a consistent
snapshot of all counters: stop them all, read them one by one, restart
(used by the CoreMark port).

## 7. Choices that only affect configuration and tests

- **Zicsr only exists in precise mode.** There is no "halt mode with CSRs"
  configuration: CSRs without traps would leave illegal-CSR accesses with
  nowhere to go. The five tested configurations are `rv32i`, `rv32im`
  (halt), `zicsr`, `zicsr_m`, `zicsr_mc` (precise).
- **Branch-resolution counts (`B` in `.exp`) are a halt-mode check.** In
  precise mode a trap can cancel a branch that ID has already resolved, and
  the ISS does not model resolutions, so lockstep does not compare them and
  no precise-mode program uses `B`.
- **`rv32uc-rvc` runs in a Harvard variant** (`sw/riscv-tests/harvard/rvc.S`):
  the upstream test loads data from its own `.text`, which a Harvard core
  cannot read; the variant moves that data to `.data` and is otherwise
  unchanged.

## 8. Measured

Interrupt latency (`tests/irq_latency.py`, cycles, min / mean / max; 749 to
2,246 interrupts per row; definitions in the script):

| config | workload | takeable → trap | trap → handler fetch | takeable → first handler instruction retires | MRET → next retire |
| --- | --- | --- | --- | --- | --- |
| zicsr | busy loop | 2 / 2.35 / 7 | 1 | 6 / 7.43 / 15 | 4 / 4.07 / 8 |
| zicsr_m | busy loop with MUL / DIV | 2 / 7.32 / 24 | 1 | 6 / 12.37 / 32 | 4 / 9.7 / 26 |
| zicsr_mc | same, compressed | 2 / 7.0 / 23 | 1 | 6 / 12.03 / 29 | 4 / 9.49 / 26 |
| all | WFI sleep | 2 / 2.98 / 7 | 1 | 6 / 8.02 / 11 | 4 |

The 6-cycle minimum is 2 cycles for the tagged instruction to reach MEM, one
for the redirect to reach fetch and 3 for the first handler instruction to
travel IF → MEM. The first entry into a cold handler adds the I-cache miss
(14–22 cycles). The MRET maximum includes the resumed instruction's own
latency (a divide that has to run again).

## 9. Verification map

| Mechanism | Directed test (`tests/programs/`) | Other coverage | Mutants (`tests/mutation_check.py`) |
| --- | --- | --- | --- |
| exception causes, mepc, mtval | `v2_trap_exceptions` (and every trap test for mepc) | riscv-tests `rv32mi`, random_v2 | `mepc_next_pc`, `mis_cause_swap` |
| MRET, MIE / MPIE | `v2_irq_priority`, `v2_wfi_vectored` | rv32mi | `mret_no_mie_restore` |
| interrupts, priority, enable, mcause bit 31 | `v2_irq_priority`, `v2_mmio_irq`, `v2_wfi_vectored` | random_v2 (about 2,000 interrupts per 200 programs), `irqtest.c` | `irq_ignores_mie`, `irq_priority`, `mcause_no_int_bit` |
| one-instruction MIE / mie window (T3) | `v2_irq_window` | `irqtest.c` (`wait_while_eq`) | `irq_window_missed` |
| vectored mtvec, WFI | `v2_wfi_vectored` | `irqtest.c` | `mtvec_vector_all`, control `wfi_as_nop` |
| bus errors | `v2_bus_error` | | `bus_err_cause_swap` |
| CSR legality | `v2_trap_exceptions` | rv32mi `csr`, `illegal` | `csr_ro_writable` |
| counters, inhibit | `v2_csr_counters` | identity checked every cycle | `minstret_ignores_inhibit` |
| divide abort on trap | `v2_div_abort` | | `div_no_abort` |
| compressed traps (mepc bit 1, 16-bit mtval, reserved encodings) | `v2_rvc_fetch` | rv32uc, random_v2 C streams | `mepc_drop_bit1`, `cillegal_tval_zero`, `clwsp_rd0_legal` |

Every directed run in a precise configuration is also lockstep-compared
with the reference ISS (`tests/iss.py`): register writes, stores, trap
entries (with the instruction count at which each interrupt was taken)
and the retired-instruction count must match.
