# deps/: upstream projects (read-only)

The plan pins each dependency as a git submodule at a release tag. None of the
tags exist, so these are relative symlinks to the project folders next to
this one. The whole workspace is now one git repository
(github.com/shadow30812/RISC-V-SoC), which stores these links as links, so a
clone has them and no submodule is needed.

| Path | Points to | Plan pin | State used (Oct 18, 2026) | What the SoC takes from it |
| --- | --- | --- | --- | --- |
| `async_fifo` | `../../async_fifo` | submodule @ `v1.0` | git `7af15ac` plus uncommitted changes (no tag) | `rtl/async_fifo.sv`, `axis_async_fifo.sv`, `rst_sync.sv` and their sub-modules; `tb/sva/axis_protocol_sva.sv`, `sva_pkg.sv`, `rst_sync_sva.sv`; `fault_injection/broken_binary_cdc.sv`, `broken_sync_cdc.sv`, `skewed_gray_cdc.sv`; `tb/tb_fault_injector.sv`; the clock matrix and depth rule in `docs/interface.md` |
| `fft_amba` | `../../fft_amba` | submodule @ `v1.0` | working tree (not a git repository) | `rtl/` per `synth/files.f` (`fft_top`); `rtl/axi_lite_slave.sv` for every SoC slave; `tb/assertions/axil_protocol_sva.sv`; `python/run_reference.py` for firmware vectors |
| `rv32imc_zicsr` | `../../RV32IMC_Zicsr` | submodule @ `v1.1` | git `ab47bdb` plus the uncommitted v1.1 work (no tag) | `src/rv32i_core.v` and the modules below it (`system.v` is not used); the legacy SPI master `RV32I.srcs/sources_1/imports/src/{core,fifo,top}.v` (inside `axil_spi`); `sw/link.ld` and `sw/elf2hex.py` (the SoC has its own `sw/crt0.S` and `sw/build_fw.py`, modelled on RV32IMC_Zicsr's); `tests/programs/spi_loopback.s` (Phase 4); `tests/results/riscv_tests_summary.json` (quoted by `scripts/parse_metrics.py`) |
| `kf_accel` | `../../kf_accel` | submodule @ `v1.0` | working tree, v1.0 (Oct 20, 2026; not a git repository) | `rtl/kf_arith.sv`, `kf_core.sv`, `kf_top.sv` (inside `rtl/kf_subsys.sv`, v2.1 `EN_KF`); `python/` (`kf_fixed.py`, `uasm.py`, `kf_systems.py`) for the firmware's program image and expected values (`sw/gen_kf.py`) |
| `sdram_ctrl` | `../../sdram_ctrl` | submodule @ `v1.0` | working tree (Oct 30, 2026; not a git repository) | Phase 9 (Project 7): the AXI4 and AXI4-Lite agents, the scoreboard package and the random-number and coverage helpers in `dv/`, for the crossbar environment (`dv/xbar_env`), and `scripts/xsimlib.py` / `scripts/run_uvm.py` to run it; Phase 10: `rtl/` (`sdram_ctrl_top`) |
| `rv_debug` | `../../rv_debug` | submodule @ `v1.0` | working tree (not a git repository) | Project 8 (v2.3, `SOC_CORE=v2m_sdram_dbg`): `rtl/` (`jtag_tap.sv`, `dtm.sv`, `dmi_cdc.sv`, `dm_top.sv`, `sba_router.sv`, `rv_debug_top.sv`) and `tb/rbb_dpi.c`, the remote-bitbang link that lets OpenOCD drive the SoC bench (`scripts/soclib.py`) |

Notes (Oct 20, 2026): none of the working trees is a git repository any more, so the commit hashes above are the
state recorded on Oct 18, not something to check out. The SoC's later versions use later upstream versions through
the same links: `SOC_CORE=v2`, `v2m` and `v2mc` build RV32IMC_Zicsr v2.0 (`docs/phase_g.md`); `v2m_dma*` and `v2m_kf` build
RV32IMC_Zicsr v2.1, which adds the DMA port (`docs/dma_design.md`). Their pins become `v2.0` / `v2.1` once tagged.

Rules (plan §0.2):

* Nothing under `deps/` is edited from this repository. An upstream defect is
  fixed upstream as a patch release (`v1.0.1` / `v1.1.1`) with a regression
  test and a postmortem entry; then the pin moves.
* Each upstream `docs/interface.md` is authoritative. Where it disagrees with
  the plan, the interface file wins and the discrepancy is recorded in
  `docs/upstream_notes.md`.
* Every result in this repository records which upstream state it was built
  from (`scripts/` writes it into each results JSON).
