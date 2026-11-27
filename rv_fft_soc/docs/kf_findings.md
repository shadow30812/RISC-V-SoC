# v2.1 findings (kf_accel in the SoC, Project 6 Phases 8–10)

Every bug, surprise and design correction found while integrating kf_accel, in the order found. Each entry
gives what happened, why, what changed, and where the evidence is. kf_accel's own findings (N1–N23) are in
`deps/kf_accel/docs/findings.md`; v2.0's (P1–P16) are in `docs/v2_findings.md`.

## Phase 8 (integration, plant, closed loop)

### K1. The C++ compiler fused the plant's multiply-adds, so the simulated plant differed from PyControls in the last bit

- **Seen:** the first closed-loop run passed: the pole stayed up, and all 500 actuator words equalled the bit-exact
  model. But the plant check (`scripts/kf_check_loop.py`, which re-integrates PyControls' `rk4_fixed_step` from the
  logged forces and noise) found 1,867 of the 2,000 logged state doubles different, by up to 5.9e-9 relative.
  Samples 0–2 were identical; the first difference was at sample 3.
- **Ruled out:** `sin` / `cos`. A re-integration with Python's `math` module, which calls the same C library as
  Verilator's `$sin` / `$cos`, gave the same 1,867 differences. The operation order of `tb/plant_io.sv` was checked
  against `pendulum_dynamics` term by term.
- **Why:** the function holding the plant's update in the Verilator-built simulator contained 41 fused multiply-add
  instructions (`objdump` of `sim_tb`, function `nba_sequent__TOP__3`). The C++ compiler had contracted `a · b + c` into
  one FMA, rounded once instead of twice. NumPy and Python round each operation. The loop then carries a
  last-bit difference forward and the noise and the controller spread it.
- **Change:** `scripts/soclib.py` builds every bench with `-CFLAGS -ffp-contract=off`. Integer RTL is unaffected:
  contraction only applies to floating point, and only the plant uses `real`. After the change the binary has no
  FMA instructions, and the plant equals PyControls exactly: 0 of 2,000 doubles differ.
- **Why it matters:** with the plant exact, the whole closed loop can be recomputed in Python. Every sensor word,
  every estimate and every actuator word of a run is predicted exactly, and a one-LSB change to a single actuator
  word fails the check (tried on a copy of a log). A tolerance of 1e-9 would have hidden the cause, and it would
  have left the sensor-word comparison exposed to rounding ties.
- **Lesson:** "IEEE double on both sides" is not enough for exact agreement. The compiler's contraction setting is
  part of the arithmetic.

## Phase 10 (metrics)

### K2. The paced loop reported 0 missed deadlines while its worst latency was almost two periods

- **Seen:** the first run of `kf_paced_p800` (one sample every 800 clk_cpu cycles) printed `missed 0` and
  `max_latency 1435`. A sample that writes its actuator 1,435 cycles after its tick has missed an 800-cycle deadline,
  so the two numbers contradict each other.
- **Why:** the firmware used two definitions that do not agree. A miss was counted only when, at wake-up, more than
  one tick had arrived (`ticks > k + 1`: a whole tick skipped). A sample that finished between one and two periods
  late let the next sample start at once with exactly one new tick, so it was never counted. The latency was
  measured from `next_tick - KF_PERIOD`, the latest tick that fired. Once the loop runs behind, that is not the
  tick the sample answers, so the latency was also understated.
- **Change:** `sw/tests/kf/kf_paced_body.h` now uses one definition for both. Sample k answers tick k + 1, due at
  `base + (k + 1) · KF_PERIOD`. Its latency runs from that time to the actuator write, and it is a miss when the
  latency exceeds `KF_PERIOD`. The paced and loop tests also print the core's performance counters (`PERF` line).
  Both changes move code, so every soc_kf and soc_kf_metrics record was rerun from the same binaries.
- **Lesson:** a deadline counter and a latency measurement must come from the same timestamp. Here a nonzero
  latency next to zero misses was the visible symptom.

### K3. The loop check of the five noise seeds was run against seed 7's noise file

- **Seen:** in soc_kf_metrics, the closed loops `kf_loop_s11`, `s13`, `s17` and `s19` failed their loop check.
  Every one reported the same float-loop cost, J_float = 1261.6406, which is seed 7's value. The plant check had
  failed as well: 1,996 of 2,000 state doubles and 1,000 of 1,000 sensor words differed.
