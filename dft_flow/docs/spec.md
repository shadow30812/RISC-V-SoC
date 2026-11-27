# dft_flow v1.0: specification (Project 9, Phase 1)

This is the contract for Project 9: what is made testable, how, what each number counts, and what is left out.
Where this document departs from the project's original plan, the change is listed in §9 with its reason.

## 1. Designs

The five designs that `asic_flow` takes through Sky130, read from `asic_flow/runs/<design>/synth/netlist.v`
and never modified there. Facts re-checked by `scripts/dft_drc.py` on 2026-11-15:

| Design | Top | Cells | Flip-flops (by cell) | Clocks (edge: flip-flops) | Async set / reset | Cut-out memories |
| --- | --- | --- | --- | --- | --- | --- |
| `fifo` (P1) | `async_fifo` | 838 | 552 (512 `edfxtp`, 39 `dfrtp`, 1 `dfstp`) | wclk rising 532, rclk rising 20 | from ports `wrst_n` / `rrst_n` | none |
| `dbg` (P8) | `rv_debug_top` | 2,551 | 570 (415 `dfrtp`, 146 `edfxtp`, 8 `dfstp`, 1 `dfrtn`) | clk rising 360, tck rising 209, **tck falling 1** | 296 + 2 from ports; **126 from logic** | none |
| `fft` (P2) | `fft_top` | 69,404 | 9,400 (8,634 `edfxtp`, 766 `dfxtp`) | clk rising | none (synchronous reset) | 2 (256 × 44, 128 × 36) |
| `kf` (P6) | `kf_top` | 51,194 | 8,513 (6,768 `edfxtp`, 1,745 `dfxtp`) | clk rising | none (synchronous reset) | 12 banks (256 × 18 each) |
| `rv32` (P3a/P4) | `rv32i_core` | 68,785 | 25,141 (22,752 `edfxtp`, 2,374 `dfrtp`, 15 `dfstp`) | clk rising | from port `rst_n` | 2 (instruction and data RAM, 4,096 × 32 each) |

No design has latches, gated clocks or combinational loops. `dbg` is added to the plan's four (§9, change S1).

## 2. DFT rules and their check (`scripts/dft_drc.py`)

Scan replaces each flip-flop's D input with a multiplexer: with `scan_enable = 1` the flip-flops form shift
registers; with `scan_enable = 0` they capture the logic's response for one clock. That only works if the tester
controls every clock and nothing can reset a flip-flop by surprise while a pattern is being shifted. The rules:

| Rule | Check | Fix when violated |
| --- | --- | --- |
| R1 Clock from a port | each flip-flop's clock pin traces to a primary input through buffers / inverters only | none needed: 0 violations on all five designs |
| R2 Async set / reset from a port or a constant | the same trace for `RESET_B` / `SET_B` | a test-mode gate on the driving net (§3) |
| R3 No latches | cell list | none present |
| R4 Every flip-flop on a chain | count of scan cells and chain members after stitching | listed with reason if not |
| R5 One clock edge per chain | `set_dft_config -clock_mixing no_mix` | built in: each clock-edge pair gets its own chains |

R2 violations, `dbg` only: the TCK-domain reset (98 `RESET_B` + 1 `SET_B`) is the output of the reset synchronizer
flip-flop `_3729_`, and 25 `RESET_B` + 2 `SET_B` come from the AND gate `_2484_` (`ext_rst_n & !ndmreset`). Both are
correct in mission mode and both are classic scan hazards: during shift, the synchronizer flip-flop is itself in a
chain, so the shifted data would reset half the design.

## 3. Test-mode control (`scripts/test_mux.py`)

| Choice | Alternatives | Why | Cost |
| --- | --- | --- | --- |
| **Fix R2 in the netlist**: each violating reset net gets an OR with a new `test_mode` port (reset held inactive in test mode); `RESET_B` and `SET_B` are active low, so `net_fixed = net | test_mode` | (a) an RTL wrapper (the plan, §2.1); (b) a multiplexer to a `test_rst_n` pin | A wrapper cannot reach a net inside the design, and editing `rv_debug` RTL would change the `asic_flow` and Project 8 results. Editing the netlist is what commercial DFT tools do ("autofix"). Holding reset inactive is simpler than (b) and the fault model below ignores the reset network anyway | 2 cells and 1 port on `dbg`; the reset logic is not tested by the scan patterns (§5.3) |
| **One test clock** for multi-clock designs: the tester drives every clock port with the same waveform in test mode; chains stay per clock edge (R5) | per-domain capture with separate clock pulses | Stuck-at capture needs only one clock edge after the pattern settles. With all clocks pulsed together the crossing paths behave like any other path, so a synchronizer is scanned like any flip-flop | No at-speed or crossing-timing claim (§8) |
| The **falling-edge TCK flip-flop** of `dbg` (TDO) is scanned in its own one-bit chain | lock-up latch into a rising-edge chain; exclude it | `no_mix` does this by itself; one extra scan port pair is cheaper than a latch and keeps every flip-flop testable | One extra scan-in / scan-out pair |

