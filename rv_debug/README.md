# rv_debug v1.0: RISC-V debug over JTAG (Project 8)

A real external debugger for the RV32 SoC. Stock OpenOCD 0.12 and GDB connect through five JTAG pins and can halt,
step and resume the core, read and write every register and all memory, load a program, and set software and
hardware breakpoints and watchpoints. It implements the RISC-V External Debug Support specification 0.13.2. With the
parameter `EN_DEBUG = 0` (the default everywhere) none of it is built, and every earlier result stands unchanged.

The work spans three components:

| Component | Version | What changed |
| --- | --- | --- |
| `rv_debug` (this folder) | v1.0 | New: JTAG TAP, DTM, DMI clock crossing, debug module, system bus router |
| `RV32IMC_Zicsr` | v2.2 | Debug mode in the core: `dcsr` / `dpc`, halt / step / resume through the decode tag, 2 triggers, `stopcount`, the debugger's register port |
| `rv_fft_soc` | v2.3 | Two bus arbiters, the debug module in `soc_top`, `ndmreset`, OpenOCD in the bench, the FPGA build `v2m_sdram_dbg` |

```
 OpenOCD ──TCP──> remote_bitbang (DPI-C) ─┐            in simulation
 probe ──────────── JTAG pins ────────────┤            on the board
                                          v
   jtag_tap ─> dtm ─> dmi_cdc (2 x async_fifo) ─> dm_top ─┬─> core debug port (halt, resume, step, registers)
   (TCK domain)                                (clk_cpu) ├─> sba_router ─┬─> instruction RAM port D
                                                          │               ├─> axi4_arb2 ─> data RAM
                                                          │               └─> axil_arb2 ─> MMIO
                                                          └─> ndmreset (resets the SoC, not the debugger)
```

## Results

Every number below comes from a result file; `scripts/summarize.py` regenerates [`docs/results.md`](docs/results.md)
from them.

| Check | Result |
| --- | --- |
| Unit bench `tb_dm` (TAP, DTM, crossing, debug module, system bus) | 4,696 checks, 0 failures |
| Non-regression, debug off: every RV32IMC_Zicsr suite on the v2.2 sources | 3,077 runs, 0 differences from v2.1 |
| Non-regression, debug built in and idle: SoC system tests | 171 / 171 cycle-identical to v2.2 |
| Random halts and steps against the ISS (3 core configurations) | 300 / 300 programs, 3,855 halts, 5,805 steps, 0 mismatches |
| The same with halts raised in the cycle an interrupt becomes pending | 300 / 300 programs, 4,422 cycles with both at decode, 0 mismatches |
| OpenOCD Tcl session / GDB session on the whole SoC running the FFT firmware | 14 / 14 and 10 / 10 checks |
| riscv-tests/debug (78 tests) | 40 pass, 31 not applicable, 6 fail by design, 1 needs the RISC-V OpenOCD fork, 0 unexplained |
| Mutation: one-line bugs, each run against the check meant to catch it | 20 / 20 non-equivalent mutants detected; 1 equivalent (reason stated) |
| riscv-formal with the debug inputs free | see `docs/results.md` §7; found RV32IMC_Zicsr finding F9 (a v2.1 bug); the liveness rework (D14) found F10 |
| Register read / memory word read / word write at TCK 10 MHz | 29.5 µs / 4.8 µs / 6.0 µs; a 4 KB dump takes 4.95 ms |
| Halt latency (22 halts of the running firmware) | 3 to 23 clk_cpu cycles, mean 4.81 |
| FPGA, Kintex-7 at 125 / 200 MHz with TCK at 30 MHz | timing met (WNS clk_cpu +0.038 ns, tck +1.001 ns); +1,333 LUT / +635 FF over v2.2; 0 unsafe clock crossings |
| Sky130 (`asic_flow`, design `dbg`) | 27,714 µm², 2,499 cells; timing met; 0 DRC / antenna violations; about 2.4 % of the core |

What is not proven: no board was used, so the JTAG pin timing rests on stated assumptions about the probe; all
OpenOCD sessions used the simulated probe; the formal proofs are bounded.

## Documents

| File | Contents |
| --- | --- |
| [`docs/spec.md`](docs/spec.md) | The contract: every register and field, changes C1–C13 from the plan, the review against the specification |
| [`docs/design.md`](docs/design.md) | How each block works and why, with the alternatives and the cost of each choice |
| [`docs/verification.md`](docs/verification.md) | Every check, what it proves, and its command |
| [`docs/results.md`](docs/results.md) | Every number (generated) |
| [`docs/findings.md`](docs/findings.md) | D1–D14: the bugs and surprises, in the design, the tests and the tools |
| [`qual/QUAL.md`](qual/QUAL.md) | The tool qualification done before the project (OpenOCD, GDB, remote_bitbang) |

## Run

```bash
cd rv_debug                       # from the top folder of the repository
. ../tools_env.sh
source dbgpy/bin/activate         # made by ../setup_python.sh (pexpect, for the riscv-tests debug suite)
python3 tests/debug_lockstep.py --config zicsr_mc --count 100 --jobs 2         # random halts against the ISS
python3 scripts/run_soc_session.py soc_tcl --cfg openocd/soc_session.cfg        # OpenOCD on the simulated SoC
python3 scripts/run_soc_session.py soc_gdb --cfg openocd/soc.cfg --gdb openocd/gdb_session.gdb
python3 scripts/mutation.py --jobs 1
python3 scripts/summarize.py                                                    # docs/results.md
```

The scripts run their simulations at `nice 19` pinned to cores 0 to min(cores, 12) − 1 (`0-11` on the 16-thread machine
used here); `DBG_CPUS` chooses others, for example `DBG_CPUS=0-3` (`scripts/dbglib.py`, the shell scripts of `scripts/` and
`tests/riscv_debug/rvsoc32.py` read it).
OpenOCD is found at the `OPENOCD` line of `scripts/dbglib.py` (`~/eda/xpack-openocd-0.12.0-7`).

## Layout

| Folder | Contents |
| --- | --- |
| `rtl/` | `jtag_tap.sv`, `dtm.sv`, `dmi_cdc.sv`, `dm_top.sv`, `sba_router.sv`, `rv_debug_top.sv` |
| `tb/` | `tb_dm.sv` (unit bench), `rbb_dpi.c` (remote_bitbang for the SoC bench), the stub-hart bench |
| `openocd/` | `soc.cfg` (target), `soc_session.cfg`, `gdb_session.gdb`, `metrics.cfg` |
| `tests/` | `debug_lockstep.py`, the riscv-tests/debug target `riscv_debug/rvsoc32.py`, the F9 reproducer |
| `scripts/` | builds, sessions, the suite and its classifier, mutation, formal, metrics, the summary |
| `results/` | every result file |
| `ref/` | backups of files changed in other folders, kept for comparison |
