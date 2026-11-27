# dft_flow: findings log

Defects, tool behaviours, test gaps and decisions found while building the design-for-test flow (Project 9:
scan, ATPG and memory BIST on the Sky130 flow of `asic_flow`). Each entry says how it was found, what was
wrong, what was done, and what covers it now. Classes:

- **Design**: one of the five designs needed a change to be testable.
- **Tool**: a tool behaves differently from what was assumed.
- **Flow**: a script of this project was wrong.
- **Test**: a check was wrong or missing.

The numbers quoted are in `docs/results.md`.

## T0. Resets made by logic in `rv_debug_top` (Design, fixed in the netlist)

- **Found by:** `scripts/dft_drc.py`, rule R2 (every asynchronous set / reset must be controllable from a port
  in test mode), on the synthesized `dbg` netlist: 126 violations.
- **What:** two reset roots are made by logic, not by a port:
  - a reset synchronizer's last flip-flop resets 99 flip-flops of the TCK domain;
  - an AND gate makes the TAP's reset from `trst_n` and the power-on reset (27 flip-flops).
  During a scan test their flip-flops would reset whenever the scan data happened to make that net low.
- **Done:** `scripts/test_mux.py` puts an OR gate with a new `test_mode` port in front of each root, so test
  mode holds those resets inactive. It changes the netlist place and route uses (`runs/dbg/fix/netlist_tm.v`),
  not the RTL. Then 0 violations. The other four designs pass R1 and R2 as they are.
- **Alternative not taken:** the same OR gates in the RTL (`rv_debug`) would be the production answer, but they
  would change a design Project 8 has signed off on the FPGA. The netlist fix tests the same idea at no cost to
  Project 8 (spec §3, change S2).

## T1. ATPG's fault list is not the cell-pin fault list (Flow)

- **Found by:** `scripts/cellsim.py`, the cell-level fault simulator, run on Atalanta's patterns. Atalanta
  reports 100 % on `fifo`, while 28 cell-pin faults remained undetected.
- **What:** Atalanta works on Yosys's decomposition of each cell into simple gates (`scripts/to_gates.tcl`).
  Its faults are on those gates' pins. A fault on a cell's pin is not always equivalent to one of them (for
  example, an input pin of a multi-gate cell that fans out inside the cell). So "100 % of Atalanta's faults"
  is not "100 % of the cells' pins".
- **Done:**
  - Every coverage figure says which list it is on (spec §5.2).
  - `scripts/topup.py` adds random patterns that detect cell-pin faults the ATPG patterns miss (greedy, kept only
    if they detect something new).
  - `scripts/redundancy.py` then builds a SAT miter (Yosys `sat`) for each fault still left. It either proves
    the fault redundant (no input can detect it), or gives a witness pattern, which is confirmed in `cellsim.py`
    before it is added.
  - On `fifo` and `dbg`, every cell-pin fault ends either detected or proved undetectable.

## T2. OpenROAD crashes if the new scan ports are constrained too early (Tool)

- **Found by:** the first scan place-and-route run: a segmentation fault in the timing-driven global
  placement.
- **What:** the I/O delays of the new ports (`scan_enable_0`, `scan_in_*`, `scan_out_*`, `test_mode`) were set
  right after `execute_dft_plan`, before the second, timing-driven global placement. This OpenROAD build then
  crashes in that placement.
- **Done:** the constraints are set after it (`asic_flow/pnr.tcl`). They apply to every later step (resizing,
  clock tree, routing, sign-off timing), which is where they matter.

## T3. Yosys removed flip-flops from the ATPG model (Tool)

- **Found by:** `scripts/run_design.py` compares the flip-flop count of the gate model with the netlist's. On
  `dbg` the model had fewer.
- **What:** Yosys's optimizations remove a flip-flop whose D input is a constant (`opt_dff`), and one whose Q
  nothing reads in the model (after the test ports are tied). In a scan design every flip-flop is still loaded
  and unloaded through the chain, so all of them belong in the model.
- **Done:** `to_gates.tcl` sets `keep` on every flip-flop right after `techmap` and runs no `opt_dff`.
  `read_liberty` makes two flip-flops per cell (one for Q, one for Q_N); `netlist_to_bench.py` merges them.

