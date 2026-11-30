# RV32IMC_Zicsr v2.0: findings log

Defects and specification decisions found while verifying the v2.0 core
(TRAP_MODE "precise", Zicsr, M). Each entry: how it was found, what was wrong
or undecided, the decision and why, and the test that now covers it.

## F1. An instruction that writes mcountinhibit: is it counted?

- **Found by:** directed test `tests/programs/v2_csr_counters.s` (lockstep
  with iss.py). Reading minstret right after `csrrw x0, mcountinhibit, -1`
  gave 30 on the RTL and 29 on the ISS; the random generator never wrote
  mcountinhibit, and riscv-tests do not test it.
- **Question:** the privileged specification says when a write *to minstret*
  replaces that instruction's increment, but not whether the instruction that
  *sets* mcountinhibit.IR is still counted.
- **Before:** csr.v incremented minstret / mcycle under the old mcountinhibit
  (the write lands at the end of the cycle), so the writing instruction was
  counted.
- **Decision:** count it under the value being written (`inhibit_now` in
  csr.v), as Spike does (its counters check mcountinhibit after the
  instruction executes) and as iss.py already did. This is the same rule as
  a write to minstret itself: the CSR write decides that instruction's
  counting. Cost: one 12-bit mux on the increment enables.
- **Invariant kept:** mcycle = minstret + mhpmcounter3..11 still holds
  exactly, because all counters use the same effective inhibit
  (checked in software by the same test, with every counter stopped).
- **Covered by:** `v2_csr_counters` (x29 / x28 checks and lockstep), mutant
  `minstret_ignores_inhibit` in `tests/mutation_check.py`.

## T1. Divider abort was not exercised (test gap, not an RTL bug)

- **Found by:** mutant `div_no_abort` (the divider ignores `abort`) survived
  random_v2, riscv-tests and the first version of
  `tests/programs/v2_div_abort.s`.
- **Why:** an abort only matters when a *new* division reaches EX while the
  flushed one is still iterating, and in the first pass of the test the
  instructions behind the faulting load were still being fetched (I-cache
  misses), so the division was never in EX when the trap was taken. Cycle
  counts of the mutant and the real design were identical, which showed it.
- **Fix (test):** the body runs twice (the second pass is cache-warm) and the
  trap handler begins with its own division (7 / 7), which would receive the
  flushed division's quotient if the abort were ignored. The mutant is now
  detected by this test alone.
- **Lesson:** a directed test of a timing-dependent mechanism must check that
  the mechanism actually fired (here: compare cycle counts against a mutant).

## T2. The multiply interlock was not exercised by its directed test (test gap)

- **Found by:** mutant `mul_not_late` (decode.v no longer marks a MUL as a
  late result, so the instruction after it is not held) was detected by
  random_v2 and riscv-tests but not by `tests/programs/v2_m_corners.s`,
  whose last block claims to check exactly this case (`mul x5, ...;
  add x6, x5, x5`, a MUL feeding a branch, a MUL / DIVU feeding an address).
- **Why:** the same cause as T1. The I-cache has one-word lines, so in code
  that runs once every fetch is a miss, and hazard.v flushes EX on an I-cache
  stall: a bubble always separated the MUL from its consumer, and the
  forwarding path covered the result. The RTL traces of the mutant and the
  real design were identical at those PCs.
- **Fix (test):** `tests/gen_m_corners.py` now runs the late-result block
  twice (loop on x20, results cleared at the start of each pass); the second,
  warm pass issues each MUL / DIVU and its consumer back to back. The mutant
  is now detected by the directed suite (1 of 8 directed programs, plus 4/20
  random and 4/62 riscv-tests).
- **Lesson (repeat of T1):** with one-word I-cache lines, any directed test
  of back-to-back behaviour must run its block at least twice.

## T3. A one-instruction interrupt window never took the interrupt (RTL bug)

