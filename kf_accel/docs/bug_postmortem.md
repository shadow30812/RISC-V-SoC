# kf_accel v1.0 bug postmortem

This is a summary of `findings.md` (N1–N23): what went wrong, how each problem was found, what would have found it
sooner, and what the project does differently now. The entries themselves have the evidence; this page groups
them. It covers what the log records; it does not claim the log is every mistake ever typed.

## 1. What the 23 entries are

| Kind | Entries | Count |
| --- | --- | ---: |
| Functional bug in the RTL | N8 (zero shifted left saturated; the model had the same bug) | 1 |
| Bug in the bit-exact model only | N4 (exponents unbounded), N15 (OUT wrapped int64) | 2 |
| Bug in a testbench or test script | N9 (divider latency expectation), N17 (AXI master wrote twice; TLAST without TVALID), N21 (missing file reported PASS) | 3 |
| Test gap: a wrong design would have passed | N16 (7 of 25 mutants survived), N22 (8 program-check conditions untested; assembler skipped rules 6 and 8) | 2 |
| Timing | N18 (95 MHz → 125 MHz) | 1 |
| Estimate or plan assumption that was wrong | N5 (reciprocal on the CPU divider), N7 (grid cut), N10 (W = 32 runtime), N14 (cost model 31 % low), N19 (W = 22 DSP cost) | 5 |
| Reference or method problem in the study | N1 (float64 diverges without symmetric storage), N2 (PyControls less accurate), N3 (random systems too non-normal), N6 and N11 (NEES rule at its noise floor; float64 fails it) | 5 |
| Observation, nothing to fix | N12 (P's smallest eigenvalue in BFP), N13 (Joseph L saturates by 1 LSB), N20 (random bench passed first time), N23 (long runs passed) | 4 |

One functional RTL bug in a design of about 1,000 lines of SystemVerilog is not a sign that the RTL was easy.
Most of the effort went into the rows below it: the model, the benches and the plan's numbers were wrong more
often than the RTL was.

## 2. How each problem was found

| Method | Found |
| --- | --- |
| Formal proof against an independently written specification | N8: the only RTL bug, after 100,000 random vectors had passed |
| Directed tests that corrupt the model and the RTL the same way | N15 |
| Mutation testing | N16, N22 (each was a test gap, not a bug) |
| Running the study at small size before the full run | N3, N4, N6 |
| An independent reference (long-double filter) | N2 |
| Measuring what had been estimated | N14 (cycle counter), N18 and N19 (Vivado), N10 (runtime) |
| Reading a checker or a rule before relying on it | N17 (TLAST rule), N22 (reading `word_ok` line by line) |
| A wrong file name in a smoke run | N21 |

**No bug was found by the main bit-exact regression.** It passed on the first full run of each block (N14, N20).
That is expected: the regression shows that the RTL equals the model, and the model was written first. Every
problem in the RTL–model pair was found by something independent of the model: the formal specification
(N8), directed cases (N15), or mutants (N16, N22).

## 3. The lessons, and what changed because of them

### 3.1 Vectors from a model test the RTL against the model, not the model

N8's zero-shift bug was in both. The random vectors came from the model and passed at four widths. Only the
formal proof, against a specification written differently, failed.

- **Now:** the arithmetic has a formal proof against its own specification (`formal/`), and every model
  corner case the study never reaches (exponent overflow, saturating outputs, negative noise) has a directed
  case in which the corruption is applied to both sides (N15).
- **Would have found it sooner:** writing the specification before the model, not after.

### 3.2 A bench that has never failed has not shown it can

The first mutation run left 7 of 25 mutants alive, and each one was a test gap (N16). Phase 7 found 8 more
(N22) by reading the program check line by line and asking which line no test exercises.

- **Now:** 45 RTL mutants, each with an unmutated control run first (`scripts/mutation_check.py`). The random
  bench was measured alone: 20/25 (N20). The filter program has its own 14 mutants, checked against the float
  reference and the assembler (`scripts/program_mutation.py`).
- **The general rule:** each layer needs its own mutants. The RTL benches cannot see a wrong program, because
  the model runs the same microcode. The program is checked against an independent float filter. The
  assembler's rules are checked against the RTL's program check, and the reverse.

### 3.3 The test infrastructure needs tests too

N17's AXI master could send a write twice, and it hung only with random delays on. N21's benches reported
PASS on a missing file.

- **Now:** the scripts check what a run did, not only what it printed. A command-file run with 0 steps fails the
  regression. A long run must execute and hash exactly seeds × steps steps. Every new bench was shown to fail
  on a deliberately corrupted expected value before its pass was believed (N20, N23).

### 3.4 Estimates were optimistic, every time

| Estimate | Measured | Why |
| --- | --- | --- |
| 209 cycles per cart-pole step (cost model) | 303, then 325 after the timing fixes | per-operation overhead not modelled (N14, N18) |
| "150–250 cycles" (the plan) | 325 | the same; at 4 lanes the MAC lanes are busy 16 % of the step (results.md §3) |
| W = 22 needs two DSPs per MAC | one DSP and 22 × 4 bits in LUTs | Vivado's mapping (N19) |
| The reciprocal can use the RV32I divider | it cannot at full precision | 2^(2W+G) needs more than 32 bits (N5) |
| The study grid runs in hours | W = 32 was 30× slower | Python integers (N10) |

- **Now:** every number in `README.md` and `results.md` comes from a script's output. The cycle model is
  exact and checked on every no-stall step, so it cannot drift from the RTL again.

### 3.5 A pre-registered rule can fail on the reference

The NEES rule (inside the 95 % bounds on ≥ 95 % of steps) failed for float64 itself on 8 of 11 systems
(N11), because a consistent filter sits at 95 % with sampling noise on both sides (N6).

- **What was done:** the rule was kept as written and reported as failed by every configuration. "Closest"
  was then defined (after the result, and labelled as such) as meeting the rule with float64's own NEES result
  as the floor. The choice does depend on how much NEES shortfall that definition tolerates. At 0.05 points or
  less W = 22 is closest; from 0.1 points up, still below one standard error (0.22), W = 18 is. numerics.md §5
  shows the table, explains the 9 steps behind it (P's thinnest direction on one extreme system), and gives the
  reason for W = 18 with W = 22 kept as a verified build.
- **Would have avoided it:** running the rule on the float64 filter alone before registering it.

## 4. What is still not verified

- **The SoC.** Nothing here runs on the RV32IM core yet. MMIO timing, the interrupt and the DMA batch path are
  Phases 8–9.
- **Power.** The energy figures are Vivado's vectorless estimate (results.md §4), not a measurement from
  simulation activity.
- **Hardware.** There is no board: timing and resources are post-route numbers for an out-of-context build.
- **Formal coverage** is the writeback block only. The sequencer, the scratchpad addressing and the program
  check are verified by simulation and mutation, not proved.