## T4. A `force` on an input pin in Icarus forces the whole net (Tool)

- **Found by:** the injection check (`scripts/inject_check.py`) disagreed with `cellsim.py` on input-pin faults.
- **What:** Icarus collapses a module port onto the net connected to it, so forcing an instance's input port
  forces the driving net and every other load: a stem fault, not the branch fault that was meant.
- **Done:** input-pin faults are injected by rewiring the pin to a new constant wire in a copy of the netlist.
  Output-pin faults are still a `force`, since there the pin and the net are the same fault. FIFO: the two
  agree on 40 of 40 sampled faults.

## T5. A chain can end at a functional output (Flow)

- **Found by:** `scripts/chains.py` on the routed `dbg` netlist: "chain from scan_in_2 breaks after 1 cells".
- **What:** under `no_mix`, the single falling-edge flip-flop of `dbg` (the TAP's `tdo` register) gets a chain
  of its own. Its Q already drives the `tdo` output, so OpenROAD uses that port as the chain's scan-out and adds
  no `scan_out_2`. The tracer accepted only ports named `scan_out*`.
- **Done:** a chain may end at any output port; the chain record says `shared_out`. 570 of 570 flip-flops are
  then on 3 chains.

## T6. The MBIST bench missed a controller bug, and the expectation table had a mistake (Test)

- **Found by:** the mutation check of `scripts/run_mbist.py`: `checkerboard_not_inverted` was MISSED.
- **What:**
  - The detection matrix injects faults and runs each algorithm on the solid background only. The mutant
    writes the same checkerboard word to every address instead of inverting it on odd addresses. That changes
    nothing on the solid background.
  - It is not caught by checking that each written word is a background or its inverse either: 0x55 and 0xAA
    are each other's inverse.
- **Done:** the bench now has a reference model. It builds the expected RAM-port sequence (enable, write,
  address, data) from the algorithm table on its own. In 9 fault-free runs (3 algorithms × solid, checkerboard,
  both), every operation is compared. The mutant now fails 6 of them; 4 of 4 mutants are detected.
- **The table:** the textbook expectation for March B in `run_mbist.py` left out stuck-open faults (SOF), which
  van de Goor lists for March B. Its first element reads 0, writes 1 and reads 1 on each cell; a cell that
  returns the previous read fails that. The matrix measured 50/50, which showed the error.
- **One difference stays:** March B also detects every state-coupling fault (CFst) here, which the textbook
  does not claim. This bench's CFst is applied after writes only (`sram_fault_model.sv`), a weaker model than a
  true state fault, so the figure is a property of the model and is reported as such.

## T7. `-max_chains` alone did not set the number of chains, and one fix crashed OpenROAD (Tool)

- **Found by:** the chain sweep. On `fifo`, N = 4, 8 and 16 gave identical place-and-route results and the same
  4 chains (178, 178, 176 and 20 cells); `dbg` the same.
- **What:** OpenROAD's scan architect (`src/dft/src/architect/ScanArchitect.cpp`) computes the chains per clock
  edge as ceil(flip-flops / max_length), with a default `max_length` of 200 when none is given, and
  `-max_chains` only caps that. FIFO's 532 write-clock flip-flops give 3 chains and its 20 read-clock
  flip-flops 1, whatever N is above 3.
- **First fix, which crashed:** `-max_length 1`, so that the cap alone decides. Then each domain gets N chains of
  at most ceil(flip-flops / N) cells, filled greedily. For FIFO's 20 read-clock flip-flops at N = 8 that is 7
  chains of 3 (the last of 2) and **one empty chain**, and OpenROAD crashed (signal 11) stitching it, within
  5 seconds. Bisecting with fixed lengths (2, 3, 4, 5, 10 and 50 cells, up to 18 chains) never crashed; every
  crashing configuration had an empty chain.
- **Done:** `scripts/run_pnr_scan.sh` passes `ASIC_DFT_MAXLEN` = ceil(flip-flops of the largest clock-edge
  domain / N). That domain gets exactly N chains. A smaller domain gets as many chains as keep each one within
  that length, which is what test time depends on (the longest chain). Without the variable, `pnr.tcl` behaves
  as before. The first sweep is kept in `runs/<design>/maxlen200_default/`.
- **Also learned:** OpenROAD reads its Tcl script as it runs. Editing `pnr.tcl` during a run broke that run
  (`invalid command name "2.141"`); it was rerun.

## T8. The published FIFO row and this flow's no-scan baseline differ (Flow)

- **Found by:** the no-scan baseline that `scripts/run_pnr_scan.sh` reruns with the current `asic_flow/pnr.tcl`.
- **What:** the FIFO row published in `asic_flow` came from an earlier version of `pnr.tcl`. Its cell area is the
  same, but its Fmax is slightly different. The `dbg` baseline equals its published row.
- **Done:** every scan cost is measured against the baseline rerun by the same script
  (`runs/<design>/pnr_noscan_check/`), never against the published row.

## T9. The mission-mode check: built, and twice wrong before it was right (Test)

- **What it checks:** spec §7 asks that, with `scan_enable` = 0 and `test_mode` = 0, the scanned netlist behaves
  like the original. `scripts/mission_check.py` runs both netlists side by side in Icarus on the same random
  inputs and compares every output after every input change.
- **First version wrong:** the stimulus file was written with the ports in reverse order. The bits meant for
  the reset ports went to data inputs, so the resets toggled at random. The FIFO still showed 0 mismatches,
  but over a different stimulus than described.
- **Second problem:** on `dbg` the outputs changed at only 1 of 20,000 points. The JTAG reset `trst_n` was a
  random data input, so the TAP was reset half of the time and never reached a shift state. The check passed
  while comparing almost nothing.
- **Done:**
  - The bit order is fixed.
  - Reset-like inputs are listed per design (`MISSION_RESETS` in `run_design.py`: `trst_n` for `dbg`).
  - The check counts and records the points at which the original's outputs changed (`active`), and the
    points with an X. A result with no activity cannot pass unnoticed.
  - Forcing `scan_enable` or `test_mode` to 1 in the same bench must make it fail. `--negative` runs that
    control and records the mismatch counts (`docs/results.md` §5).
- **Limit:** random inputs leave some behaviour rare. For example, on the FIFO the faster write clock keeps it
  full, so the full and empty flags change only a few times. A formal equivalence check would not have that
  limit; with the routed netlist's buffering and resizing, it was not attempted.

## T10. Atalanta crashes on the three large designs (Tool)

- **Found by:** step 3 of `scripts/run_design.py`:
  - on `rv32`, Atalanta ended with signal 11 after 38 min 47 s (`runs/rv32/atpg_probe/atalanta.time`);
  - on `fft` and `kf`, it printed no summary after 19 min 54 s and 24 min 38 s (`runs/logs/*_step3.time`).
  The flow's command piped Atalanta into `grep`, so the failure first showed only as grep's "no lines" exit
  status; the flow now keeps Atalanta's own exit status and the end of its error output (`atpg/atalanta.err`).
- **First suspected cause (from the source, `third_party/atalanta`):**
  - Atalanta stores the patterns it generates before compaction in static arrays of `MAXTEST / 10` = 1,000
    packets of 32, so 32,000 patterns at most, and nothing checks that bound when the packet counter advances
    (`sim.cpp`).
  - The large designs have far more faults than the small ones, whose runs needed 2,585 and 2,505 patterns before
    compaction. Writing past the store corrupts other data, and the crash comes later.
  - **The confirming run did not confirm it.** The diagnosis build (`third_party/atalanta_chk`: the original
    limits plus the bound check only) crashed on `kf` with signal 11 after 41 min 14 s, and the bound check never
    fired (`runs/kf/atpg_chk_diagnosis/atalanta.err`). So the pattern store did not overflow, at least not
    through the counter that was checked, and the cause stated above is wrong or incomplete.
  - Second hypothesis: a stack overflow. Both crashes come late, in the compaction that follows test
    generation. Its `randomizePatterns_FSIM` puts two arrays of `MAXTEST` × 32 integers (2.56 MB) on the 8 MB
    stack. The larger build overflowed the stack at once until those arrays were made `static`. **Refuted:** with
    an unlimited stack the diagnosis build still crashed with signal 11, after 1 h 9 min
    (`runs/kf/atpg_chk_stack/`).
  - Back to the first cause, with a hole in its test. The pattern counter advances in a *third* place: in test
    generation itself, right after `fill_patterns` writes the new pattern into the store (`sim.cpp`). The
    diagnosis build had checked only the two places in the fault simulation. `kf` needs 54,016 patterns before
    compaction, far over the 32,000 the original stores, so this place is the likely overflow. The diagnosis
    build now checks it too. **Confirmed:** its run on `kf` stopped at that check with "pattern store full (1000
    packets of 32 = MAXTEST/10, test generation)" and exit code 3, before any crash (`runs/kf/atpg_chk3/`). So the
    original crashes because test generation writes past its 32,000-pattern store. The two earlier diagnosis
    runs were wrong tests of a right idea, and of a wrong one.
  - The larger store (160,000 patterns) holds what `fft` (36,673) and `kf` (54,016) need. `atalanta_big`
    gets the same third check once its current runs have finished. Until then, each large run's pattern count
    before compaction is checked against 160,000 by hand.
