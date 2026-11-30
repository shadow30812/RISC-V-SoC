# EE Core: a digital design portfolio

Nine linked digital design projects: a clock-domain-crossing FIFO, a streaming FFT accelerator, a pipelined RISC-V core
and the system-on-chip (SoC) built around it, which grows a burst DMA engine, a Kalman filter accelerator, an SDRAM
controller and JTAG debug, and finally design for test on the SkyWater 130 nm process.

Projects 1–8 are RTL designs, each verified in simulation (and formally where it pays off) and implemented on a Kintex-7
FPGA (`xc7k325tffg900-2`; there is no board, so timing, utilization and power come from Vivado implementation). Five of
them are also placed and routed on SkyWater 130 nm, and Project 9 makes those five layouts testable after manufacture.

## The projects

| Folder | Project | What it is | Start with |
| --- | --- | --- | --- |
| `async_fifo/` | 1 | Dual-clock FIFO with a clock-domain-crossing verification harness | `async_fifo/README.md` |
| `fft_amba/` | 2 | Streaming fixed-point FFT accelerator with AXI4-Stream / AXI4-Lite | `fft_amba/README.md` |
| `RV32IMC_Zicsr/` | 3a | 5-stage pipelined RISC-V RV32I processor (v1.1: full base ISA) | `RV32IMC_Zicsr/docs/README.md` |
| `rv_fft_soc/` | 3b | Two-clock SoC joining the three: firmware drives the FFT (v1.0) | `rv_fft_soc/README.md` |
| `RV32IMC_Zicsr/` | 4 | The core grows into RV32IMC + Zicsr: precise traps, interrupts, multiply / divide, compressed code, performance counters, CoreMark (v2.0) | `RV32IMC_Zicsr/docs/README.md` §10 |
| `rv_fft_soc/` + `RV32IMC_Zicsr/` | 5 | AXI4 burst DMA on the core's free data-RAM port, interrupt controller, cache snoop, double buffering (SoC v2.0 on core v2.1) | `rv_fft_soc/README.md` (v2.0), `rv_fft_soc/docs/dma_results.md` |
| `kf_accel/` + `rv_fft_soc/` | 6 | Fixed-point Kalman filter accelerator (kf_accel v1.0), then in the SoC closing a cart-pole control loop with RV32IM firmware (SoC v2.1) | `kf_accel/README.md`, `rv_fft_soc/docs/kf_results.md` |
| `sdram_ctrl/` + `rv_fft_soc/` | 7 | AXI4 SDR SDRAM controller verified with UVM against Micron's device model (sdram_ctrl v1.0), then in the SoC behind a 2 × 2 AXI4 crossbar (SoC v2.2) | `sdram_ctrl/README.md`, `rv_fft_soc/docs/sdram_integration.md` |
| `rv_debug/` + `RV32IMC_Zicsr/` + `rv_fft_soc/` | 8 | RISC-V external debug over JTAG: stock OpenOCD and GDB halt, step and load the core in the SoC (rv_debug v1.0, core v2.2, SoC v2.3) | `rv_debug/README.md` |
| `dft_flow/` | 9 | Design for test on the five Sky130 layouts: scan chains, ATPG patterns replayed on the routed netlists, memory BIST (dft_flow v1.0) | `dft_flow/README.md` |

Other folders:

- `asic_flow/`: the open-source ASIC flow (Yosys + OpenROAD) that places and routes five of the designs (Projects 1, 2, 4,
  6 and 8) on SkyWater 130 nm; numbers in `asic_flow/results.md`.
- `PyControls/`: a Python control-systems library; Project 6's fixed-point numerics and its cart-pole plant are checked
  against its float64 models.
- `third_party/`: only the changes this portfolio made to Atalanta, as patches (see Setup); everything else there is
  downloaded.
- `tools_env.sh`: puts every tool on `PATH`. `setup_python.sh`: makes each project's pinned Python environment.

- `SPI/`: Project 0a, the SPI master, a git submodule (its own repository, `github.com/shadow30812/SPI`). The core's
  legacy top and the SoC's `axil_spi` use byte-identical copies of its sources, so nothing builds from `SPI/`; clone with
  `git clone --recurse-submodules`, or run `git submodule update --init` in an existing clone, to have it.

### How they fit together

The SoC is the thread through the portfolio. `rv_fft_soc/deps/` holds links to the other project folders, and the SoC
builds the FIFO, the FFT, the core, the Kalman accelerator, the SDRAM controller and the debug module from their own
sources. Each block is designed and verified on its own first, then integrated. If the links were lost in copying, restore them:

```bash
cd rv_fft_soc/deps && ln -sfn ../../async_fifo async_fifo && ln -sfn ../../fft_amba fft_amba && ln -sfn ../../RV32IMC_Zicsr rv32imc_zicsr \
  && ln -sfn ../../kf_accel kf_accel && ln -sfn ../../sdram_ctrl sdram_ctrl && ln -sfn ../../rv_debug rv_debug
```

### Where the numbers come from

