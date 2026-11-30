# rv_debug: findings log

Defects, test gaps, tool behaviours and decisions found while building and verifying the debug module
(Project 8: rv_debug v1.0, RV32I core v2.2, rv_fft_soc v2.3). Each entry says how it was found, what was
wrong, what was done, and what covers it now. Classes:

- **RTL**: the design was wrong.
- **Test**: a bench or check was wrong or missing.
- **Tool**: a tool behaves differently from what was assumed.
- **Spec**: a decision the specification did not make yet.

The numbers quoted are in `docs/results.md`.

## D1. A single step over a WFI retired two instructions (RTL)

- **Found by:** the debug lockstep (`tests/debug_lockstep.py`). Every halt and step is compared with the
  ISS at the same retired-instruction count. One run reported "a step retired 2 instructions": a step
  from a FENCE whose next instruction was a WFI.
- **Cause:** a step works by tagging the next instruction in decode (`step_armed`). The tag was not
  allowed on a WFI, because a waiting WFI must not be interrupted by a halt request (`d_req` excludes
  `ctrl_wfi`). So the WFI retired untagged, and the step stopped one instruction later.
- **Fix:** the tag is allowed on a WFI when the reason is a step (`decode.v`: `!ctrl_wfi ||
  dbg_tag_cause == 3'd4`). A step over a WFI then stops right after it, as the specification's step rule
  requires.
- **Covered by:** the lockstep (300 programs, 5,805 steps, 0 mismatches) and the mutant
  `core_step_never_halts`.

## D2. `axi4_arb2`: an unreachable term in the read-busy logic (RTL)

- **Found by:** code review of the arbiter (Phase 5).
- **Cause:** the read owner's busy flag was set from an expression more complicated than the state it
  stands for. On the first AR the owner is always busy.
- **Fix:** written as the constant it was (`r_busy <= 1'b1` on the first AR). The header of
  `rv_fft_soc/rtl/axi4_arb2.sv` describes the owner machine.
- **Covered by:** the SoC non-regression (171 identical runs with the arbiter in place) and the OpenOCD
  memory checks.

## D3. OpenOCD stops using abstract CSR access after one "not supported" (Tool → Spec C10)

- **Found by:** reading OpenOCD 0.12's `register_read_abstract` in Phase 1.
- **What:** a single `cmderr = 2` answer to any CSR makes OpenOCD stop trying abstract CSR access for
  the rest of the session. GDB's `info all-registers` probes every CSR number.
- **Decision (C10):** a register that does not exist answers `cmderr = 3`, never 2.
- **Covered by:** `tb_dm` T7 ("missing CSR: cmderr 3"), the mutant `dm_cmderr_2_for_missing`, and the
  riscv-tests `InfoTest` / `Registers` passes.

## D4. Busy was not sticky after a NOP scan (Test gap, found by mutation)

- **Found by:** the mutation campaign. The mutant `dtm_no_sticky_busy` removes the line that makes busy
  sticky at Capture-DR, and it survived the unit bench.
- **Cause:** the DTM takes a pending answer only at Capture-DR. So after a write scan that saw busy,
  `pending` is still set at that scan's Update-DR, and the update rule alone makes busy sticky. The
  capture rule matters only for a scan whose op is NOP (op 0), which has no update action. That is
  exactly OpenOCD's polling scan, and T4 only sent a write while busy.
- **Fix (test):** T4 now sends a write, then a NOP scan at once (busy), waits until the answer must be
  there, and checks that the next scan still answers busy until `dmireset`. A first attempt, which
  stopped TCK in Shift-DR, could not tell the two designs apart, and that is how the take-at-capture
  rule was found.