- **Done:** `third_party/atalanta_big` is the same source with:
  - a 5× larger store (`MAXTEST` 50,000, so 160,000 patterns before compaction);
  - `MAXPI` lowered to 40,000 to keep the arrays near 3.2 GB of virtual memory (the largest model has about
    25,500 inputs);
  - the bound check, which stops with "pattern store full" and exit code 3 instead of corrupting memory;
  - two local arrays made `static` (at the larger limit, 6.4 MB each overflowed the 8 MB stack: the first build
    crashed at once).
  Every change is listed in its `README_BIG.md`. On `fifo` and `dbg` its pattern files are byte-identical to
  the original's. `run_design.py` uses it with `DFT_ATALANTA=big` and records which binary made each result.
- **A second defect, found only because the coverage was measured independently.** The first `fft` run of the
  larger build reported 99.947 % fault coverage. But step 4 measured 28.4 % cell-pin coverage for its 2,744
  patterns (95 % interval 26.5–30.4 %, on the 2,000-fault sample). On the FIFO, the two figures differ by under
  1 %.
  - Atalanta's own log had said so, in a line the flow did not read:
    `Error in test compaction: iNoPatterns=36673, iNoDetected=366678, iNoDetectedAfterCompact=115692`.
    So the compacted patterns it wrote detect less than a third of the faults it counted. The 99.947 % is the
    coverage *before* compaction. `kf` printed the same error (63,307 of 258,665 faults still detected).
  - Cause, in the source: the shuffle step of compaction (`randomizePatterns_FSIM`, `sim.cpp`) starts with
    `iNoPI = 3357; //what the hell is this??`. That overrides the real number of inputs, so it reorders only the
    first 3,357 inputs of each pattern. Every input above that keeps the value of a different pattern.
  - The pattern files show it. The FIFO and dbg patterns have no input that is the same in every pattern; `fft`
    had 6,253 such inputs (it has 9,541 inputs, 6,184 of them above 3,357), and `kf` had 5,124 (5,456 above).
  - The FIFO (586 inputs) and dbg (722) are below the limit, so their results are not affected.
  - **Done:** the override is removed in `third_party/atalanta_big` (the original line is quoted in a comment
    there). Its pattern files for `fifo` and `dbg` are still byte-identical to
    the original's.
  - `fft`, `kf` and `rv32` are run again from step 3. `rv32`'s first run was stopped, since it would have had
    the same defect. The wrong results are kept in `runs/<design>/atpg_shuffle_bug/`.
  - `run_design.py` now fails step 3 if Atalanta prints "Error in test compaction".
  - **The cost of not checking:** the random top-up had hidden the defect. It added 1,485 patterns and brought the
    `fft` sample to 99.7 %, so the end result was valid but much larger than needed. Atalanta's printed coverage
    is not, by itself, evidence for its pattern file.

