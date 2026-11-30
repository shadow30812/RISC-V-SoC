# RV32I Bug Postmortem

Five defects in v1.0, found on Oct 4, 2026 with directed programs and fixed the same day. The legacy checksum benchmark passed throughout. It checks only final register values, and its access patterns never triggered any of them. Each defect has a regression program in `tests/programs/`. All of them fail on the pre-fix RTL and pass after the fix.

Run all of them with `tests/run_regression.sh`.

---

## 1. JAL link value forwarded from MEM is wrong

| | |
| :--- | :--- |
| **Symptom** | An instruction that reads the link register right after a correctly predicted JAL gets 0 instead of PC+4. In `bug1_jal_link_forward`, x2 = 0 and x12 = 16 (expected 16 and 48). |
| **Exposing test** | `tests/programs/bug1_jal_link_forward.s`: a JAL in a loop, so the BTB predicts it from the second iteration on, followed by `addi x2, x1, 0` at the target. |
| **Root cause** | For a JAL, `ex_mem_alu_result` held the ALU output. The JAL's rs1/rs2 fields are immediate bits, so that output was garbage (here x0 + x8). The MEM-stage forward (`mem_fwd_data = ex_mem_alu_result` in `system.v`) passed it on. Writeback was correct, because it selects `mem_wb_pc + 4`. |
| **Why it escaped** | The first execution of a JAL is mispredicted. The redirect bubble pushes the dependent instruction back to WB forwarding, which is correct. The benchmark never used a link register right after a predicted JAL. |
| **Fix** | `execute.v`: when `id_wb_sel == 2'b10`, the EX/MEM result register takes `id_ex_pc + 4`, so every forward of a JAL's result is the link value. JALR must reuse this path when it is added. |

## 2. D-cache write-through used the next instruction's address and data

| | |
| :--- | :--- |
| **Symptom** | After a store hit, main memory receives the wrong word, at the wrong address. A later conflict miss reloads stale data. In `bug2_dcache_writethrough`, RAM[0] becomes 0x0 instead of 0x222, and `lw x9, 0(x0)` after an eviction returns 0. |
| **Exposing test** | `tests/programs/bug2_dcache_writethrough.s`: a store miss, then a store hit to the same word, then a load to a conflicting address (256), then a reload of address 0. |
| **Root cause** | On a write hit, `dcache.v` registered `mem_req`/`mem_wr_en` for the next cycle, but drove `mem_addr = addr[11:2]` and `mem_wdata = wdata` combinationally. By the time RAM saw the request, the store had left MEM, and the address and data belonged to whatever came next (a bubble here, so address 0 and data 0). A second fault: `readyb` is just "enabled last cycle", not tied to a particular request. With the address fixed, a load miss right after a write-through could accept the write's `readyb` and capture data from the wrong address. |
| **Why it escaped** | The cache line itself was updated correctly, so every later hit read the right value. The corrupted RAM word only shows after a conflict eviction. The benchmark's few data words never conflict. |
| **Fix** | `dcache.v`: `mem_addr_r` and `mem_wdata_r` are latched in the same cycle as the request (write hits and misses) and drive the RAM port. A new `issued` flag makes FETCH ignore `mem_ready` in its first cycle, so only the response to its own request completes the fill. Miss latency is unchanged. |

## 3. Branch resolved on stale operands during a branch-data stall

| | |
| :--- | :--- |
| **Symptom** | A branch that depends on the instruction right before it can go the wrong way. In `bug3_stale_branch`, two of the six iterations take the wrong path, giving x8 = 4 and x9 = 2 (expected 6 and 0). |
| **Exposing test** | `tests/programs/bug3_stale_branch.s`: `andi x5, x6, 1` followed directly by `beq x5, x0, even`, in a warm loop, so no I-cache stall masks the problem. x6 is always even, so the predictor learns "taken", while the stale x5 left by the previous iteration says "not taken". |
| **Root cause** | While the branch waits in ID for its operand (`branch_stall`), its comparison uses the stale register-file value. `actual_mispredict` was masked only by `stall_id` (`stall_mem \|\| stall_icache`), not by the ID hazard stall. When the stale outcome disagreed with the prediction, decode flagged a mispredict. Fetch then replaced IF/ID with a NOP, which squashed the branch, and redirected down the stale path. |
| **Why it escaped** | On cold code, the I-cache miss for the next fetch raised `stall_icache` in the same cycle and masked the mispredict. The bug only appears in warm loops. In the benchmark's loops, the stale outcome happened to agree with the prediction. |
| **Fix** | `hazard.v` exports `id_hazard_stall`; `system.v` wires it to a new `hold` input on `decode.v`. A branch resolves only when `!stall && !hold`. The regression testbench also asserts this on every cycle. |

## 4. JAL immediate bits treated as source registers