- **Found by:** `sw/tests/irqtest.c` on every precise configuration: the
  run reached the 2.1 M-cycle limit after one timer interrupt, with
  1.5 M instructions retired in the WFI loop of `wait_while_eq()`
  (`sw/lib/csr.h`). Three such runs per configuration, each 330 s of
  simulation, were what kept the laptop busy for half an hour.
- **Cause:** decode.v did not tag an instruction as interrupted while a
  CSR instruction or MRET was in EX or MEM (`csr_in_flight`, correct: it
  might disable the interrupt). GCC placed `csrs mstatus, MIE` directly
  before `csrc mstatus, MIE`: the `csrc` left ID while the `csrs` was in
  flight, and the instruction after it left ID while the `csrc` was in
  flight. MIE was 1 for two cycles and no instruction could be tagged in
  them. WFI (which wakes on `mip & mie` whatever MIE says) returned at once,
  and the loop repeated forever. The privileged specification (3.1.9)
  requires the interrupt conditions to be evaluated immediately after an
  explicit write to `mstatus` or `mie`, so this is a real bug, not a
  firmware rule.
- **Fix (RTL):** `irq_wait` in decode.v. While an interrupt line is high
  and a CSR instruction or MRET is in flight, the instruction in ID waits
  (like WFI) until it has committed. Cost: at most 2 cycles, only while an
  interrupt is pending. Alternatives and reasoning: `docs/trap_design.md`
  §4.
- **Tests:** `tests/programs/v2_irq_window.s` (an `mstatus` window and a
  `mie` window, warm second pass, mepc must be the disabling instruction);
  mutant `irq_window_missed` restores the old behaviour and is detected by
  that program only (random_v2 0/20, riscv-tests 0/62).
- **Lesson:** the random generator only produces CSR writes in isolation;
  a directed test is needed for every interaction the specification
  defines between consecutive instructions.

## T4. irqtest's illegal instruction was ambiguous (firmware bug)

- **Found by:** after the T3 fix, irqtest on `zicsr` looped on an illegal
  instruction trap at the same PC.
- **Cause:** the test raised a 32-bit illegal instruction with
  `.word 0x00000000`. The handler takes the length from `mtval` (bits 1:0 =
  11 means 32-bit). `mtval` was the instruction, 0, so the handler decided
  16-bit and returned to `mepc + 2`; without C, `mepc` bit 1 always reads 0
  (IALIGN = 32), so MRET returned to the same instruction. With C,
  `0x00000000` is two 16-bit C.UNIMPs, which broke the count check
  instead.
- **Fix (firmware):** the 32-bit illegal word is `0xFFFFFFFF` (bits 1:0 =
  11 on every configuration). irqtest passes on all precise configurations.
- **Also added:** `v2_rvc_fetch` now includes the reserved encoding C.LWSP
  with rd = x0 (`0x4002`); mutant `clwsp_rd0_legal` (which accepts it) had
  been the only undetected functional C mutant and is now detected by that
  program.
- **Harness fix:** `tests/lockstep.py` runs a first ISS pass only to
  estimate the cycle budget; for a program that waits for interrupts the
  ISS (which has no interrupt sources) never finishes, and it spent
  5 M Python steps there. The estimate pass is now limited to 1 M steps.
  The default parallel job count of every script is now 4 (was 8, or the
  number of CPUs in run_tests.py).

## T5. irqtest raced with its own last timer tick (firmware bug)

- **Found by:** the full regression after T3 / T4: irqtest on `zicsr_mc`
  passed in 5 of 6 MMIO timing modes and hung in `wait1` (timeout in the
  WFI loop). Reproduced identically by the Verilator build of tb_core.v.
- **Cause:** step 2 ends with `rearm = 0; t1 = ticks; wait_while_eq(&ticks,
  t1);`. In that one mode the last timer interrupt arrived exactly between
  the store to `rearm` and the load of `ticks` (the trace shows mepc = the
  load). The handler, seeing `rearm = 0`, switched the timer off and counted
  the tick, the load then included it in `t1`, and the wait for one more
  tick could never end. The other modes shift the timing by a few cycles.