## T11. The scan bench raced the debug module's falling-edge flip-flop (Test, fixed in the bench)

- **Found by:** step 6 on `dbg`, with the first clocking of `scripts/pattern2tb.py`: the flush test gave 361 mismatching cycles, and the replay 32 unload and
  55 primary-output mismatches. The FIFO, with rising-edge flip-flops only, passed on the same bench. (These counts
  are from that run's step-6 printout. Its result files were overwritten by the rerun.)
- **Cause:** the JTAG `tdo` register of `rv_debug_top` is clocked on the falling edge (`CLK_N`), as JTAG requires.
  The first bench idled the test clock low and changed scan-in at the falling edge. So the falling-edge flip-flop
  sampled its input at the same instant it changed, and in shift it took the new value with no delay. In capture
  it sampled half a cycle after the rising-edge flip-flops had already changed. Atalanta's full-scan model has one
  capture instant for every flip-flop, so the chip and the model disagreed.
- **Done:** the test clock now idles high, and each cycle falls, then rises, 5 ns apart. Inputs change and outputs
  are sampled 5 ns away from both edges. The falling-edge flip-flop then captures from the same state as the
  rising-edge ones, as the model assumes.
  - This holds only while no other cell reads a falling-edge flip-flop's output. The bench now checks that and
    refuses any design where it is not so. On `dbg` the `tdo` flip-flop drives only the `tdo` pin.
  - A real tester would do the same thing with a timing set: a return-to-one clock waveform.
- **Result:** `dbg` with N = 1, 4, 8 and 16 (3, 8, 14 and 27 chains) passes the flush test and the replay of
  all 2,030 patterns with 0 mismatches (`docs/results.md` §5). The FIFO results are unchanged.

## T12. OpenROAD crashes in timing-driven placement on the three scanned large designs (Tool, worked around)

- **Found by:** all three large scan runs with N = 16 ended with signal 11, at the same point and with the same
  stack addresses: `rv32` after 1,023 s, `kf` after 162 s, `fft` after 548 s. Their logs are kept in
  `runs/<design>/crash_default_gpl/pnr_scan_16/`. The FIFO and dbg scan runs, and the large designs' no-scan
  baselines, finished normally with the same script.
  - `execute_dft_plan` had completed: 16 chains of at most 1,572 flip-flops.
  - The crash came in the second, timing-driven global placement, in its first iteration that keeps the
    resizer's changes. It came right after the `GPL-0106` worst-slack line. The published `rv32` run prints
    `GPL-0107` at that point and goes on.
- **Cause: not proven.** The stack trace has no usable symbols. That iteration (`gpl/src/timingBase.cpp`, read
  in the OpenROAD source) runs `repair_design` on the real design. Here it removed 3,743 buffers and inserted
  4,459. It then reads every placement net's design net to weight it by slack. A net deleted by the repair would
  crash exactly there, but this was not confirmed. Whether the crash repeats on an identical rerun was not
  tried (17 minutes per attempt, with the machine full).
- **Done:** `scripts/openroad_gpl_virtual.sh` runs OpenROAD with `global_placement`'s timing-driven calls given
  `-keep_resize_below_overflow 0`. Every timing-driven iteration is then virtual: the resizer's changes are
  used to weight the nets and then reverted. This is the option OpenROAD documents for that choice.
  - `asic_flow/pnr.tcl` is not changed: the wrapper renames `global_placement` and sources the flow script.
    Checked on a small script: only the timing-driven call gets the option.
  - For `fft`, `kf` and `rv32`, the scan run *and its no-scan baseline* both use it, so the two still differ
    only by scan (T8). The FIFO and dbg use the default.
  - The `fft` and `kf` baselines made with the default before this was found are kept in
    `runs/<design>/pnr_noscan_default_gpl/`. Compared with the new baselines, they measure what the option itself
    changes.
- **Cost:** the large designs' placement is not made the same way as their published chips, so their scan cost is
  measured against their own baselines only. The later `repair_design` and timing repair of the flow still run on
  the real design.
- **Result:** all six runs with the option (three baselines, three scan runs) finished, exit 0, 0 routing
  DRC violations. None reached the crash point's failure: each log shows the two timing-driven iterations as
  `virtual: true`.
  - What the option itself changes, from the no-scan runs (`summary.txt`, `times.txt`):

    | Design | Placement | Cells | Utilization | WNS (ns) | Hold WNS (ns) | Antenna | Total time (s) |
    |---|---|---|---|---|---|---|---|
    | `fft` | default | 73,006 | 42.8 % | 0.436 | 0.352 | 2 | 5,889 |
    | `fft` | virtual timing-driven | 73,542 | 44.4 % | 0.299 | 0.294 | 0 | 5,717 |
    | `kf` | default | 53,527 | 43.1 % | 0.365 | 0.311 | 2 | 7,071 |
    | `kf` | virtual timing-driven | 53,626 | 44.9 % | 0.307 | 0.283 | 2 | 8,009 |
    | `rv32` | virtual timing-driven | 82,288 | 47.4 % | 0.039 | 0.462 | 2 | 11,696 |

    `rv32` has no default-setting baseline: that run is the one that crashed. With the option, placement gives
    up the resizing that timing-driven placement would keep, which here costs 0.06–0.14 ns of slack and about
    1–2 points of utilization. All still meet timing.
  - The scan runs are compared with these baselines in the cost table; the one that misses timing is T18.

## T13. The fault-injection netlist did not compile on the debug module (Flow, fixed)

- **Found by:** step 7 on `dbg` stopped with exit 1. Icarus reported a syntax error in the rewired copy of the
  netlist (`runs/dbg/pnr_scan_1/inject_check/final_inj.v`).
- **Cause:** an input-pin fault is injected by rewiring the pin to
  `assign dft_fw_k = (tb_scan.fault_id == k) ? <stuck value> : <net>;` (T4). When the net is a Verilog
  *escaped identifier* such as `\u_dm.dmactive`, the name ends only at a space, so the `;` became part of the
  name. On the FIFO, the sampled faults happened not to use such a net.
- **Done:** `scripts/inject_check.py` writes a space before the `;`. That is harmless for ordinary names. Step 7 was rerun on `dbg`.

## T14. The scan bench could not name `kf_top`'s memory ports (Flow, fixed)

- **Found by:** step 6 on `kf`. The generated bench (`runs/kf/pnr_scan_16/replay/tb_scan.sv`) did not compile:
  Icarus reported a syntax error and "`sram9__u_core` has already been declared".
- **Cause:** the Kalman filter's memories are outside the synthesized netlist, so their interface signals are
  ports of `kf_top`. Yosys gave those ports names such as `\sram9__u_core.ra `, which are Verilog *escaped
  identifiers*. `scripts/pattern2tb.py` and `scripts/mission_check.py` wrote every port name bare. Bare, the
  `.` in such a name splits it, so it no longer names one signal. The FIFO, dbg and FFT have no such ports. This
  is the same class of bug as T13, in other scripts.
- **Done:** `scripts/netlist.py` has two helpers:
  - `tb_name` gives each port a plain name for the bench's own signal (`tbp_sram9__u_core_ra`);
  - `port_ref` writes the escaped name, with its closing space, in the connection to the design.
  Both bench generators use them, and `pattern2tb.py` stops if two ports would get the same bench name. On dbg, the regenerated bench is byte-identical to
  the previous one.

## T15. OpenROAD's netlist of the Kalman filter has wires driven twice (Tool, worked around for simulation)

- **Found by:** the `kf` replay (step 6). The flush test passed, and so did the unload of all 200 patterns, with
  0 mismatches. But every pattern failed on its primary outputs. A 3-pattern copy of the bench printed the
  failing bits, and they fell into two groups.
- **Group 1: 288 bits of the memories' write-address ports (`sramN__u_core.wa`) were X in simulation.**
  - The layout is correct. In `final.def` the gate `_58365_` drives an internal net *named*
    `sram0__u_core.wa[1]`, which feeds buffers. The port `wa[1]` itself is on another net,
    `sram0__u_core.wa[17]`, together with `wa[9]`, `wa[17]` and `wa[25]`, and one buffer drives that net.
  - In Verilog, a port bit and a net of the same name are one wire. So `write_verilog` produced a netlist where
    `wa[1]` is driven by that gate *and* by `assign wa[1] = wa[17]`. Two drivers that disagree give X.
  - 6 nets of the scan run, 5 of its no-scan baseline and 7 of the published `kf` chip
    (`asic_flow/runs/kf/pnr`) have this. The other four published chips have none, and neither have the `fft`
    and `rv32` baselines. So it comes from the place-and-route flow, not from scan, and it predates this project.
- **Group 2: the 12 memory clock outputs (`sramN__clk`) were 1 where the model expects 0.**
  - They are buffered copies of the clock. Since T11 the test clock idles high, so they show 1 when the outputs
    are compared; the model has no clock.
  - Not a logic response, so they are not compared. `pattern2tb.py` finds them by tracing each output back
    through buffers and assigns to a clock port, and reports the count (`clock_outputs_not_compared`).
- **Done for group 1:** `scripts/sim_netlist.tcl` reads `routed.odb` and renames each net that has a port's name
  but is not on that port. It then writes `final_sim.v`, with the same filler-cell removal as `final.v`. The
  layout is not changed and the database is not saved.
  - Checked on `kf`: the same 73,601 cells, 0 nets driven twice (6 before), and every other connection equal.
  - Steps 6–8 now simulate `final_sim.v`. `run_design.py` makes it and records how many nets were renamed
    and how many of those connect to anything.
  - On the FIFO and dbg scan runs every renamed net is empty: one leftover per chain from scan stitching. So
    their earlier results, made on `final.v`, are unaffected.
- **For Project 7:** the published `kf` layout is unaffected. But its Verilog netlist cannot be simulated
  as is, and anything that reads it as a netlist would see the double drivers. Project 7 did not simulate it,
  so no published result changes.
- **Also found:** the first `kf` run went on to fault injection after its replay had failed, using the faulty
  netlist. It was stopped and its partial output discarded.

## T16. Fault injection on the large designs was planned to take about 11 hours (Flow, changed)

- **What happened:** the first `kf` injection check gave every one of its 41 simulations (1 fault-free, 40
  with one fault each) the full 200 replay patterns. One such simulation takes about an hour on `kf` (the
  replay itself took 3,622 s). They ran 4 at a time, and the fault-free one ran first, alone. That adds up to
  roughly 11 hours.
- **Why:** the injection check reused the replay's pattern count, which is fine on the FIFO and the debug
  module (seconds per simulation) and not on a design with 533-flip-flop chains.
- **Change:** `run_design.py` got `--inject-count` (patterns per fault) and `--inject-jobs` (simulations at
  once), and `inject_check.py` now runs the fault-free simulation in the same pool as the faulty ones.
  - The large designs use 50 patterns per fault and 8 simulations at once. The FIFO and dbg used 100.
  - **Alternative:** keep 200 patterns. It would detect more of the 40 sampled faults but would cost about 4
    times as long, and it tests nothing new: the check is whether the fault simulator's prediction (detected
    or not) matches the gate-level simulation for each sampled fault, on the same patterns. Fewer patterns
    give fewer detected faults to compare, not a weaker comparison.
  - On `rv32` one simulation of 50 patterns took about 80 minutes, so its injection was started by hand
    (`inject_check.py`, the same arguments as step 7, 11 simulations at once) alongside its step 6 replay, and its
    `inject.json` was merged into `results.json` the way step 7 does. The replay took 13,326 s; the injection
    finished about 2 hours after it. Result: 40/40 verdicts agree, 12 of the 40 faults detected.
  - **Cost:** the stopped run lost 42 minutes; no faulty simulation had finished. The step 6 replay result was
    already saved and is unaffected. Its log is kept as `runs/logs/kf_step678_inject200_stopped.log`.