## 4. Scan insertion and place and route

- OpenROAD `scan_replace` right after `link_design`, then `execute_dft_plan` after the first global placement and
  before pin placement, so the chains are ordered by location and the new scan ports are placed with the others.
  Both are added to `asic_flow/pnr.tcl` behind environment variables (`ASIC_DFT`, `ASIC_NETLIST`, `ASIC_OUT`,
  `ASIC_DFT_CHAINS`); with none of them set it runs exactly as before (checked, §7).
- Chain counts: `set_dft_config -max_chains N -max_length L -clock_mixing no_mix`, with L = ceil(B / N) where B is
  the number of flip-flops in the largest clock domain (`scripts/run_pnr_scan.sh` writes L and B to
  `dft_config.txt`). In `no_mix` mode N is a maximum per clock-edge pair, so `fifo` with N = 4 gets up to 8 chains
  (wclk, rclk). The number actually stitched is reported. *(Corrected twice, findings T7: with `-max_chains` alone,
  OpenROAD's default of 200 bits per chain decides the count and N only caps it; the first fix, `-max_length 1`,
  left an empty chain whenever B was not a multiple of N, and OpenROAD crashed stitching it.)*
- The new ports (`scan_enable_0`, `scan_in_*`, `scan_out_*`, `test_mode`) are timed like the other I/O (20 % of the
  period each side); `scan_enable` is a high-fanout net and its buffer tree is reported.
- Place-and-route runs: `fifo` and `dbg` at N = 1, 4, 8, 16; `fft`, `kf` and `rv32` at N = 16 only. Each large run
  takes 40–85 minutes (their `asic_flow` times) while formal runs of Project 8 share the machine, so the sweep's
  test-time side (§6) is computed for all N from the stitching alone, which needs no routing.

## 5. Fault model and coverage

### 5.1 Capture model