- **Why:** `kf_post_check` in `scripts/run_system.py` called `scripts/kf_check_loop.py` without `--noise`, so the check
  used its default, `sw/vectors/kf_plant_noise.txt` (seed 7). The simulations themselves had used the right file
  (`+plant_noise`); only the check was wrong.
- **Change:** the post-check passes the run's own `plant_noise` to the checker. Run by hand with
  `--noise sw/vectors/kf_plant_noise_s11.txt`, the same s11 log checks exactly: 0 doubles and 0 sensor words differ,
  and J is 437.6955 against a float loop of 437.6336.
- **Why it matters:** the check rejected a mismatched noise file outright instead of passing with a slightly worse J.
  That is the strength K1 bought: with an exact plant, a wrong input shows up as thousands of differing words, not
  as a tolerance question.

### K4. The 256-byte I-cache, not the accelerator, sets the paced loop rate and most of the software time

- **Seen:** unpaced, the closed loop needs at most 747–763 cycles per sample, which suggests about 165 kHz. Paced by
  the CLINT timer, it misses deadlines at 156 kHz (period 800: every sample late, 803 cycles per period) and at 125 kHz
  (3 of 500), and holds only at 100 kHz (period 1,250: 0 missed, worst latency 1,070). In software, the fixed-point
  filter spends most of each step in I-cache misses.
- **Why:** the core's counters (PERF lines; mcycle = minstret + the stall counters, exactly) show the difference is I-cache
  misses: 356 miss cycles per sample paced at 1,250 against 39 unpaced. MMIO stalls (308 against 301) and interlocks
  (56 against 58) barely change. The v2m core's I-cache is 256 bytes, direct-mapped, one word per line. Each timer
  interrupt runs the trap entry and the 112-byte `trap_handler`, which displace the loop body, and the sample then
  refetches it. The software interpreter is larger than the cache on its own, so it misses on every operation:
59 % of the fixed-point C's cycles are I-cache misses. Even the layout matters: the same step function measured
72,353 and 69,630 cycles per step in two builds that differed only in the code around it.
- **Change:** none to the hardware. The paced rate (100 kHz) is reported as measured, not the unpaced bound. The software
  baselines are reported twice: as measured, and with the I-cache miss cycles removed (a lower bound for software
  on this core). The baselines' PERF brackets were narrowed to the step calls only, so the output checks between steps
  are not counted (`kf_sw_fixed.c`, `kf_sw_double.c`; `scripts/kf_bench.py` now stops if PERF cycles divided by the
  step count differs from the timed mean).
- **Lesson:** a loop's sustainable rate includes the cost of being woken up. On a core with a small cache that cost
  depends on code layout, not on the work done. The unpaced cycle count is an upper bound on the rate, not the rate.

### K5. One of the six injected faults could never be detected: the protection it removed was redundant

- **Seen:** faults_kf detected 5 of 6 defects. The sixth, `kf_tx_free_under_dma`, removed the override in
  `rtl/kf_subsys.sv` that makes the PIO TX port report FREE = 0 while the DMA owns the FIFO. `kf_batch` reads TX
  STATUS in exactly that state and requires FREE = 0 (failure code 61), and it still passed.
- **Why:** the router already enforces it. `axis_route` gives the deselected side TREADY = 0, and `axil2axis_tx`
  reports FREE = 0 whenever its TREADY is low (FULL). So under DMA, FREE reads 0 with or without the override. The RX
  side is the same: `axis2axil_rx` reports LEVEL = 0 whenever its TVALID is low, and the router holds it low. Both
  overrides are redundant, and removing either is an equivalent mutant: no test can tell it from the design.
- **Change:** the RTL stays as built and verified. The overrides cost nothing measurable and make the intent explicit
  next to the FIFO. The campaign drops the equivalent mutant and injects two faults on the same lines that change
  behaviour: `kf_tx_level_inverted` and `kf_rx_level_inverted` swap the select, so in PIO mode the TX port reports no
  space and the RX port no words. `kf_regs` checks both (failure codes 5 and 14).
- **Lesson:** an undetected fault is either a test gap or a redundancy, and the two need different fixes. Here, reading
  the next block down (the router) settled it before any test was written.