## T17. The mission-mode check drove the Kalman filter's and the FFT's reset as random data (Flow, fixed)

- **What happened:** `kf` and `fft` have a synchronous reset, `rst_n`. ATPG drives a synchronous reset like
  any other input, so the design-rule step does not list it among the signals held in test mode. The
  mission-mode check took its reset list from there, so it toggled `rst_n` at random like a data input. The
  design was put back into reset about every second clock and never got far from its reset state.
  - The first `kf` result was 0 mismatches over 5,000 input changes. It was a weak check, not a wrong one.
- **Fix:** `run_design.py` now names these resets (`MISSION_RESETS`: `rst_n` for `kf` and `fft`), the same
  way as `trst_n` on the debug module. The check then holds reset inactive apart from the first 5 input
  changes and about 1 change in 500. RV32I has an asynchronous reset, which was already listed.
- **Rerun on `kf`:** 0 mismatches over 5,000 input changes on 73 outputs, with outputs changing at 3,000
  points. The negative control still fails as it should: with `scan_enable_0` forced to 1, 4,998 of the 5,000 points mismatch (4,992 before).
- **What `x_points = 5000` means here:** it counts points at which any bit of any output is X. A
  per-output count (a one-off copy of the bench) showed:
  - the 13 interface outputs are X only at the first 2 points, before the first reset, apart from the
    register read data `s_axil_rdata`, which is X at 148 points;
  - the memory macros' read-address ports (`sramN__u_core_ra`, `addr_bc`) are X at every point. They come
    from registers without a reset that random interface traffic never loads. X on both sides compares
    equal, so the check says nothing about those ports.
  - **Cost:** the check covers `kf`'s interface outputs and memory write ports, not its memory read
    addresses. Covering those would need a stimulus that runs the filter, as Project 6's own testbench does.