`scan_enable = 0` during capture, so the scanned netlist behaves exactly as the original: the test model is the
original synthesized netlist with every flip-flop cut open (Q = pseudo-primary input, D = pseudo-primary output).
The scan path itself (the scan multiplexers' scan-data inputs, `scan_enable`, the chain wiring) is tested by the
**shift test** (§7), the standard first test of any scan chain, and its faults are listed separately, not mixed
into the ATPG figure.

### 5.2 Two fault lists, each number says which

| List | What a fault is | Tool | Use |
| --- | --- | --- | --- |
| **Gate list** | stuck-at 0 / 1 on the nets of the AND / NAND / OR / NOR / XOR / XNOR / NOT decomposition Yosys builds from each cell's liberty function, collapsed by Atalanta | Atalanta 2.0 | ATPG; the headline coverage |
| **Cell-pin list** | stuck-at 0 / 1 on every input and output pin of every standard cell of the netlist | `scripts/cellsim.py` (bit-parallel fault simulation on the liberty cell functions) | the coverage a cell-level tester would see; all faults on the small designs, a seeded random sample on the large ones, with a 95 % (Wilson) interval |

Coverage = detected / all faults of the list. Faults proved untestable (redundant) are reported separately, and
so is **test coverage** = detected / (all − redundant). The two lists differ in size and in which faults are
equivalent; both are reported.

### 5.3 Outside the fault model (stated with every coverage figure)

- The asynchronous set / reset network and the clock network: held at their test values, not targeted. Their
  cell counts are reported.
- The cut-out memories: their read data are primary inputs of the model and their address, data and enables
  are primary outputs (as `asic_flow` cut them). The memories themselves are tested by MBIST (§6.2).
- Faults inside a cell that are not pin faults (bridges, opens, delay): not modelled.

## 6. Test time and MBIST

### 6.1 Test time

Scan test cycles = (P + 1) × (L + 1) − 1 for P patterns and a longest chain of L flip-flops (shift-in overlaps the
previous shift-out; one capture cycle per pattern). Reported for N = 1, 4, 8, 16 at a stated 50 MHz shift clock.

### 6.2 Memory BIST (`mbist/`)

- One RTL controller, `mbist_ctrl.sv`, runs a March algorithm held as a table of elements (address order; reads
  and writes of the background or its inverse). MATS+, March C- and March B are three tables for the same RTL.
  Backgrounds: solid and checkerboard. Outputs: done, pass / fail, first failing address and cycle count.
- The memory model `sram_fault_model.sv` injects one fault per run, chosen by the bench:

| Class | Faults |
| --- | --- |
| SAF | a cell stuck at 0 / 1 |
| TF | a cell that cannot go 0 → 1, or 1 → 0 |
| AF | the address decoder: an address that reaches no cell, two addresses reaching one cell, one address reaching two cells |
| CFin | a transition in cell a inverts cell v |
| CFid | a transition in cell a forces cell v to 0 / 1 |
| CFst | while cell a holds a value, cell v is forced to 0 / 1 |
| SOF | a stuck-open cell: a read returns the previous read's value |

- Expected detection (van de Goor): MATS+ detects SAF and AF; March C- detects SAF, TF, AF, CFin, CFid and CFst;
  March B detects SAF, TF, AF, CFin, CFid (linked faults as well) and SOF. *(Corrected, findings T6: this
  line first left SOF out of March B and said none of the three detects SOF fully. A SOF is detected by two reads
  of the same cell with opposite expectations and no other read between them, which March B's first element
  (r0, w1, r1) provides.)* The matrix shows what each catches. Every entry is measured over many injected instances (positions and pairs drawn with a fixed seed);
  each difference from the expectation is explained.
- Cost: Sky130 area of the controller for each cut-out memory geometry, from the `asic_flow` synthesis script;
  test cycles per memory (March C- is 10 n operations for n words).
- Optional §2.5 of the plan (start / status through Project 8's TAP): done only if time allows; otherwise pins.

## 7. Checks (what must pass)

| Check | How |
| --- | --- |
| DFT DRC | `dft_drc.py` on the scanned netlist after `test_mux.py`: 0 violations |
| Every flip-flop on a chain | scan cells = flip-flops; chain lengths sum to the flip-flop count |
| Shift test | Icarus with the Sky130 cell models (`FUNCTIONAL`): a known sequence shifted through each chain appears at its scan-out after exactly its length |
| Model = netlist | `cellsim.py` and Atalanta's model give the same responses on the same patterns; Icarus replay agrees |
| Patterns pass | every ATPG pattern replayed on the scanned netlist in Icarus (all patterns on `fifo` and `dbg`, a seeded subset on the large designs): 0 mismatches |
| Faults detected in the real netlist | a sample of cell-pin faults injected in the Icarus replay (`force` on the cell pin) are detected exactly when `cellsim.py` says they are |
| Mission mode unchanged | with `scan_enable = 0` and `test_mode = 0`, formal equivalence (Yosys `equiv_*`) or random simulation of the scanned netlist against the original |
| `asic_flow` unchanged | `pnr.tcl` with no DFT variables reproduces the `fifo` run's summary |
| MBIST | detection matrix; first failing address right for each detected fault; mutants of the controller (address order, a missing read, a wrong background) detected |

## 8. Not claimed

Transition (at-speed) faults, test compression, boundary scan, IDDQ, a pad ring and silicon test. Each is future
work, named in the docs.

## 9. Changes from the plan

| | Plan | Here | Reason |
| --- | --- | --- | --- |
| S1 | four designs | five: `dbg` added | it exists now (Project 8), is small, and has every awkward case: two clocks, a falling-edge flip-flop and resets made by logic |
| S2 | RTL wrappers for test control | netlist fix of the two violating reset nets on `dbg` only | the other four designs pass R1 and R2 as they are; see §3 |
| S3 | cell-pin coverage from fault injection in the replay simulation | from a bit-parallel cell-level fault simulator (`cellsim.py`), checked against injection in the replay on a sample | a replay of all patterns per injected fault would take hours even on the FIFO; the simulator does all faults at once per pattern word and the sample keeps it honest |
| S4 | chain sweep with place and route for every design | place and route of the sweep on `fifo` and `dbg`; one configuration on the three large designs | run time (§4) |
