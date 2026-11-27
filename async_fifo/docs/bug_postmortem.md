# Bug postmortem — async_fifo

Two kinds of entries, kept apart on purpose:

* **Development bugs** (B*, H*): real defects found while building and
  verifying this repository. B = synthesizable RTL, H = verification harness.
* **Injected validation defects** (M*, and the two `fault_injection/`
  designs): deliberately broken variants used to prove that the checks can
  fail. They are not bugs and are reported in §3 and in `cdc_analysis.md`.

No entry is invented: every symptom below was observed in a run whose log or
JSON is named, and every fix has a regression run that covers it.

## 1. Development bugs — RTL

### B1 — `axis_async_fifo` drove TLAST while TVALID was low

| Field | Value |
| --- | --- |
| Symptom | `axis_protocol_sva` rule 4 "TLAST asserted without TVALID" on the `m_axis` port, 3 failures in one run |
| Exposing test | `run_regression.py --suite smoke`, run `0003_axis_d33_a8_w7_r13_mix_s1003` (axis_async_fifo, DATA_WIDTH 32 + TLAST, depth 256, write 7 ns / read 13 ns, mixed profile) |
| Failing seed | 1003 |
| First failure | 86.0 ns (log `results/regression/smoke/logs/0003_*.log` of that run, before the fix) |
| Relevant state | `rempty = 1` (FIFO empty), `raddr` pointing at a location that still held an old word with its TLAST bit set |
| Root cause | `m_axis_tlast` was wired straight to `rdata[DATA_WIDTH]` = `mem[raddr]`. The combinational read port always shows the head location; while the FIFO is empty that location holds a stale (already-read or never-written) word, whose TLAST bit can be 1. |
| Why it occurred | The wrapper was written as "pure wiring" from the first-word fall-through argument (`rdata` is the head whenever `rempty` is low), and the argument was only applied to TVALID. The TLAST-only-with-TVALID rule makes TLAST an exception: it is a payload bit with a protocol rule attached. |
| Why the implementation allowed it | Nothing else in the RTL depends on TLAST, and TDATA has no such rule, so the stale value is harmless except to a checker or a consumer that samples TLAST without TVALID. |
| Fix | `m_axis_tlast = rdata[DATA_WIDTH] && !rempty` (one AND gate). TDATA stays ungated. |
| Regression | The same smoke run (now PASS), plus every `axis_*` configuration of the full regression, where `axis_protocol_sva` is bound to both ports. |

### B2 — `input logic` ports with `` `default_nettype none `` are illegal

