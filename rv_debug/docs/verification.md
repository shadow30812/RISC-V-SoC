# rv_debug: verification

What each check proves, how to run it, and where its result lands. All commands run from `tmp/rv_debug`
unless stated. They use the tools in `tmp/tools_env.sh` (Verilator 5.030, Icarus, Yosys / SBY,
xPack OpenOCD 0.12.0-7 and GDB 16.3). Every number is collected by `scripts/summarize.py` into
`docs/results.md`.

The checks are layered, from one block alone up to the real tool chain on the whole SoC:

| # | Check | Proves | Command | Result |
| ---: | --- | --- | --- | --- |
| 1 | Unit bench `tb/tb_dm.sv` (T1–T8) | TAP state machine and IR; DTM busy, sticky busy, `dmireset`, abort and discard; `dtmcs.idle` sweep over 5 clock ratios; `dmcontrol` / `dmstatus` rules; abstract commands and every `cmderr`; system bus 8/16/32, auto-increment, read-on-address/data, busy error, every `sberror` | `python3 -c "import sys; sys.path.insert(0,'scripts'); import dbglib, subprocess; e = dbglib.build('tb_dm'); subprocess.run([str(e)], cwd=dbglib.ROOT)"` | `results/tb_dm.log` |
| 2 | OpenOCD on the stub hart (`tb/tb_dm_rbb.sv` + `tb/rbb_main.cpp`) | stock OpenOCD examines the DM, reads IDCODE / `dtmcs`, halts, accesses registers and memory, sets triggers | `python3 scripts/run_openocd.py openocd/stub_examine.cfg stub_examine` | `results/openocd/stub_examine.*.log` |
| 3 | RV32I non-regression, `EN_DEBUG = 0` | the core without debug is unchanged: every regression run equal to the published v2.1 record (result, counters, cycles, cycle causes) | `RV32I_RESULTS=$PWD/results/rv32i_nonreg ../RV32IMC_Zicsr/tests/regress_all.sh`, then `python3 scripts/rv32i_nonreg_compare.py` | `results/rv32i_nonreg_compare.json` |
| 4 | SoC non-regression | `v2m_sdram_dbg` (`EN_DEBUG = 1`, debugger idle) runs every system test identically to `v2m_sdram` | `bash scripts/run_soc_nonreg.sh` | `results/soc_nonreg_v23_vs_v22.json` |
| 5 | Debug lockstep with the ISS | random halts and 0–3 steps on 100 random programs per config: the halts are invisible to the program (commit trace equal to the ISS's), and the state at each halt is exact (dpc, x1..x31, cause) | `python3 tests/debug_lockstep.py --config zicsr_mc --count 100` (also `zicsr`, `zicsr_m`; and each with `--irqsync`, which raises half of the halts in the cycle an interrupt becomes pending) | `results/debug_lockstep_<config>_summary.json`, `results/debug_lockstep_irqsync_<config>_summary.json` |
| 6 | riscv-formal with free debug inputs | every riscv-formal check still holds with the debugger halting, resuming and writing debug CSRs at arbitrary times (`RV32I_FORMAL_DEBUG` in `RV32IMC_Zicsr/formal/wrapper.sv`); liveness also under corrected fairness assumptions (D14) | `bash scripts/run_formal_all.sh`, `bash scripts/run_formal_followup.sh`; `bash scripts/run_formal_fairness.sh`, `bash scripts/run_formal_window_sweep.sh`, `bash scripts/run_formal_fairness_irqhold.sh` | `results/rv32i_formal/` |
| 7 | OpenOCD Tcl session on the SoC | halt, cause, IRAM / DRAM / MMIO reads, GPR and memory writes (forced read-back), hardware and software breakpoints, step, resume to the firmware's end: 14 checks | `python3 scripts/run_soc_session.py soc_tcl --cfg openocd/soc_session.cfg` | `results/sessions/soc_tcl.json` |
| 8 | GDB session on the SoC | break, `finish`, `stepi`, hardware watchpoint, `hbreak`, register and memory writes, `monitor reset halt`, `load` + `compare-sections`, run to the end: 10 checks | `python3 scripts/run_soc_session.py soc_gdb --cfg openocd/soc.cfg --gdb openocd/gdb_session.gdb` | `results/sessions/soc_gdb.json` |
| 9 | riscv-tests debug suite | the community's conformance tests for a debug target (78 tests), each classified | `python3 scripts/run_debug_suite.py`, then `python3 scripts/classify_debug_suite.py --rerun riscv_debug_rerun` | `results/riscv_debug_suite_classified.json` |
| 10 | Mutation campaign | the checks above catch bugs: 21 single-line bugs in the TAP, DTM, DM, router and core, each run against the check meant to catch it; one is equivalent (stated reason), the other 20 must be detected | `python3 scripts/mutation.py --jobs 1` | `results/mutation.json` |
| 11 | Cost metrics | TCK cycles per register read and per memory word, 4 KB dump time, halt latency | `python3 scripts/metrics.py` | `results/metrics.json` |
| 12 | FPGA build and CDC sign-off | timing at 125 / 200 MHz + TCK 30 MHz; `report_cdc` with 0 unsafe endpoints after the stated waivers; cost against v2.2 | from `rv_fft_soc`: `bash fpga/run_cores.sh v2m_sdram_dbg` | `rv_fft_soc/fpga/out/d_125_200_v2m_sdram_dbg/` |
| 13 | Sky130 area | standard-cell area and timing of `rv_debug_top` | from `tmp`: `asic_flow/run.sh all dbg`, then `python3 asic_flow/summarize.py` | `asic_flow/results.json` (`dbg`) |

Then `python3 scripts/summarize.py` regenerates `docs/results.md`.

## How the OpenOCD connection works in simulation

OpenOCD's `remote_bitbang` driver sends one ASCII character per pin change ('0'..'7' = TCK, TMS, TDI) and
`R` to read TDO, over TCP. Two servers implement it:

- `tb/rbb_main.cpp`: a C++ main for the stand-alone DM bench;
- `tb/rbb_dpi.c`: DPI-C functions for the SoC bench, which keeps its own clocks.

`tb/tb_soc.sv` with `+jtag_rbb=<port>` calls `rbb_step()` in a loop and applies each command for half a
TCK period (TCK = clk\_cpu / 4 by default). The bench also counts TCK cycles (used by check 11) and halt
latencies (`DBG_HALT_STATS`).

## Why each layer exists

- The **unit bench** reaches corner cases a real debugger rarely produces: busy at every clock ratio,
  aborts with an answer in flight, every error code.
- **OpenOCD and GDB** check that what the specification says and what the real tools do agree. That
  found D3, D5 and D9.
- The **lockstep** checks halts at thousands of random points, including inside traps, interrupts, MMIO
  stalls and divides. That found D1.
- **Formal** checks that the debug inputs cannot break the core's ISA behaviour at any time. A deeper run
  also found a pre-existing core bug (D11). Correcting the liveness assumptions found a second core
  property (RV32IMC_Zicsr F10) and a harness weakness (D14).
- **Mutation** checks the checks themselves. That found three gaps (D4, D5, D13), one false "detected"
  (D6) and one equivalent mutant (D13).
- **Non-regression** proves the other projects' published results still stand.

## Known limits

- **Not proven:** the FPGA design was not run on a board (no board here). The JTAG pin timing rests on
  stated board assumptions (`constraints_jtag.xdc`).
- **Not proven:** OpenOCD over a real FT2232H probe. All sessions use `remote_bitbang`, which exercises
  the same DTM protocol at a slower, simulated TCK.
- **Bounded:** formal proofs are bounded (depths in `docs/results.md` §7). `pc_fwd` at depth 18 does not
  pass on `zicsr` or on `zicsr_m` with `--debug`. Both counterexamples are RV32IMC_Zicsr F9 (findings D11): the
  first was replayed on v2.1, and the second, read signal by signal, is the branch form of the same
  mechanism, with the debug inputs taking no part.
- **Liveness assumes a kind environment:** the published liveness passes assume that nothing ever stalls
  the core after the first cycles (findings D14). Under the corrected fairness, liveness was rerun:
  stalls of up to 3 cycles at a time, and interrupts held at least 4 cycles once raised. Under it,
  liveness holds on all three configurations without the debugger, given a 13-cycle window on `zicsr`. With the debug inputs free, it is shown only under the published assumption (a free debugger can halt after every resume). Without held
  interrupts, `zicsr_mc` fails because of RV32IMC_Zicsr F10 (a one-cycle interrupt can be missed by a waiting WFI;
  the SoC's interrupt sources cannot produce one). Results: `docs/results.md` §7a.
- **Suite results:** riscv-tests results that are not passes are classified by hand, with their reasons
  recorded in `scripts/classify_debug_suite.py`.
