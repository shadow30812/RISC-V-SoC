# Project 8 Phase 0: tool qualification (2026-11-14)

Question: can OpenOCD and GDB debug an RTL model running in Verilator on this machine, with no board?

| Tool | Version | Where | Result |
| --- | --- | --- | --- |
| OpenOCD | xPack 0.12.0-7 (0.12.0+dev-02228, 2025-10-04) | `~/eda/xpack-openocd-0.12.0-7/bin/openocd` (downloaded with the user's approval; SHA-256 matched the published `.sha`) | `remote_bitbang` adapter works: see below |
| GDB | xPack riscv-none-elf-gdb 16.3 | `tmp/toolchains/xpack-riscv-none-elf-gcc-15.2.0-1/bin` (already installed) | `set architecture riscv:rv32` accepted |
| Verilator | 5.030 (system) | `/usr/bin` | builds the bench |
| riscv-tests debug suite | as in `tmp/third_party/riscv-tests/debug` (`gdbserver.py`, 2,435 lines, 83 test classes) | already present | not run yet (needs a debug module); `pexpect` 4.9.0 is installed |

The check (files in this folder):

- `jtag_tap_min.sv`: a minimal IEEE 1149.1 TAP (16-state controller, 5-bit IR, IDCODE `0x2000_0913`, BYPASS). Qualification only; the project writes its own.
- `tb_rbb.cpp`: a remote_bitbang server (TCP 9823) that turns OpenOCD's bit commands (`0`-`7` = TCK/TMS/TDI, `R` = read TDO, `r`-`u` = TRST) into Verilator pin writes.
- `qual.cfg`: OpenOCD declares one TAP with `-expected-id 0x20000913`, scans the chain, reads IDCODE.

Result (`openocd_idcode.log`, `tb_rbb.log`): `JTAG tap: qual.tap tap/device found: 0x20000913`, `IDCODE read: 20000913`, 2,253 bit-bang commands, clean shutdown.

Notes for the project:

- Build Verilator benches from a path without spaces (make cannot handle `EE Core`): copy or symlink into a scratch build directory, as here.
- `0x2000_0913` decodes as SiFive's JEDEC manufacturer code; the project must use an ID with no real vendor's code (the plan fixes one in Phase 1).
- OpenOCD's RISC-V target (`riscv-013`) supports a debug module with no program buffer when abstract register access and system bus access are present; the plan relies on this and Phase 2 confirms it with the first real DM.