- **Covered by:** `tb_dm` T4 (4,696 checks now); the mutant is detected ("T4 busy seen by a NOP scan
  is sticky").

## D5. The GPR-write check read OpenOCD's register cache (Test gap, found by mutation)

- **Found by:** the mutant `core_gpr_write_lost`, which drops every debugger write to the register file.
  It passed the SoC session.
- **Cause:** `openocd/soc_session.cfg` wrote `t6` and read it back with `reg t6`. OpenOCD answers that
  read from its register cache, so the hart was never asked.
- **Fix (test):** the read-back is `reg t6 force`, which reads the hart. The mutant now fails with
  "gpr_write = 0x00000000".
- **Lesson:** a debugger caches state. Any check of a write must force a read from the target. The GDB
  session does the same with `maintenance flush register-cache` (D9).

## D6. Two mutants were "detected" by a parser crash (Test)

- **Found by:** reading `results/mutation.json` from the first campaign. `core_step_never_halts` and
  `core_irq_over_halt` were recorded as detected, but the reason given was `IndexError`.
- **Cause:** a run that hits its cycle limit can end in the middle of a trace line, and RV32IMC_Zicsr's
  `lockstep.read_trace` indexes the fields of every line.
- **Fix:** `tests/debug_lockstep.py` reads only complete lines (`read_trace_whole`). A cut-off trace is
  then a trace-length mismatch, which is a named failure. With the crash gone, the rerun showed that
  both mutants were in fact missed: D13.

## D7. The bench's power-on state of the reset synchronizers (Test)

- **Found by:** the SoC bench's async FIFO assertion "read-domain state not at reset values" in the
  first sessions with `EN_DEBUG = 1`.
- **Cause:** in Verilator, flops start at 0 unless initialised. The debug block's two `rst_sync` chains
  (clk\_cpu and TCK) started released, so the DMI FIFOs ran for a few cycles before their reset asserted.
- **Fix (bench):** `tb/tb_soc.sv` (`g_dbg_por`) gives the chains their power-on value (`'1` = in reset
  until the first clock), as a real reset pin does. The RTL is unchanged.

## D8. The scoreboard after `ndmreset` (Test)

- **Found by:** the GDB session's `monitor reset halt`, which pulses `ndmreset`.
- **Cause:** the SoC bench's stream scoreboard kept the samples queued before the reset and then
  reported the firmware's new samples as mismatches.
- **Fix (bench):** the scoreboard clears its queues while the CPU is in reset.

## D9. GDB and OpenOCD session pitfalls (Tool)

- `reset halt` must happen before GDB connects. The firmware is fast, so by the time GDB attached it had
  finished. `scripts/run_soc_session.py --gdb` now passes `-c init -c "reset halt"` to OpenOCD.
- After a reset, GDB kept the `$pc` it read before the reset. `maintenance flush register-cache`
  follows every reset in `openocd/gdb_session.gdb`.
- A breakpoint at `_exit` stopped before the firmware's signature write, so the session stops at
  `crt0.S:49` instead.
- In GDB, arithmetic on `&_exit` needs a cast (`(unsigned)&_exit`).
- `monitor shutdown` ends the session with an Rcmd error from GDB, which is harmless. That is why
  `gdb_returncode` is 1 in `results/sessions/soc_gdb.json`.

## D10. The riscv-tests debug suite: what does not apply, and why (Spec / Tool)

The suite was run against the SoC in Verilator (40 pass). Every test that did not pass has its reason in
`results/riscv_debug_suite_classified.json`.

- **31 not applicable:** single hart, M-mode only, mcontrol triggers only, no PMP, no V, no semihosting,
  and so on.
- **6 by design:**
  - Harvard memory: InstantChangePc, and GDB inferior calls (DebugFunctionCall, DebugChangeString),
    whose return breakpoint is on the stack in data RAM.
  - C13: McontrolTest programs triggers from M-mode.
  - The platform timer: InterruptTest re-arms mtimecmp 256 ticks ahead, while mtime counts at 125 MHz.
  - SemihostingFileio.
- **1 tool limitation:** RepeatReadTest needs `riscv repeat_read`, which is not in upstream OpenOCD 0.12.

Three things were wrong on my side or in the suite:

- The target file first declared memory sampling and mcontrol6 as supported. They are not:
  `riscv memory_sample` is not in this OpenOCD, and the triggers are type 2. Both flags are corrected
  in `tests/riscv_debug/rvsoc32.py`, and the three tests were rerun as not applicable.
- The suite's `SemihostingFileio.early_applicable()` omits the `test_semihosting` flag that the
  `Semihosting` test honours. So it ran, hung on the first semihosting call, and was stopped by hand.
- The suite and the target write their temporary files with Python's `tempfile`, which writes to
  `/tmp`. `scripts/run_debug_suite.py` now sets `TMPDIR` inside the project.

## D11. A pre-existing core bug, found by a deeper formal run (RTL in RV32IMC_Zicsr v2.1: RV32IMC_Zicsr F9)

- **Found by:** riscv-formal `pc_fwd` at depth 18 on `zicsr`. The published v2.1 runs stopped at
  depth 12, where it passes.
- **What:** on a core without C, a JALR to a target with bit 1 set redirects fetch there before its
  trap. The wrong-path instruction at the misaligned PC trains the branch predictor entry of the aligned
  word with a target 2 bytes off. A later taken branch in that word then continues at the wrong PC.
- **Not caused by this project:** the counterexample was replayed with the solver's instruction memory
  fixed, on the unmodified v2.1 sources and on v2.2, and both fail identically
  (`results/rv32i_formal/pc_fwd_replay/`). It also reproduces in simulation with `EN_DEBUG = 0`
  (`tests/rv32i_findings/run_repro.py`).
- **Not fixed here:** the fix (one gate in `fetch.v`) would change cycle counts in runs that take a
  misaligned-jump trap. That would remove the exact `EN_DEBUG = 0` non-regression this project relies
  on. It is RV32I `docs/v2_findings.md` F9, open, with the proposed fix.

## D12. Three CDC structures that `report_cdc` flags (Spec, FPGA sign-off)

- **Found by:** the first Phase 7 build. It reported 48 critical CDC endpoints:
  - CDC-13 ×32: DMI request memory to response memory;
  - CDC-10 ×1: `ext_rst_n & !ndmreset` in front of the clk\_dsp reset synchronizer;
  - CDC-7 ×15: `trst_n` into the TAP.
- **Why each is correct:**
  - CDC-13: the debug module answers a request in the cycle it reads it, from a FIFO word that is
    pointer-protected.
  - CDC-10: the gate can only assert a reset, and the release is synchronized.
  - CDC-7: JTAG TRST\* is asynchronous by IEEE 1149.1, and a probe releases it with TCK stopped.
- **Done:** three waivers, each limited to those endpoints, with the reasons in
  `rv_fft_soc/fpga/vivado/constraints_jtag.xdc`. The first build's reports are kept in
  `rv_fft_soc/fpga/out/d_125_200_v2m_sdram_dbg_first/`.
- **Alternative not taken:** a register stage between the request FIFO and the response would remove
  CDC-13 for one cycle of latency. It would also mean re-verifying every DMI timing check, while the
  existing CDC-1 waiver rests on the same argument.

## D13. Two lockstep mutants were really missed (Test gap and one equivalent mutant, found by mutation)

- **Found by:** the campaign rerun after D6: 19 of 21 detected, with `core_step_never_halts` and
  `core_irq_over_halt` missed (`results/mutation_v1_before_irqsync.json`).
- **`core_step_never_halts` (test gap):** with the mutant, a single step lets the core run freely. The
  lockstep driver then waited for a halt that never came, the program reached its end inside that wait,
  and the run ended without an error, because the 100,000-cycle halt timeout was never reached.
  - **Fix (test):** `RV32IMC_Zicsr/tests/tb_core.v` remembers that a step is outstanding and the retired count
    when it was resumed. At the end of the run, a step still outstanding after more than one retired
    instruction is a failure ("single step did not halt"). The mutant is now detected.
- **`core_irq_over_halt` (equivalent mutant):** it removes `!dbg_tag` from decode's interrupt tag, so an
  instruction can carry both tags. No test had made the two meet on purpose, so the driver gained
  `+dbg_irqsync` (`debug_lockstep.py --irqsync`): half of the halt requests are raised in the cycle an
  enabled interrupt becomes pending. The lockstep then had many cycles with both tags at decode
  (`docs/results.md` §3), and the mutant still passed. The reason is in the RTL: the priority is enforced
  a second time in `csr.v`, where a debug-tagged instruction never traps (`exc_now` needs `!mem_dbg`), and
  the interrupt flag is read only when a trap is taken. Removing one of the two guards changes nothing,
  so the mutant is equivalent. `scripts/mutation.py` lists it in `EQUIVALENT` with that argument. It is
  still run, and the score is reported over the non-equivalent mutants.
- **Covered by:** the irq-synchronized lockstep campaign (300 programs, 0 mismatches) is now part of the
  results, and the plain campaign reproduces its published numbers exactly with the new driver.
- **Lesson:** a mutant that survives is either a test gap or an equivalent mutant. Deciding which takes
  a test that really makes the event happen, plus an argument from the RTL. Neither alone is enough.

## D14. The liveness fairness assumptions say less than their comment (Test, in RV32IMC_Zicsr v2.1's wrapper; copied for halts)

- **Found by:** writing the halt fairness for `--debug` (a copy of the v2.1 port fairness), and checking why
  liveness gave ERROR at depth scale 0.4 (`scripts/run_formal_followup2.sh`).
- **Vacuous at 0.4:** at depth scale 0.4 the liveness trigger falls inside reset, so every result there
  says nothing (`results/rv32i_formal/fairness_x0.4_vacuous/`). Everything below uses 0.6 (trigger at
  cycle 6), the depth of the published liveness runs.
- **The published encoding is stronger than its comment.**
  - `RV32IMC_Zicsr/formal/wrapper.sv` says "no port waits more than 3 cycles and no WFI waits more than 3
    cycles".
  - The code shifts the wait condition through a 3-bit register and assumes its top bit is 0. That bit is
    the condition three cycles ago. So the assumption forbids **every** wait (fetch miss, load miss, MMIO
    wait, WFI stall) after the first cycles, not only long ones.
  - The halt fairness copied for `--debug` forbids every halt in the same way.
  - So the published liveness passes hold for an environment that never stalls the core. They are still
    true; they cover less than the comment says.
- **Three corrections, each tried on the checks** (`docs/results.md` §7a; each trace below was tabulated
  with `scripts/vcd_table.py`):
  1. **One run-length counter per kind of wait**, each at most 3 cycles: liveness failed everywhere
     (`results/rv32i_formal/fairness_perkind_defeated/`).
     - The `zicsr` counterexample alternates 2-cycle fetch misses with 2-cycle WFI stalls, so no counter
       reaches 3.
     - It also raises the software interrupt only in fetch-miss cycles, so the WFI never completes.
     - Separate counters are defeated by interleaving. (This trace was not kept; the next run reused its
       work directory.)
  2. **One counter over the OR of all stalls** (`--fair-runs`; fetch, load, MMIO, WFI, halt). No run of
     more than 3 stalled cycles.
     - `zicsr_m` passes.
     - `zicsr` fails with its 12-cycle window. The trace (`fairness_window_sweep/w12_trace/table.txt`)
       takes an enabled interrupt and refetches the handler with 2 stall cycles per fetch, and nothing
       retires from cycle 6 to cycle 18. The window sweep (`scripts/run_formal_window_sweep.sh`) puts the
       threshold exactly: 12 cycles fail; 13 and every window tried up to 32 pass. The window is too
       short for a stalling environment; nothing hangs.
     - `zicsr_mc` fails even with its 44-cycle window (`fairness/zicsr_mc_trace/table.txt`). A WFI waits
       in ID. The next instruction crosses a word boundary, so every other cycle fetch is not ready and ID
       cannot advance. The solver raises the interrupt in exactly those cycles and drops it in the others.
       The WFI wakes only in cycles in which it cannot leave ID, so it never completes. This is a property
       of the core, not of the check: the wake is not latched. It is RV32IMC_Zicsr finding F10.
  3. **Plus held interrupts** (`--irq-hold`): an interrupt line, once raised, stays raised at least 4
     cycles. That is true of every source in the SoC (CLINT `msip`, the timer compare, the
     level-sensitive `axil_intc`), which hold their line until firmware clears it. With it, `zicsr_m`
     and `zicsr_mc` pass. `zicsr` fails at 12 cycles for the window reason above and passes at 13.
- **With free debug inputs, liveness needs a fair debugger too.** Under correction 3, `zicsr_m --debug`
  fails within its 44-cycle window (`fairness_irqhold/zicsr_m_dbg_trace/table.txt`). The trace has no bug
  in it:
  - the free debugger raises a halt request again right after every resume;
  - the hart halts at the next instruction boundary, so the instruction in decode never runs;
  - it halts every 5 cycles, each halt lasting 1 cycle, and nothing retires from cycle 7 to cycle 51.
  
  A debugger may do that; it starves the program by design. The other two `--debug` failures each contain
  a single 2-cycle halt, and they are the window again, not starvation:
  - `zicsr_mc --debug`: the halt, resume and refetch come first. Then a DIVU (0x02b352b3) holds the
    pipeline from cycle 15 to cycle 49, so the next retirement falls just after the check at cycle 50
    (`fairness_irqhold/zicsr_mc_dbg_trace/table.txt`). This is F8's rule (the window must cover a divide)
    with a halt added.
  - `zicsr --debug`: it fails at 12 and at 13 cycles, again because of one halt plus its refetch
    (`zicsr_dbg_trace/`).
  
  Showing liveness with the debug inputs free would need an assumption on the debugger (for example, no
  halt request for some cycles after a resume) and windows that also cover a halt. Neither was added. So
  liveness with free debug inputs stands only under the published (no-halt) encoding.
- **Done:**
  - The default encoding is unchanged and commented "as published", so every published result
    reproduces.
  - `RV32IMC_Zicsr/formal/run_formal.py` gained `--fair-runs`, `--irq-hold` and `--live-window` (a minimum window,
    recorded in the result file). Each combination has its own work directory and result file name.
  - The file versions before each step are in `ref/`.
- **What it means for the claims:**
  - "Liveness passes" in the RV32I and rv_debug results means: in an environment that never stalls the
    core, within the published windows.
  - With stalls of up to 3 cycles at a time and held interrupts, liveness holds on all three
    configurations, with a 13-cycle window on `zicsr` and the existing 44 cycles with M.
  - Without held interrupts it does not hold, because of F10.
  - With free debug inputs, it is shown only under the published encoding, that is, with no halts after
    the first cycles.
- **Lesson:** a fairness assumption needs a check of its own. A cover showing that it allows the stalls it
  claims to allow (a WFI stall, a 3-cycle miss) would have shown the problem at once. And each correction
  needs its counterexample read, not just its result: the first two corrections failed for three
  different reasons.