The result records (JSON summaries, tool reports, `summary.txt` files, logs) are in the repository, next to the scripts
that wrote them, and the results tables are generated from them by scripts rather than typed by hand (for example
`asic_flow/summarize.py` writes `asic_flow/results.md`, and `dft_flow/scripts/summarize.py` writes
`dft_flow/docs/results.md`). The findings files (for example `dft_flow/docs/findings.md`) record every bug, tool problem
and wrong first result: how it was found and how it was fixed.

## What is not in the repository

`.gitignore` lists each item and why. In short:

- **Tools and test suites** you download during setup: the RISC-V compiler, riscv-tests, CoreMark, riscv-formal.
- **Code whose licence does not allow copies**: Micron's SDRAM model, and Atalanta. This portfolio's corrections to
  Atalanta are kept as `third_party/atalanta_big/atalanta_big.patch` and `third_party/atalanta_chk/atalanta_chk.patch`.
- **Python environments**: `setup_python.sh` makes them from the pinned `requirements.txt` files.
- **Large outputs a run makes again**: simulator builds, place-and-route databases (`.odb`, `.def`, `.spef`) and
  Project 9's pattern files and netlists (about 24 GB). The small result files the numbers come from are kept.

## Setup (Linux x86-64)

The versions are the ones that produced the committed results; each suite summary records the tool versions it saw.

| Tool | Version | Needed for |
| --- | --- | --- |
| Verilator | 5.030 | Simulation and lint, Projects 1–8 |
| Icarus Verilog | 13.0 | Project 1's Gray-code test, the RV32IMC_Zicsr test runners, Project 9's benches on the routed netlists |
| OSS CAD Suite: Yosys + yosys-slang, SymbiYosys, yices 2.7.0, bitwuzla 0.9.1, boolector | Yosys 0.68 | Synthesis, formal verification |
| OpenSTA | 3.1.0 | Project 1's Sky130 timing |
| OpenROAD + Sky130 HD library (open_pdks, `tt_025C_1v80`) | OpenROAD commit `024d554609` | `asic_flow`, Project 9 |
| AMD Vivado (ML Standard edition, Kintex-7 support) | 2026.1 | FPGA results; xsim with UVM for Project 7 |
| xPack RISC-V GCC (includes GDB 16.3) | 15.2.0-1 | Firmware and tests, Projects 3a–8 |
| riscv-tests / CoreMark / riscv-formal | commits `d7e86f7` / `1f483d5` / `c992aa6` | Projects 3a and 4 |
| Atalanta (ATPG) | GitHub `hsluoyz/Atalanta`, master of 2026-11-14 | Project 9 |
| xPack OpenOCD | 0.12.0-7 | Project 8 |
| Micron MT48LC16M16A2 Verilog model | Micron's download | Project 7 |
| Python, uv | 3.12 (3.11 for Project 2 and PyControls), uv 0.12.5 | Every runner, generator and report script |
| GTKWave (optional) | 3.3.121 | Viewing `.vcd` waveforms |

Run the steps below from the repository's top folder.

**1. System packages and uv.** On Rocky / Fedora / RHEL (EPEL enabled on Rocky):

```bash
sudo dnf install verilator iverilog gtkwave make git python3
curl -LsSf https://astral.sh/uv/install.sh | sh
```

On Ubuntu 24.04 the packages have the same names (`apt install`). `verilator --version` must print 5.x: the benches need
Verilator 5's `--timing` support.

**2. EDA tools**, in `~/eda` (any other place works; step 5 points to it):

- OSS CAD Suite: download the Linux x64 build from the YosysHQ `oss-cad-suite-build` releases and unpack it:
  `mkdir -p ~/eda && tar xzf oss-cad-suite-linux-x64-*.tgz -C ~/eda`.
- OpenSTA (`github.com/parallaxsw/OpenSTA`) and OpenROAD (`github.com/The-OpenROAD-Project/OpenROAD`): build from
  source. `asic_flow` reads OpenROAD's Sky130 kit files from its source tree, `test/sky130hd`; the one line
  `set kit ...` in `asic_flow/pnr.tcl` names that folder.
- The Sky130 HD standard-cell library from an open_pdks installation; only `sky130_fd_sc_hd__tt_025C_1v80.lib` and the cell
  Verilog models beside it are read.
- Vivado from AMD's installer, with Kintex-7 support. The scripts run it in batch mode; no GUI is needed.
- OpenOCD: unpack `xpack-openocd-0.12.0-7-linux-x64.tar.gz` (xpack-dev-tools/openocd-xpack releases) into `~/eda`; if it
  is elsewhere, change the `OPENOCD` line of `rv_debug/scripts/dbglib.py`.

**3. RISC-V GCC**, in `toolchains/`, checked against its published SHA-256:

```bash
mkdir -p toolchains && cd toolchains
U=https://github.com/xpack-dev-tools/riscv-none-elf-gcc-xpack/releases/download/v15.2.0-1
wget $U/xpack-riscv-none-elf-gcc-15.2.0-1-linux-x64.tar.gz $U/xpack-riscv-none-elf-gcc-15.2.0-1-linux-x64.tar.gz.sha
sha256sum -c xpack-riscv-none-elf-gcc-15.2.0-1-linux-x64.tar.gz.sha     # must print OK
tar xzf xpack-riscv-none-elf-gcc-15.2.0-1-linux-x64.tar.gz && cd ..
```