| Field | Value |
| --- | --- |
| Symptom | Vivado 2026.1 `synth_design` stopped with `[Synth 8-6735] net type must be explicitly specified for 'clk' when default_nettype is none` on every input port of every RTL file |
| Exposing test | First Vivado run (`fpga/vivado/run_vivado.tcl`, baseline configuration) |
| Root cause | IEEE 1800-2017 §23.2.2.3: an `input` port declared with a data type (`logic`) but no net type takes the default net type; with `` `default_nettype none `` there is none, so the declaration is an error. Verilator 5.030 and Icarus 13 accept it silently, which is why the lint gate (`-Wall`) stayed clean. |
| Why it occurred | The RTL predates any run of a strict, synthesis-grade frontend; both tools used until then are permissive on this rule. |
| Fix | Every input port is now `input wire logic` (the form Project 2 already uses). Outputs stay `output logic` (a variable, which is legal). |
| Regression | The Vivado and Yosys (slang) flows in `run_parameter_sweep.py` compile every RTL file of every configuration. |

### B3 — CDC max-delay / bus-skew constraints missed one pointer bit

| Field | Value |
| --- | --- |
| Symptom | No tool error. A check of the constraint's object lists showed `get_cells ... *u_wptr_full/wptr_gray_reg*` returning 4 cells for a 5-bit Gray pointer, and `report_cdc` listed the exception column for the pointer crossings as `None` |
| Exposing test | Interactive check of the filter patterns during the MTBF work (baseline configuration, Vivado 2026.1) |
| Root cause | Gray bit N equals binary bit N (G[N] = B[N]). Vivado merges the two equivalent flops, so the MSB of the crossing launches from `wptr_bin_reg[4]`. The constraints named their launch cells by the Gray register name and therefore did not cover the MSB path: it was timed as an ordinary unconstrained asynchronous path, with neither the max-delay nor the bus-skew bound. |
| Why it occurred | Constraint written from the RTL names, not from the netlist. |
| Fix | Anchor on the capture flops (first synchronizer stage) and derive the launch cells with `all_fanin -startpoints_only` from their D pins; `run_vivado.tcl` writes the resolved cell lists to `cdc_constraint_cells.txt` (5 + 5 cells for the baseline, including `wptr_bin_reg[4]` / `rptr_bin_reg[4]`), and `report_cdc` now shows `Max Delay Datapath Only` on both crossings. |
| Regression | Every Vivado run of `run_parameter_sweep.py` records `cdc_constraint_cells.txt`; the sweep checks that each list has ADDR_WIDTH + 1 cells. |
| Consequence for Project 3 | The XDC snippet in `docs/interface.md` uses the derived form. |

## 2. Development bugs — verification harness

### H1 — burst traffic generator could go idle for 2^32 cycles

| Field | Value |
| --- | --- |
| Symptom | Watchdog "no progress for 20000 slow cycles (deadlock)"; the writer stopped requesting after 65 attempts while the FIFO was empty |
| Exposing test | `tb_async_fifo` (baseline, write 10 ns / read 13 ns), `+PROFILE=1` (burst), seed 1, 3000 writes |
| Root cause | `traffic_shaper::burst()` drew the length of an "off" period from `[0, depth]`, then decremented the unsigned counter. A drawn length of 0 wrapped it to 2^32 − 1. |
| Fix | Redraw until a non-empty period is drawn (on periods are at least 1 cycle, so this terminates). |
| Regression | Every burst / mix / random-reset run of the full regression. |
| Note | The DUT was not involved; the watchdog exists precisely to turn a hang into a diagnosable failure. |

### H2 — stimulus driven on the active clock edge raced the DUT

| Field | Value |
| --- | --- |
| Symptom | `a_wptr_hold` "wptr moved without winc", then `a_wptr_advance`, and the read-side mirror, in the latency bench only |
| Exposing test | `+PROFILE=20` (latency bench), seed 20 |
| Waveform | `sim/build/.../lat.vcd`: at 154.764 ns `winc` and `wptr_bin` change at the *same* write-clock edge, i.e. the DUT consumed a `winc` that the testbench set in response to that edge |
| Root cause | The bench task drove `winc <= 1` (non-blocking) right after waking on `@(posedge wclk)`. IEEE scheduling makes the DUT sample the old value, but under Verilator 5.030 a timing coroutine's NBA can commit before the `always_ff` of the same edge evaluates. The monitors sampled the old value, the DUT the new one, and the assertions caught the disagreement. |
| Fix | Clocking-block discipline everywhere: sample at the edge, drive 0.1 ps after it (`DRIVE_SKEW`) with blocking assignments. Added an end-of-run check that the monitors' accepted-operation counts equal the DUT's binary pointers (mod 2^(N+1)), so a sampling race can never pass silently. |
| Regression | All runs check `monitor_inconsistent == 0`. |

### H3 — power-on reset never produced an edge in a 2-state simulator

| Field | Value |
| --- | --- |
| Symptom | `a_rreset_values` "read-domain state not at reset values during reset" at the first read-clock edge of every run |
| Root cause | Verilator starts every variable at 0. `arst_n`, then the `rst_sync` outputs, started at 0 and stayed there, so no falling edge ever reached the DUT's asynchronous resets; the flops kept their 2-state initial value (`rempty = 0`) until their first clock edge evaluated the reset branch. In hardware, and in a 4-state simulator (X → 0 is a falling edge), the reset is applied immediately. |
| Fix | The testbench starts `arst_n` high and drops it 0.5 ps later, and initializes both reset-synchronizer chains to the released state at time 0 (modelling an unknown power-up value). `rst_sync_sva` ignores that time-0 initialization. |
| Regression | `a_wreset_values` / `a_rreset_values` pass in every run. |

### H4 — `rst_sync_sva` sampled before the asynchronous clear landed

| Field | Value |
| --- | --- |
| Symptom | "rst_n still high after arst_n fell" on the first reset of a random-reset run |
| Root cause | The check waited `#0` after `negedge arst_n`; `#0` resumes in the inactive region, before the NBA region in which the flop's asynchronous clear updates `rst_n`. |
| Fix | Wait 0.1 ps (resets are asserted at half-picosecond offsets, so no clock edge can intervene). |
| Regression | Every random-reset run (dozens of mid-traffic resets each). |