| | |
| :--- | :--- |
| **Symptom** | False stalls. Combined with defect 3, a mispredicted JAL could be squashed and its link register never written. In `bug4_jal_false_dependency`, x1 = 0 and x20 = 0 (expected 16 and 16). |
| **Exposing test** | `tests/programs/bug4_jal_false_dependency.s`: `addi x8, ...` then `jal x1, tgt`, whose rs2 field encodes x8. The JAL runs for the first time (not yet predicted) while its fall-through line is already in the I-cache. |
| **Root cause** | Decode reported `rs1_addr`/`rs2_addr` straight from the instruction bits for every opcode, and the hazard unit's `id_is_branch` included JAL. A JAL's immediate bits therefore matched producer registers and raised `branch_stall`. The same raw fields caused false load-use stalls for I-type, LUI and JAL instructions. |
| **Why it escaped** | It needs a specific immediate encoding, a matching producer right before the JAL, and a warm fall-through line. |
| **Fix** | `decode.v`: `rs1_addr` is reported only when the instruction reads rs1 (not LUI or JAL), and `rs2_addr` only for R-type, SW and branches. Otherwise they are x0, which never creates a hazard. The hazard unit now takes a raw `id_is_ctrl` signal from decode, which also avoids a combinational loop with the qualified resolve signal. Instructions added later (JALR, AUIPC, shifts, loads, stores) must be added to these lists. |

## 5. Predictor trained on every cycle a branch sat in ID

| | |
| :--- | :--- |
| **Symptom** | The BHT/BTB was updated several times per branch, sometimes with stale outcomes. The testbench branch count was inflated in the same way: 85 reported against 43 real branches and jumps. That made the published accuracy 87% instead of 74%. |
| **Exposing test** | The `B` (branch-resolution count) line in every `.exp` file. The pre-fix RTL reports 83 on the benchmark against the expected 43. |
| **Root cause** | `actual_branch_valid` was `is_branch \|\| is_jal`: high on every cycle the branch sat in ID, including I-cache, memory and hazard stall cycles. `fetch.v` updates the tables whenever it is high. |
| **Fix** | `decode.v`: `actual_branch_valid = id_is_ctrl && !stall && !hold`, which pulses once per branch, in the cycle it resolves and leaves ID. `fetch.v` is unchanged. |

---

## Measurement corrections (not RTL defects)

- **Branch count:** `test_risc.v` now counts each branch or jump once, using the corrected `actual_branch_valid`.
- **Instruction count:** it now counts instructions as they leave ID, so branches are no longer left out. A new `ifid_valid` flag skips reset and flush NOPs.
- **Benchmark results:** 219 instructions, 43 branches and jumps, 11 mispredicts, 74% accuracy, IPC 0.408, 536 cycles. The instruction and branch counts match a reference ISS.

## Repository fixes

- **`ram.v`:** `INIT_HEX` defaulted to an absolute path that no longer existed after the project moved under `EE Core`. It now defaults to `imem.hex`, which Vivado resolves from the imported source.
- **`test_risc.v`:** overrides the hex path to `RV32IMC_Zicsr/imem.hex` for the documented flow.
- **`cmd.txt`:** now runs from `Projects/EE Core`.

---

# v1.1 (full RV32I): verification-harness findings

The v1.1 ISA work (Oct 2026) added 21 instructions, byte/halfword memory
access, halts, and a new verification stack (`tests/tb_core.v` with an MMIO
wait-state model, a reference ISS, random lockstep tests, rv32ui, C firmware).
No defect was found in the five v1.0 fixes. The entries below are defects in
the new harness itself: each one let a check pass that should not have, or
failed a correct design. They are recorded because a harness that is
silently weaker than intended is worse than none.