**4. Test suites and third-party code**, in `third_party/`:

```bash
git clone https://github.com/riscv-software-src/riscv-tests.git third_party/riscv-tests
git -C third_party/riscv-tests checkout d7e86f701b929b5d801f8cda1a4871ab05f452bb
git clone https://github.com/eembc/coremark.git third_party/coremark && git -C third_party/coremark checkout 1f483d5
git clone https://github.com/YosysHQ/riscv-formal.git third_party/riscv-formal && git -C third_party/riscv-formal checkout c992aa6

# Atalanta: the original, then this portfolio's two corrected copies from the patches
git clone https://github.com/hsluoyz/Atalanta.git third_party/atalanta
(cd third_party/atalanta && make atalanta && mkdir -p bin && mv atalanta bin/)
for v in big chk; do
  cp -n third_party/atalanta/*.cpp third_party/atalanta/*.h third_party/atalanta/makefile third_party/atalanta_$v/
  (cd third_party/atalanta_$v && patch -p1 < atalanta_$v.patch && make atalanta CFLAGS="-O -g -mcmodel=medium")
done
```

The riscv-tests `env` submodule is not needed. `patch` prints `patching file sim.cpp` (and `parameter.h` for the big copy);
the arrays of the big copy exceed 2 GB, hence the medium code model. Micron's MT48LC16M16A2 Verilog model is downloaded
from micron.com (a free account is needed) into `third_party/micron_sdram/`; `sdram_ctrl/README.md` lists the files it
expects.

**5. Tool paths.** `tools_env.sh` appends the tool folders to `PATH` and sets the library paths. Its defaults are this
machine's; set `OSS_CAD_BIN`, `VIVADO_BIN`, `SKY130_LIB` and `OPENROAD_BIN` before sourcing it (or edit the defaults),
then source it in every terminal, or from `~/.bashrc`:

```bash
. ./tools_env.sh
which verilator yosys vivado riscv-none-elf-gcc     # each must be found
```

Two tools are not put on `PATH`: OpenROAD (Project 9 reads `OPENROAD_BIN`; `asic_flow/run.sh` reads `OPENROAD`, with
the same default, so set both if yours is elsewhere, and type `"$OPENROAD_BIN"` where a command says `openroad`) and
OpenOCD (the `OPENOCD` line of `rv_debug/scripts/dbglib.py`).

**6. Python environments**: one per project that needs packages beyond the standard library, from its pinned
`requirements.txt`:

```bash
bash setup_python.sh              # all of them; or one: bash setup_python.sh fft_amba
```

| Folder | Environment | Python | What needs it |
| --- | --- | --- | --- |
| `async_fifo` | `fifopy` | 3.12 | matplotlib: latency, throughput and waveform plots |
| `fft_amba` | `fftpy` | 3.11 | numpy, matplotlib, pytest: the reference model and its tests |
| `kf_accel` | `kfpy` | 3.12 | numpy, matplotlib: the Kalman models, the program generator, plots |
| `rv_fft_soc` | `socpy` | 3.12 | numpy, matplotlib: the FFT and Kalman reference models |
| `sdram_ctrl` | `sdramrdl` | 3.12 | PeakRDL (the register map), matplotlib (the policy sweep plot) |
| `asic_flow` | `asicpy` | 3.12 | Pillow: the layout pictures (`compose_images.py`) |
| `rv_debug` | `dbgpy` | 3.12 | pexpect: the official RISC-V debug test suite drives OpenOCD and GDB with it |
| `PyControls` | `pyctrl` | 3.11 | SciPy, Numba and the rest (`requirements-pyctrl.txt`) |

Before running a project's Python scripts, switch to its environment; `python3` then means that environment's Python
until you type `deactivate`. RV32I and `dft_flow` use only the standard library. A first check that the setup works:

```bash
source fft_amba/fftpy/bin/activate
python3 -m pytest -q fft_amba/python/tests      # 60 passed
deactivate
```

## Running a project

Each project's README gives its commands, what each produces, and how long the long runs take. Run them from that
project's folder, with `tools_env.sh` sourced and the project's environment active.

The long flows were run on a 16-thread laptop and pin their jobs to cores 0–11 at low priority. On a machine with fewer
cores, set `CPUS` for `asic_flow/run.sh` and `SDRAM_CPUS` for the `sdram_ctrl` scripts, and edit the `taskset -c 0-11`
of the `rv_debug` scripts (`rv_debug/README.md`); `dft_flow` adapts by itself.

## Versions

`async_fifo` v1.0, `fft_amba` v1.0, `RV32IMC_Zicsr` v1.1 / v2.0 / v2.1 / v2.2, `rv_fft_soc` v1.0 / v2.0 / v2.1 / v2.2 / v2.3,
`kf_accel` v1.0, `sdram_ctrl` v1.0, `rv_debug` v1.0, `dft_flow` v1.0.