### H5 — AXI4-Stream hold rule starved the fill/drain sequencer

| Field | Value |
| --- | --- |
| Symptom | 32 of 1188 full-regression runs failed with "missing words at end of run" and a watchdog deadlock; reads accepted = 0 |
| Exposing test | `run_regression.py --suite full` (first pass): all 32 were `axis_*` configurations with the fill_drain profile or the mix profile (which contains fill_drain segments), e.g. `0996_axis_d33_a8_w5_r11_fill_drain_s100996` |
| Root cause | In AXI4-Stream mode the write driver holds an un-accepted beat (`tvalid && !tready`) and skipped `traffic_shaper::next_wr()` while holding. The fill phase ends only when `next_wr()` observes `wfull`, so the writer held forever while the reader waited for a drain phase that never started. A pure harness defect: the DUT was full and correct. |
| Fix | While holding, the driver still calls `next_wr()` (the shaper observes the flag and advances its phases) and ignores the decision, which the protocol overrides. |
| Regression | The full regression second pass: 1188/1188 PASS. |

### H6 — a livelocked design kept the run alive forever

| Field | Value |
| --- | --- |
| Symptom | Mutation campaign runs of mutant M3 (empty flag from the current pointer) still running after 24 CPU-minutes |
| Root cause | The mutant underflows on every read, so the reader keeps "making progress" (accepting reads of garbage) and the no-progress watchdog never fires; the writer, blocked by the corrupted occupancy, never reaches the target count. |
| Fix | `+MAX_ERRORS` (default 100) ends a run once scoreboard plus assertion errors exceed the limit, and `+MAX_SLOW_CYC` bounds simulated time absolutely. |
| Regression | Mutation campaign: every mutant run now terminates (11/11 mutants detected). |

### H7 — latency bench read from a FIFO its reader could not see yet

| Field | Value |
| --- | --- |
| Symptom | One latency-profile run (SYNC_STAGES 3, write 10 ns / read 100 ns, seed 60307) ran for minutes of wall time without finishing; simulated time kept advancing |
| Waveform | traced rerun: the FIFO fills to full at 3574 ns; the bench raises `rinc` at 3709.7 ns, but at the next read edge (3810.05 ns) the sampled `rempty` is still 1 (the write pointer had not finished crossing), so the read is rejected and `wfull` never falls |
| Root cause | Flag-release phase of the latency bench: after filling from the fast side it waited a random 2–6 read edges and then issued a single read. The reader needs SYNC_STAGES + 1 read edges to see the first word (4 here), so a draw of 2 or 3 issued the read while the FIFO still looked empty. The wait for `wfull` to fall had no exit, and the bench loops did not consult the watchdog flag. |
| Fix | Wait for `rempty` low before the read, then a random 0–4 extra edges; every wait loop of the latency bench also exits on the watchdog's deadlock flag. |
| Regression | The latency profile script: every clock pair at SYNC_STAGES 2 and 3. |