| # | Defect | Effect | Found by | Fix |
| :--- | :--- | :--- | :--- | :--- |
| V1 | MMIO model in `tb_core.v` drove `mmio_ready` / `mmio_rdata` with blocking assignments | Race with the DUT's sampling edge: wait-state behaviour depended on simulator event order | Debugging the first MMIO wait-state runs | Non-blocking assignments; `mmio_ready = req && wait_cnt >= wait_target` |
| V2 | Back-to-back MMIO counter never fired; the first `mmio` program had none | The stall path for one MMIO access directly after another was not exercised at all, while the suite reported it as covered | The counter read 0 in every run | Counter counts a request in the cycle after a completed one; `mmio.s` gained a warm loop (`b2b_loop`), since cold code with 1-word I-cache lines always has fetch bubbles between accesses |
| V3 | Halting instruction counted as retired | `instret` off by one against the ISS on every halt | ISS lockstep (instret compare) | `tb_core.v` excludes `id_halt` from the retire count |
| V4 | Random generator's "odd JALR offset" used an even offset | The JALR bit-0 clearing was never tested by random runs; mutant `jalr_no_clear` escaped them (detected only by one directed test) | `tests/mutation_check.py` | Offset 1 or 0 from a label in x31; now 20/20 random seeds catch the mutant |
| V5 | Hand-derived expectations in `isa_jalr.exp` (a label address, the branch count) were wrong | False failure of a correct design | Checking the labels against the assembled listing | Values corrected from the listing; every `.exp` now also agrees with the ISS (`tests/iss.py --exp`) |
| V6 | `ram.v` called `$readmemh("none")` for an absent data image | Simulator error message on every run that has no data image | Log review | Load only when the parameter is not `"none"` |
| V7 | RTL files had no `` `timescale `` | Assertion messages printed `t=0` | Log review | `` `timescale 1ns / 1ps `` in every RTL file |
| V8 | `tests/run_regression.sh` ran every program, including the v1.1 ones whose `.exp` uses halt / TOHOST / MMIO keys | 32 false failures ("bad .exp") on the legacy top | Re-running the legacy suite after the RAM change | Legacy run selects programs whose `.exp` uses only x / M / B checks; the rest run on `tb_core.v` (`tests/run_tests.py`) |
| V9 | TOHOST failure message padded with spaces | Cosmetic: a string ternary in `$display` pads `""` to the width of the other branch | Mutant runs of rv32ui | Two separate `$display` calls |
| V10 | Fixed 200,000-cycle timeout | `fft256` (786k cycles) failed although it computes the right answer | C firmware regression | `tests/lockstep.py` sets the limit from the ISS instruction count |

## What each suite catches

`tests/mutation_check.py` injects nine single defects into the new v1.1 logic
plus one timing-only control. All nine are detected, and the control is not.
The per-suite counts show why no single suite is enough:

| Mutant | Directed (37 programs) | Random lockstep (20 seeds) | rv32ui (40 tests) |
| :--- | :---: | :---: | :---: |
| `sra_as_srl` | 1 | 15 | 3 |
| `sltu_signed` | 1 | 20 | 2 |
| `auipc_no_pc` | 4 | 20 | 13 |
| `bgeu_signed` | 1 | 11 | 1 |
| `jalr_no_clear` | 1 | 20 | **0** |
| `jalr_no_target_check` | 1 | 10 | **0** |
| `lbu_sign` | 1 | 5 | 2 |
| `sb_no_merge` | 1 | 3 | 1 |
| `ram_be_ignored` | 1 | 11 | **0** |
| `uses_rs1_auipc` (control) | 0 | 0 | 0 |

rv32ui misses three of the nine:
- `jalr_no_clear`: its JALR targets are always even.
- `jalr_no_target_check`: it never runs a predicted-taken JALR whose target changes, because that depends on this core's BTB.
- `ram_be_ignored`: its stores are read back through the write-allocated D-cache line, never from the RAM behind it.

The microarchitecture-aware directed and random tests cover these.

# v2.0 (RV32IMC\_Zicsr): what verification found

The complete log, with each entry's evidence, decision and covering test, is
`docs/v2_findings.md`. In summary:

| Entry | Kind | What was wrong | Found by | Now covered by |
| :--- | :--- | :--- | :--- | :--- |
| T3 | **RTL bug** | A pending interrupt was never taken in a one-instruction MIE / `mie` window (`csrsi mstatus` then `csrci mstatus`): the second instruction passed ID while the first was in flight. Fixed with `irq_wait`. | `irqtest.c` hung in its WFI loop | `v2_irq_window`, mutant `irq_window_missed` |
| F1 | specification decision | Is the instruction that sets `mcountinhibit` counted? Decided: no, as Spike does | `v2_csr_counters` lockstep | mutant `minstret_ignores_inhibit` |
| F5 | classification error | A "timing-only" control mutant (`bp_word_index`) was functional: it broke the predictor invariant that index + tag cover every PC bit | the full mutation check | `v2_rvc_fetch` case H |
| T1, T2 | test gaps | The divide-abort and multiply-interlock tests never reached the case they claimed to test (one-word I-cache lines put a bubble between the instructions) | mutants `div_no_abort`, `mul_not_late` survived | both blocks now run twice (warm pass) |
| T4, T5 | firmware bugs | An ambiguous illegal-instruction word; a race with the last timer tick in `irqtest.c` | regression in several bus timings | `irqtest.c` fixed |
| F6 | formal-harness assumption | The instruction port was free in every cycle, so the solver changed the word at an address between fetches and the predictor followed stale entries. Real instruction RAM is fixed; the harness now models a fixed memory | riscv-formal `insn_beq` counterexamples | `formal/wrapper.sv` |
| F7 | tool behaviour | Yosys 0.68 drops a nonblocking assignment that follows a complete if/else of the same register; the divider's ALTOPS result was lost (formal-only code) | riscv-formal `insn_div` | `muldiv.v` restructured; scan of all RTL: no other instance |
| F8 | check configuration | The liveness window (12 cycles) was shorter than a division (36) | riscv-formal `liveness` | 44-cycle window with M |
| T6 | bench bug | The bench ended a run on a halt loop that a trap later squashed (seen only with multi-word I-cache lines) | regression of the non-default I-cache geometries | `tb_core.v`: a squashing redirect cancels the end of run |

