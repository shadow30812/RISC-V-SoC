# Project 9 Phase 0: tool qualification (2026-11-14)

Question: can this machine insert scan chains into a Sky130 netlist and generate test patterns with a measured fault coverage, with open tools only?

| Tool | Version | Where | Result |
| --- | --- | --- | --- |
| OpenROAD (DFT: `set_dft_config`, `scan_replace`, `execute_dft_plan`, `report_dft_plan`) | the installed build | `~/eda/install/OpenROAD/bin/openroad` (read-only) | scan insertion works |
| Yosys | oss-cad-suite | `~/eda/oss-cad-suite/bin` | maps a Sky130 netlist to simple gates via the liberty cell functions |
| Atalanta (ATPG + fault simulator, Virginia Tech, 1991; GitHub `hsluoyz/Atalanta`) | master, built here with g++ | `tmp/third_party/atalanta` (source), `bin/atalanta` | runs; reproducible with `-s <seed>` |
| Sky130 HD cell Verilog models | open_pdks | `~/eda/open_pdks/sky130/sky130A/libs.ref/sky130_fd_sc_hd/verilog/` | present (for replaying patterns on the real netlist) |

Checks (files in this folder), all on Project 1's synthesized `async_fifo` 32 x 16 (`asic_flow/runs/fifo/synth/netlist.v`, 552 flip-flops):

1. `scan_qual.tcl` -> `scan_qual.log`: with the two clocks declared asynchronous and `-clock_mixing no_mix -max_length 64`, OpenROAD replaced all 552 flip-flops with scan flip-flops (512 `sedfxtp`, 39 `sdfrbp`, 1 `sdfsbp`) and stitched 10 chains (8 x 60, 52, 20), adding `scan_enable_0` and `scan_in_*` / `scan_out_*` ports.
2. `to_gates.tcl` (yosys -c): the netlist mapped to 2,544 NAND, 348 AND, 92 OR, 19 XNOR, 13 NOT, 11 NOR, 2 XOR and 552 flip-flops.
3. `netlist_to_bench.py`: full-scan model in ISCAS `.bench` (flip-flop Q = pseudo-input, D = pseudo-output): 38 PI + 552 PPI, 44 PO + 552 PPO, 3,623 gates.
4. Atalanta `-s 7` -> `atalanta_fifo_s7.log`: **100.000 % stuck-at fault coverage**, 8,538 collapsed faults, 0 redundant, 0 aborted, 2,101 patterns after compaction, 0.7 s. Two runs with seed 7 gave identical pattern files.

What this does not show yet (the plan's Phase 1 and 2):

- The faults are on the gate decomposition Yosys made from the liberty functions, not on the Sky130 cells' pins; the two fault lists differ in size. The plan reports which one each number counts.
- The patterns were not yet replayed on the scan netlist (shift in, capture, shift out) in a simulator with the Sky130 cell models; that check ties the abstract model to the real netlist.
- Async resets and the two clocks are not yet test-controlled; the model simply cuts every flip-flop.
- Atalanta needs its quirks handled: it rejects floating inputs and dead gates, so the converter declares constants as inputs and prunes logic nothing reads.

Correction (Phase 1, 2026-11-15): `scan_qual.log` ends with `scan flops: 40`. That count comes from a `get_cells -filter` glob that matched only `sdf*` cells, not `sedfxtp`. The 552 replaced flip-flops above come from `report_dft_plan` (10 chains, 8 x 60 + 52 + 20 = 552). From Phase 2 on, scan cells are counted by explicit cell type (`scripts/dft_drc.py`).