- **`fft`:** its run had already started its mission step with the old reset list, so step 8 was rerun.
  - Old reset list: 0 mismatches, outputs changing at 3,330 points, X at all 5,000.
  - Rerun: 0 mismatches over 5,000 input changes on 23 outputs, outputs changing at 3,008 points, X at 1,182.
    Negative control: 4,998 of 5,000 points mismatch with `scan_enable_0` forced to 1.
- **`rv32`** (asynchronous reset, so not affected by the fix): 0 mismatches over 5,000 input changes on 32
  outputs, outputs changing at 3,003 points, X at 2,759; with `scan_enable_0` forced to 1, 4,803 points
  mismatch. A per-output count showed the X is on the memory and MMIO bus outputs (`u_ram__*`, `mmio_*`),
  each X at 2,553–2,702 of the 5,000 points: the core runs random instruction words and reads registers that
  have no reset, and their X reaches the addresses and data it puts on the bus. At those points the bit is X on
  both sides and is not checked; at the rest it is.

## T18. The Kalman filter's scan layout misses timing by 48 ps (Result, not fixed)

- **What happened:** `kf`'s 16-chain scan run finished cleanly (exit 0, 0 routing DRC violations) but its
  setup slack is −0.048 ns (total −0.066 ns) on the 15 ns clock: 66.5 MHz reachable against 66.7 MHz asked
  for. Its no-scan baseline, placed the same way, has +0.307 ns. It was noticed only when the results were
  tabulated, not when the run ended: the flow checks the exit code and DRC, not the slack.
- **Where:** 2 endpoints fail (−0.048 and −0.017 ns), both from the same start flip-flop. The path is ordinary
  logic, not a scan path: the flip-flop drives a high-fanout select signal through two long buffer trees and
  two levels of multiplexers before reaching an adder. The start flip-flop is now a scan flip-flop
  (`sdfxtp_4`), whose clock-to-output delay is a little longer, and scan stitching moved cells.
- **Alternatives:**
  - rerun the layout with more timing-repair effort, or with a scan order that keeps chains away from this
    logic: about 3 hours for a run, with no guarantee;
  - a post-route `repair_timing` on the saved layout: faster, but it changes the published comparison's flow.
  - Not done, because the user asked for the run to finish fast. The miss is reported as it is.
- **Cost:** for `kf`, scan costs 0.355 ns of slack on this path (+0.307 to −0.048 ns). As built, the scanned
  `kf` runs at 66.5 MHz, not 66.7 MHz. The flow should have flagged negative slack when the run ended; that
  check is now done when results are tabulated.