- **Fix (firmware):** interrupts are disabled before `rearm = 0` and the
  sample, so the pending tick is taken in `wait_while_eq()`'s WFI loop.
- **Lesson:** running every program in several bus timing modes is what
  exposes races like this one; a single timing would have passed.

## T6. The bench ended a run on a halt loop that was later squashed (bench bug)

- **Found by:** the full regression of the non-default I-cache geometries
  (F3). With 4- or 8-word lines, `random_v2` seed 2026 (`zicsr_m`) and seed
  2148 (`zicsr_mc`), both in `wait3`, failed: RTL instret 417, ISS 418. The
  RVFI trace showed the RTL never committing the program's last instruction,
  `csrrci mstatus, 8`, which follows the trap handler's MRET.
- **Cause:** tb_core.v ended the run when the halt loop `jal x0, <self>`
  *resolved in ID*, then drained 20 cycles. In these programs the
  instruction before the end, a store to the bus-error window, traps at the
  commit point. With multi-word lines the halt loop is already in the
  cache, so it reached ID and resolved while the store was still on its way
  to its access fault. The bench took that wrong-path loop as the end of
  the run. The trap then squashed it, the handler ran, and the 20 drain
  cycles ran out just as the `csrrci` after the MRET was committing. With
  one-word lines the halt loop misses in the cache and arrives only after
  the trap, so the race could not happen. The RTL was correct: the cycle
  monitor shows the `csrrci` committing on the bench's last edge.
- **Fix (bench):** a redirect at the commit point (trap entry or MRET)
  before the halt loop has itself committed cancels the end of the run.
  The drain is now "20 consecutive cycles with the end flag set", which
  ends on exactly the same edge as before when nothing cancels it. So
  every existing run's cycle counts are unchanged, and only a run with a
  squashed halt loop now goes on to the real one. Both variant geometries
  then pass all 1,000 random programs.
- **Alternative not taken:** detect the end when the halt loop *commits*
  (reaches MEM). That is exact too, but it moves every run's end by two
  cycles and changes every published cycle count for no functional gain.

## F6. riscv-formal: the core assumes a fixed instruction memory (harness, not RTL)

- **Found by:** the first full riscv-formal run. Two things went wrong. The
  branch checks (`insn_beq`, `insn_bge`, `insn_bgeu`) ran into the 1-hour
  limit at depth 20. At a shorter depth (12), `insn_beq` produced a
  counterexample in 17 s: a branch retired at PC 0xe on a core without C,
  with the specification expecting a trap there.