### H8 — VCD showed driven inputs up to a clock period late

| Field | Value |
| --- | --- |
| Symptom | In the broken-sync waveform, `wptr_gray_next` stepped while `wptr_bin` was unchanged and `winc` was drawn low: impossible, since the look-ahead pointer only moves with `winc` |
| Diagnosis | The raw VCD records `winc` (and `wdata`) rising at 682.284 ns, one write period after the 582.679 ns at which the DUT reacted to it; `rinc` is recorded as constant 1 while the read side kept toggling. The DUT logic and every check saw the right values (simulation results unaffected, confirmed by the monitor/pointer consistency check). Verilator 5.030 does not flag trace activity for interface variables written by class code through a virtual interface, so their trace values are only refreshed when something else in the same trace block changes. A plain `always_comb` copy was aliased to the same trace code and showed the same lag. |
| Fix | Trace mirrors `mon_winc`, `mon_rinc`, `mon_wdata` in `tb_async_fifo`, updated by an event-triggered process with a side effect so they are real, separately traced signals; the waveform script plots them. Verified in the VCD: `mon_winc` rises at 582.6791 ns, together with `wptr_gray_next`. |
| Regression | `make_waveforms.py` (all four waveforms) |
| Note | A tooling defect that only affects waveform evidence; recorded because a waveform that contradicts the logic it shows is exactly the kind of evidence this project must not publish. |

### H9 — run-length limit too short for a depth-2 FIFO under long idle traffic

| Field | Value |
| --- | --- |
| Symptom | One full-regression run (`d8_a1`, `w100M_r99M5`, `long_idle`, seed 100977) failed with "run limit: 700000 slow cycles simulated": 1304 of 1500 writes done, 1304 compared, 0 mismatches, 0 assertion failures |
| Diagnosis | The H6 limit was a flat 400 slow cycles per target write. `long_idle` alternates bursts of 1..DEPTH words with 200..1000-cycle gaps on each side, so at DEPTH = 2 a word costs about 1200/(DEPTH+1) = 400 cycles even before the reader's bursts miss the writer's. The limit sat at the expected cost, so it fired on an unlucky seed. The DUT was making progress the whole time (the no-progress watchdog never fired). |
| Fix | For `long_idle` the limit gets an extra 2400 × writes / (DEPTH + 1) cycles. The flat term still catches livelock in the other profiles. |
| Regression | `run_regression.py --suite full`: 1188/1188 |
| Note | A harness budget, not a DUT defect. Recorded because a limit set at the expected cost of a test fails at random, and a random failure that gets waved away is how a real one gets missed later. |

### F1 — `(* anyconst *)` silently ignored by the yosys-slang frontend

| Field | Value |
| --- | --- |
| Symptom | Bounded proof `bmc_a2` reported a counterexample at step 8 for `p3_read_after_write` / `p3_data_matches` |
| Diagnosis | The counterexample trace shows a write at pointer 000 that did not toggle the tracked-word flag, and a read at pointer 000 later; the "constant" tracked pointer `f_ptr` was absent from the trace. The attribute was dropped and `f_ptr` became a free input that changed between the write and the read. `$anyconst` and `rand const` are rejected by this frontend. |
| Fix | Build the constant from first principles: a register with no initializer that only reloads itself starts at a solver-chosen value and keeps it. |
| Regression | `run_formal.py` mutant sanity check: the properties fail on the functional mutants and pass on the correct RTL. |
| Note | A property-setup bug, not an RTL bug; recorded because a spurious counterexample is exactly as misleading as a spurious pass. |

## 3. Injected validation defects

Filled in by `scripts/mutation_test.py` and `scripts/run_cdc_faults.py`
(see the tables generated into `docs/cdc_analysis.md` and the README).
