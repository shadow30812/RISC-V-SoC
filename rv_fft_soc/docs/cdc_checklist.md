# CDC sign-off checklist: rv_fft_soc

Project 1's checklist (`deps/async_fifo/docs/cdc_checklist.md`), questions
unchanged. Phase 1 recorded the designed answers; the evidence column now points at
what the named phases produced (`cdc_analysis.md` §5).

| # | Question | rv_fft_soc answer (designed) | Evidence (phase) |
| --- | --- | --- | --- |
| 1 | All asynchronous control signals synchronized? | Yes. Only FIFO Gray pointers (via Project 1 `cdc_sync`) and the resets (via `rst_sync`) cross | `cdc_analysis.md` §2; `report_cdc` run d_125_200: 0 unsafe, 0 unknown (`results/cdc.md`) |
| 2 | Multi-bit CDC signals handled correctly? | Yes. Every multi-bit crossing is a FIFO: Gray pointers plus pointer-protected memory. AXI4-Lite control crosses as FIFO payload, never as a bus of wires | `cdc_analysis.md` §2; `tb_axil_cdc`, 44 runs (`results/unit_summary.json`) |
| 3 | Gray-coded counters used where appropriate? | Yes, inside every FIFO (inherited) | Project 1 `results/cdc_faults.json`; SoC fault campaign (`results/fault_campaign.md`) |
| 4 | Synchronizer stages in the destination domain? | Yes (inherited; each FIFO side is clocked by its own domain's clock in `soc_top`) | `report_cdc` classifies every synchronizer as CDC-3 / CDC-6 with ASYNC_REG in the destination domain (`results/cdc.md`) |
| 5 | Synchronizer outputs used, not asynchronous inputs? | Yes (inherited). SoC logic reads only each FIFO's local-side ports and levels | RTL review; `report_cdc`: no crossing outside the FIFOs (`cdc_analysis.md` §5) |
| 6 | Reconvergence hazards considered? | No reconvergence: the seven FIFOs are independent. AW and W cross in separate FIFOs, but the FFT's `axi_lite_slave` accepts them independently and pairs them by arrival order, which AXI4-Lite allows | `cdc_analysis.md` §2; `tb_axil_cdc` AW / W skew in both directions |
| 7 | Resets handled consistently? | Yes. One `rst_sync` per domain from `ext_rst_n`; either release order (Project 1 interface §3) | 8/8 reset-order runs (`results/system_soc_reset_summary.json`) |
| 8 | Full/empty generated in their owning domains? | Yes (inherited) | Project 1 `fifo_binds.sv` compiled into every SoC bench |
| 9 | Combinational paths crossing domains? | Seven by design: each FIFO's memory read port. Safe by pointer protection; constrained per Project 1 interface §5 | memory read paths bounded per FIFO (`constraints.xdc`); CDC-15 / waived CDC-1 in `results/cdc.md` |
| 10 | Unguaranteed assumptions about clock frequency or phase? | None in the RTL. The watchdog limit depends on the clock ratio and is set from a measurement at the slowest ratio (`architecture.md` §8) | clock-matrix runs; watchdog 64·N with ≥ 6.6× margin at every N (`architecture.md` §8) |
| 11 | Parameter changes still CDC-safe? | Yes for every legal FIFO depth (Project 1 range). The SoC parameters only change FIFO depths and FFT size | N = 64 / 256 / 1024 at 4–6 ratios (`results/system_soc_sizes_summary.json`) |
| 12 | Timing constraints bound the crossing (not a blanket false path)? | Yes. Per-pointer `set_max_delay -datapath_only` plus `set_bus_skew`, and no clock-group exception on the two clocks | `fpga/vivado/constraints.xdc`; `report_exceptions -ignored` lists no CDC exception |
| 13 | Synchronizer flops marked for the tool? | Yes (inherited `ASYNC_REG`, `dont_touch`) | `report_cdc` "No ASYNC_REG" = 0 |
