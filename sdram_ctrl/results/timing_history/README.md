# Timing history of the scheduler redesign (bug_postmortem.md #8)

Vivado 2026.1 reports, kept because the runs that produced them are overwritten by later ones. All on
xc7k325tffg900-2 at 8 ns (125 MHz). "OOC" files come from `scripts/ooc_timing.tcl` (the controller alone);
"soc" files from rv_fft_soc's `fpga/run_cores.sh v2m_sdram v2m_sdram32` (the whole SoC).

| File prefix | RTL | Worst setup slack | Logic levels |
| --- | --- | ---: | ---: |
| `1_single_stage_x16_soc_*` | single-cycle scheduler, in the SoC | -27.619 ns | 78 |
| `1_single_stage_x32_soc_*` | the same, x32 | -11.591 ns | 43 |
| `1_single_stage_x16_ooc_*` | single-cycle scheduler, controller alone | -29.814 ns | 81 |
| `1_single_stage_x32_ooc_*` | the same, x32 | -11.689 ns | 45 |
| `2_two_stage_x16_ooc_*` | classify registered, choose and issue in one cycle | -3.124 ns | 26 |
| `3_three_stage_entry_mux_x16_ooc_*` | output register, entry fields multiplexed before it | -0.065 ns | 15 |
| (report not kept) | entry fields after the register, each candidate's bank and need in parallel with the choice | +0.451 ns (x32 +0.484) | 14 (x32 19) |

The shipped version (the last row, with the exact masks and the "allowed two cycles ahead" permissions
described below) is in `results/ooc_timing.json`: x16 +0.391 ns (13 levels), x32 +0.274 ns (17 levels,
the front end writing a column burst into a queue).

## Throughput (the Phase 11 replay, `scripts/rtl_vs_model.py`, BL 2)

`1_single_stage_rtl_vs_model.json` is the single-stage controller's result (x16 `fft_stream` 23,344 cycles,
85,675 frames/s; x32 14,798 cycles, 135,153 frames/s). The first three-stage version blocked every column
command right after a column command and every command to the last command's bank; its replay gave
62,865 frames/s (x16) and 115,935 (x32), 27 % and 14 % less (printed by the script; that run's JSON was
overwritten by the next). The second version had exact masks but classified with "allowed next cycle"
permissions, one cycle short of when its choice is presented: replay 82,998 (x16) and 129,007 (x32) frames/s;
in the SoC benchmarks (`rv_fft_soc/scripts/sdram_bench.py`) the FCFS configurations lost 11 % to 19 % against
the single-stage controller (one, x32 bank-row-column adaptive, gained 5 %) (x16 policy sweep: 67,732 to 59,639 frames/s with the open page and bank XOR), and
FR-FCFS 0 to 3 %; those results were also overwritten. The shipped version (exact masks, "allowed two cycles
ahead"): `results/rtl_vs_model.json` and `rv_fft_soc/results/bench/sdram_results.json`; the single-stage SoC
benchmarks are kept as `1_single_stage_sdram_results.json`.