- **Cause (two counterexamples, one root):** in the harness the instruction
  port was a free input in every cycle, so the solver could return a
  *different* word at the same address on a later fetch.
  1. A branch at PC 4 trains the predictor entry for PC 4 (its target traps
     as misaligned). A FENCE is then fetched at PC 4, still predicted taken.
     Decode resolves only control transfers, so fetch follows the stale target.
  2. A JALR at PC 0 trains the entry, and a BEQ is then fetched at PC 0. The
     direction matches the prediction, and for branches only the direction is
     checked (the BTB invariant, F5), so the stale target is used.
  Both need the word at one address to change between fetches. That cannot
  happen in this system: the instruction RAM is loaded at reset and never
  written (no Zifencei; Project 5's DMA writes only the data RAM). The F5
  invariant ("an entry that hits belongs to the instruction that trained
  it") is exactly a fixed-memory argument.
- **Decision:** the harness models the real environment, an arbitrary but
  **fixed** instruction memory (`formal/wrapper.sv`: 2^5 words chosen once by
  the solver with `anyconst`; addresses alias onto them, so jumps anywhere are
  still possible). The RTL is unchanged.
- **Alternative tried and dropped:** making decode correct even when the
  instruction memory changes. Redirecting a predicted-taken non-branch to its
  sequential PC fixes counterexample 1 but not 2. Fixing 2 needs a target
  compare on every taken branch, a 32-bit comparator on the ID-stage resolve
  path, which is the core's critical path (F5 rejected it for that reason).
  Partial robustness would claim more than it delivers, so neither was kept.
  If the instruction RAM ever becomes writable (Zifencei, a loader), FENCE.I
  must also flush the predictor, and that is the point to revisit this.
- **Proof abstraction, for tractability:** the formal build uses a 4-entry
  predictor (`BP_ADDR_WIDTH = 2`, a new `rv32i_core` parameter, default 8).
  The predictor only steers fetch, and the invariant holds for any index
  width (the tag widens as the index narrows). A small table makes branch
  aliasing far more frequent, which is the case worth checking.
- **Lesson:** a formal harness states the environment's guarantees as
  assumptions. Leaving one out produces "bugs" the system cannot have, and
  each one has to be traced back to a missing assumption, not patched in RTL.

## F7. Yosys dropped the ALTOPS divide result (tool behaviour, formal-only code)

- **Found by:** riscv-formal `insn_div` / `insn_divu` failed on `zicsr_mc`.
  A division by zero retired with the real result `0xffffffff` instead of
  riscv-formal's alternative result `(rs1 − rs2) ^ 0x7f8529ec`, which the
  checks expect under `RISCV_FORMAL_ALTOPS`.
- **Cause:** in `muldiv.v` the divider's final state computed the real result
  with an `if / else if / else` chain, and the ALTOPS build then overrode it
  with one more nonblocking assignment, `res <= alt_res`. The language says
  the last assignment wins, and every simulator does that. **Yosys 0.68
  (oss-cad-suite build `0bf55a858`) drops the later assignment** when it
  follows a complete if / else of the same register. A 10-line module
  reproduces it: `if (c) y <= A; else y <= B; y <= x;` synthesises to
  `y <= c ? A : B`. The multiplier's ALTOPS code was not affected (it uses
  continuous assignments).
- **Fix:** the ALTOPS assignment *replaces* the chain (`ifdef … else …
  endif`) instead of following it. The non-formal logic is unchanged, and so
  are all simulation results.
- **Is anything else affected?** A scan of all 49 RTL files of the four
  projects for "an assignment to a register after an `else` that assigns it,
  at the same or an outer level" finds no other instance. The scan does flag
  the old `muldiv.v`, so it can find this pattern. So no Yosys
  synthesis result in the portfolio (the SoC's and the FFT's Yosys area
  numbers) depends on this behaviour.
- **Lesson:** formal tools elaborate RTL with their own front end. A
  counterexample that contradicts the source is worth checking against the
  tool's elaborated netlist (`write_verilog` after `proc`) before reading
  the RTL again.

## F8. The liveness window must cover the longest instruction (check configuration)

- **Found by:** riscv-formal `liveness` failed on `zicsr_mc` at the reduced
  depth (trigger at cycle 6, check at cycle 18).
- **Cause:** the check asks that the instruction after a retired one retires
  within the window. The counterexample is a division, which holds EX for
  up to 36 cycles (4 + 32 quotient bits) while the window was 12 cycles.
  The default window (cycles 10 to 30) would fail the same way. Nothing
  hangs; the window is shorter than the instruction.
- **Fix (check configuration):** with M, `formal/run_formal.py` makes the
  window at least 44 cycles (36 for the divide plus the waits that the
  fairness assumptions allow). Without M the default window applies.

## F9. A wrong-path fetch at a misaligned PC trains the branch predictor (RTL, open)

Found after v2.1 was published, in Project 8 (rv_debug, core v2.2). The bug is in v2.1, and in v2.2 with
and without `EN_DEBUG`. It is **not fixed yet**: it is item 1 for the next core version.

- **Found by:** riscv-formal `pc_fwd` at depth 18 on `zicsr` (`--depth-scale 0.6`). The published runs
  proved `pc_fwd` to depth 12; the depth-18 attempt then ran out of time (1,800 s). In Project 8 the same
  check ran with a 3,600 s limit and returned a counterexample after 2,867 s. The check says each
  instruction's PC must equal the previous instruction's next PC. In the counterexample, instruction 6 (a
  taken BEQ at 0x524, next PC 0x244) is followed by an instruction at 0x246. On a core without C that PC
  cannot happen.
- **Is it v2.2's?** No. The counterexample was replayed with the solver's instruction memory fixed to the
  same 32 words (`assume (imem_rom == ...)` in a copy of `formal/wrapper.sv`), once on the unmodified v2.1
  sources (`rv_debug/ref/rv32i_v2_1_src`, SHA-256 listed there) and once on v2.2. Both fail at step 18 with
  the same PCs (`rv_debug/results/rv32i_formal/pc_fwd_replay/`).
- **Mechanism.** It takes three steps:
  1. A JALR to a target with bit 1 set (0x526) must trap (instruction address misaligned, cause 0). Decode
     resolves jumps in ID, so it redirects fetch to 0x526 before the trap is taken in MEM.
  2. The wrong-path fetch at 0x526 reads the aligned word at 0x524 (a BEQ). Decode resolves it as a branch
     at PC 0x526, with target 0x526 + offset = 0x246, and trains the predictor. Without C the predictor is
     indexed by PC[9:2] and tagged with PC[31:10], so PC bit 1 is in neither. The entry trained at 0x526
     is therefore the entry of the BEQ at 0x524, now holding a target 2 bytes too high.
  3. The trap handler starts at 0x524 (mtvec), so the real BEQ executes there. It hits the entry and is
     predicted taken. The direction is correct, and for branches decode checks only the direction (the F5
     invariant: an entry that hits belongs to this instruction, so its target is right). Fetch continues
     at 0x246, and the core executes the word at 0x244 with PC 0x246 and every later PC off by 2.
  The F5 invariant assumed PC bit 1 is always 0 without C. That holds on the correct path, but the
  wrong-path fetch after a misaligned jump breaks it.
- **Reproduced in simulation.** `rv_debug/tests/rv32i_findings/bp_misaligned_wrong_path.s` runs on
  `tb_core` (`zicsr`, v2.2 sources, `EN_DEBUG = 0`) in lockstep with the ISS:
  `python3 rv_debug/tests/rv32i_findings/run_repro.py`. The program runs the sequence twice, because the
  wrong-path instruction must reach decode before the trap redirect, and that needs an I-cache hit (a cold
  fetch takes 4 cycles). The second pass gives `x6` = 0x1a from the AUIPC at 0x18 (the ISS gives 0x18),
  and the run then goes astray: 33 instructions retired against the ISS's 17, and lockstep FAIL.
- **Who can hit it:** only software that jumps or branches to an address with bit 1 set on a core built
  without C, and then executes the instruction in that word through the predictor. Compiled code never
  does this. A trap test such as riscv-tests `ma_fetch` can, but the published regressions, which include
  `ma_fetch` and the misaligned-jump directed tests, did not hit it.
- **Proposed fix (not applied):** do not train the predictor from an instruction at a misaligned PC when
  C is off: qualify `actual_branch_valid` with `EN_C || !actual_pc[1]` in `fetch.v`. That instruction is
  on a wrong path by definition, since the jump that produced its PC traps. The cost is one gate on a
  registered write, not on the fetch path, so no timing cost is expected.
  Alternatives:
  - Not redirecting fetch on a misaligned target puts a bit test on the ID redirect, which is the
    critical path (F5).
  - Checking the target of every taken branch is the 32-bit compare F5 rejected.
- **Why not fixed in Project 8:** the debug work's proof that it does not change the core is that 3,077
  regression runs with `EN_DEBUG = 0` match the published v2.1 records exactly. A predictor fix would
  change cycle counts in any run that takes a misaligned-jump trap, and that would weaken the proof.
  The fix belongs in its own core release, with its own regression, and with a riscv-formal `pc_fwd` run
  at depth 18 as the check that it worked.
- **A second counterexample, same bug (Project 8).** `pc_fwd` on `zicsr_m` with free debug inputs also
  failed at step 18. That trace (`rv_debug/results/rv32i_formal/pc_fwd_replay/zicsr_m_dbg_x0.6/`,
  tabulated in `table.txt`) is the branch form of the same mechanism. A BEQ at 0xc to 0x22 traps
  (misaligned target). Before the trap, the wrong-path instruction at 0x22 trains the predictor entry of
  word 0x20. The real BEQ at 0x20 (target 0x44) then hits it, and the next instruction retires at 0x46.
  The debug inputs play no part: there is one halt request, at cycle 10, after the training, and the hart
  never halts.

## F10. A one-cycle interrupt can be missed by a waiting WFI (RTL robustness, open)

Found in Project 8 (rv_debug, `docs/findings.md` D14) while correcting the liveness fairness assumptions.
In v2.1 and v2.2. Not fixed.

- **Found by:** riscv-formal `liveness` with the run-length fairness (`formal/run_formal.py --fair-runs`).
  The published encoding forbids every WFI stall after the first cycles (D14), so it could not show this.
- **What:** a WFI waits in ID while `wfi_stall = id_valid && ctrl_wfi && !wfi_wake` (`decode.v`). The wake
  is not latched. In a cycle in which ID cannot advance for another reason, the wake is seen and then
  lost:
  - on `zicsr`, an I-fetch miss;
  - on `zicsr_mc`, the second half of a 32-bit instruction that crosses a word boundary (`if_ready` = 0).
  If the interrupt line is high only in that cycle, the WFI goes back to waiting. The solver repeats this,
  raising an enabled interrupt (`mie.MSIE`, with `mstatus.MIE` = 0) in exactly those cycles, so the WFI
  never completes. The `zicsr_mc` trace and its table are in
  `rv_debug/results/rv32i_formal/fairness/zicsr_mc_trace/`. The `zicsr` trace was not kept, because the
  next run reused its work directory; D14 describes it.
- **Who can hit it:** only an interrupt source that drops its line again before the core takes it. In this
  SoC every source is a level held until firmware clears it: CLINT `msip`, `mtime >= mtimecmp`, and the
  level-sensitive `axil_intc`. So the SoC cannot hit it. The privileged specification says a WFI resumes
  when an enabled interrupt becomes pending. A pulse-type source on another system would need the fix.
- **Check:** with the fairness extended by "an interrupt line, once raised, stays raised at least 4
  cycles" (`--irq-hold`), liveness is checked again; the results are in `rv_debug/docs/results.md` §7a.
- **Proposed fix (not applied):** a flop that remembers a wake seen while the WFI is in ID, cleared when
  ID advances: `wfi_stall = ... && !(wfi_wake || wfi_woken)`. It costs one flop and an OR, and is off the
  critical path. It is not applied in Project 8 for the same reason as F9: the core must stay unchanged so
  the exact `EN_DEBUG = 0` non-regression holds.

## F2. Verilator as a second simulator: cycle-identical to iverilog

- **Why:** CoreMark (6 to 14 M cycles per run) took 15 to 30 minutes per run
  in iverilog, about 7,000 simulated cycles per second, and 20 runs in
  parallel overheated the laptop. `run_tests.compile_tb(sim="verilator")`
  builds the same `tests/tb_core.v` with Verilator 5.030: about 250 times
  faster on CoreMark (4.3 s against 1,099 s for `zicsr_m -O2`).
- **Check:** the core is cycle-deterministic, so the two simulators must
  agree exactly. Six CoreMark runs measured with iverilog (rv32i, rv32im,
  zicsr_m at -O2 and -Os, kept in `tests/results/coremark/iverilog/`) were
  rerun on Verilator: identical cycle counts, identical CRCs, identical
  per-cause stall counters (`iverilog_crosscheck` in each CoreMark JSON).
  The irqtest hang of T5 also reproduced identically on Verilator.
- **Limit (why iverilog stays the reference):** Verilator is two-state, so
  an X reaching a register cannot be seen there. Every regression suite
  still runs on iverilog; Verilator is used for the long benchmark runs
  (CoreMark, the I-cache study).

## F3. I-cache study: the cache was the bottleneck (docs/icache_study.md)

- CoreMark/MHz on `zicsr_m` rises 53 % (1.572 to 2.413) with 1 KB and
  4-word lines; at 256 B, 4-word lines alone give +32 % with *fewer*
  storage bits (fewer tags). The v2.0 default stays 256 B / 1 word, so all
  published numbers keep their meaning; the cache is now parameterised.
- **Verification of the new cache:** the default geometry reproduces the
  published CoreMark cycle counts exactly. Non-default geometries
  (1 KB / 4-word, 256 B / 8-word) were run through the full regression
  (`RTL_DIR` set to a copy with the macro defaults changed): directed,
  riscv-tests, random, C tests and RVFI all pass in every configuration,
  after the bench fix T6, which these runs found. The parameterised
  `icache.v` then replaced the v2.0 one in `src/`.

## F4. In the SoC, the C extension slows the accelerated FFT loop by 10 %

- Phase G (rv_fft_soc `docs/phase_g.md`): at N = 256 the accelerated frame
  takes 7,316 cycles on rv32im and 8,065 on rv32imc, while the software
  FFT is 15 % *faster* with C. The push / pop loop is short and MMIO-bound;
  with C, a 32-bit instruction that straddles two words costs the fetch
  unit a fill cycle, and there are no I-cache misses for the denser code to
  save. The same effect appears in the I-cache study at large capacities
  (F3). Removing it would take a fetch unit that prefetches the next word
  (a two-word fetch buffer), which is listed as a v2.x option.

## F5. A "timing-only" control mutant was functional: the BTB-tag invariant

- **Found by:** the full mutation check. `bp_word_index` (fetch.v indexes the
  branch predictor by PC[9:2] even with C) was listed as a control that
  should only cost mispredictions. It failed 17 of 20 random programs and
  38 of 63 riscv-tests.
- **Why it is functional (the RTL is right, the classification was wrong):**
  decode.v checks the predicted *target* only for JALR. For branches and JAL
  it relies on an invariant: the BTB's index plus its tag cover every PC bit
  above the instruction alignment, so an entry that hits belongs to this
  very instruction, and a correct predicted direction implies a correct
  target. With C the alignment is 2 bytes; indexing by PC[9:2] leaves PC
  bit 1 in neither the index nor the tag, so two compressed branches of one
  word share an entry. When both are taken (to different targets), the
  second is predicted taken with the first one's target, the direction
  matches, and nothing catches the wrong target.
- **Fix (classification and test):** `bp_word_index` is now a functional
  mutant. `tests/gen_rvc_fetch.py` gained case H: two compressed branches in
  one word, both taken on alternate passes, to different targets. Case G
  could not show the effect because its first branch is never taken, so
  aliasing only changed a predicted direction, which is caught. The mutant
  is now detected by the directed test (`x25` = 1 instead of 2).
- **Design note (an alternative not taken):** checking the predicted target
  of every taken branch, not only JALR, would make the predictor's
  correctness independent of its indexing, at the cost of a 32-bit compare
  on the ID-stage resolve path, which is the core's critical path (+0.146 ns
  of slack at 150 MHz). The invariant is cheaper; this mutant and case H
  now guard it.