Lessons, in the order they cost time:

1. **A mechanism that depends on timing needs proof that it fired.** T1, T2 and T6 are the
   same effect: the pipeline's actual timing (I-cache misses, early fetch) differed from what
   the test or the bench assumed. Comparing the cycle counts of the design and a mutant shows
   at once whether a test reached its case.
2. **One bus timing is not enough.** T5 appeared in exactly one of six MMIO timing modes.
3. **The specification's "immediately" matters.** T3 is a correct-looking hold-off rule that
   leaves a window closed. Only a test that opens and closes the window in consecutive instructions shows it.
4. **Re-examine the controls.** A mutant believed to be harmless is a claim about the design, and F5
   showed that claim can be wrong.

## What each suite catches (v2.0 mutants)

Detecting runs per suite. Directed: 9 programs on `zicsr_m`, 8 on `zicsr_mc`. Random: 20 seeds.
riscv-tests: 62 / 63 tests (`tests/results/mutation.json`):

| Mutant | Directed | Random | riscv-tests |
| :--- | :---: | :---: | :---: |
| `mepc_next_pc` | 6 | 20 | 5 |
| `mret_no_mie_restore` | 2 | 19 | 1 |
| `mcause_no_int_bit` | 2 | 15 | **0** |
| `mtvec_vector_all` | 1 | **0** | **0** |
| `csr_ro_writable` | 1 | 3 | **0** |
| `bus_err_cause_swap` | 1 | 19 | 1 |
| `mis_cause_swap` | 1 | 19 | 5 |
| `minstret_ignores_inhibit` | 1 | **0** | 5 |
| `irq_ignores_mie` | 4 | 15 | **0** |
| `irq_priority` | 1 | **0** | **0** |
| `irq_window_missed` | 1 | **0** | **0** |
| `mulhsu_signed_b` | 1 | 7 | 1 |
| `div_zero_result` | 1 | 20 | 2 |
| `rem_sign_divisor` | 1 | 6 | 1 |
| `div_no_abort` | 1 | **0** | **0** |
| `mul_not_late` | 1 | 4 | 4 |
| `fetch_no_fill` | 1 | 20 | 63 |
| `fetch_seq_plus4` | 1 | 20 | 63 |
| `fallthrough_plus4` | 1 | **0** | **0** |
| `link_plus4` | 1 | 20 | 1 |
| `cillegal_tval_zero` | 1 | 7 | 1 |
| `mepc_drop_bit1` | 1 | 20 | 53 |
| `addi16sp_imm` | **0** | 18 | **0** |
| `csrai_logical` | **0** | 6 | 2 |
| `clwsp_rd0_legal` | 1 | **0** | **0** |
| `bp_word_index` | 1 | 17 | 38 |
| controls `wfi_as_nop`, `div_no_skip` (and v1.1's `uses_rs1_auipc`) | 0 | 0 | 0 |

The official tests miss 10 of these 26 functional mutants: interrupts, vectored traps, CSR
writability, the divide abort. They test instructions, not a pipeline's trap machinery.
Six mutants are caught only by the directed tests and one (`addi16sp_imm`) only by the
random programs. Each layer is needed.

# v2.1 (DMA port for rv_fft_soc v2.0): what verification found

v2.1 adds a parameterised AXI4 slave on the data RAM's free port (`EN_DMA_PORT`), a D-cache
snoop, and the `fence i,r` invalidate of the software-coherency build
(`DMA_COHERENCY`). With the defaults, v2.1 is v2.0 cycle for cycle: the full RV32I
regression gives the same counts.

No defect was found in the v2.1 RTL after its first complete version. The one error, a
scripted edit that put the FENCE-invalidate decode into the JALR case, was caught by
reviewing the diff before any simulation. It is recorded in `docs/v2_1_findings.md` (D1),
together with the lint clean-up (D2) and two design improvements made while the bench was
being written (D3: the snoop also covers a fill in progress; D4: chained read bursts with no
gap). The checks on the new logic are `rv_fft_soc/tb/unit/tb_dma_ram_port.sv` (random bursts
against a memory model, the snoop on and off, the collision assertion) and 8 mutants
(`rp_*`, `dc_*` in `rv_fft_soc/scripts/mutation_check.py`), all detected.
