# CDC analysis: rv_fft_soc

Same format as Project 1's `docs/cdc_analysis.md`. Phase 1 fixed the domain
inventory and the crossing list; §5 records the evidence the later phases produced.

Four claims are kept apart, as in Project 1:

1. **RTL correctness:** every MMIO access and every sample is delivered exactly once, in order (unit and system regressions, assertions).
2. **CDC architectural correctness:** only signals that are safe to sample asynchronously cross, and the logic tolerates any arrival time within the stated bound (structure, Project 1's skew-model fault campaign at system level, `report_cdc`).
3. **Metastability probability:** inherited from Project 1's MTBF analysis of `cdc_sync` / `rst_sync`, at the SoC's clock frequencies (Phase 10).
4. **Analog behaviour:** out of scope, as in Project 1.

## 1. Clock-domain inventory

| Domain | Clock | Reset | Owns |
| --- | --- | --- | --- |
| cpu | `clk_cpu` | `cpu_rst_n` = `rst_sync(clk_cpu, ext_rst_n)` | `rv32i_core`, `mmio2axil`, `axil_interconnect`, `axil_timer`, `axil_spi`, `axil2axis_tx`, `axis2axil_rx`; the cpu side of all seven FIFOs: TX write side, RX read side, `axil_cdc` AW/W/AR write sides and B/R read sides |
| dsp | `clk_dsp` | `dsp_rst_n` = `rst_sync(clk_dsp, ext_rst_n)` | `fft_top`; the dsp side of all seven FIFOs |

No relationship between the clocks is assumed: not frequency, not phase. The
SPI master runs on `clk_cpu`; `sclk` is a divided, registered output, not a
clock domain.

## 2. Crossings

Every crossing is one Project 1 `axis_async_fifo`. There are seven FIFOs, each
with two Gray-pointer crossings and one memory read path:

| # | FIFO | Write domain → read domain | Payload bits | Depth | Pointer crossings | Memory read path |
| ---: | --- | --- | ---: | ---: | --- | --- |
| 1 | TX samples | cpu → dsp | 32 + TLAST | 16 | `wptr_gray` → dsp, `rptr_gray` → cpu | written in cpu, read combinationally in dsp |
| 2 | RX results | dsp → cpu | 32 + TLAST | N | `wptr_gray` → cpu, `rptr_gray` → dsp | written in dsp, read in cpu |
| 3 | `axil_cdc` AW | cpu → dsp | 11 | 2 | both directions | cpu → dsp |
| 4 | `axil_cdc` W | cpu → dsp | 36 | 2 | both directions | cpu → dsp |
| 5 | `axil_cdc` AR | cpu → dsp | 11 | 2 | both directions | cpu → dsp |
| 6 | `axil_cdc` B | dsp → cpu | 2 | 2 | both directions | dsp → cpu |
| 7 | `axil_cdc` R | dsp → cpu | 34 | 2 | both directions | dsp → cpu |
| — | resets | `ext_rst_n` → each domain | 1 | — | `rst_sync` × 2 | — |

**Totals:** 14 Gray-pointer crossings (7 × 2), 7 pointer-protected memory read
paths and 2 reset synchronizers. Each FIFO is safe for the reasons in Project
1's analysis §2–§5: Gray pointers, synchronizers in the destination domain, and
flags computed in the owning domain.

**What does not cross.** No other signal crosses between the domains:
- FFT status reaches the CPU only as AXI4-Lite read data through `axil_cdc`;
- the timer's high-water marks use the clk_cpu-local FIFO levels (TX `wr_level`, RX `rd_level`);
- there is no interrupt, and no shared reset other than through `rst_sync`.

Phase 10's `report_cdc` must show exactly the crossings above (the inventory
check). Any other entry is a design error and goes in the postmortem.

## 3. Constraints (Phase 10)

The per-instance block from Project 1 interface §5 is applied to each of the
seven FIFOs: `set_max_delay -datapath_only` and `set_bus_skew` of
min(T_cpu, T_dsp) on every pointer bit. Launch cells are derived from the
capture flops, and the memory read path is bounded by one read period. There is
no `set_clock_groups -asynchronous` on `clk_cpu` / `clk_dsp`
(`upstream_notes.md` N1).

## 4. Evidence plan

| Claim | Evidence | Phase |
| --- | --- | --- |
| Each FIFO moves every beat exactly once, in order | Project 1 v1.0 regression (inherited); SoC unit and system scoreboards | 5, 6, 8 |
| AXI4-Lite through `axil_cdc`: one response per request, in order, right data | `tb_axil_cdc` across the clock matrix | 6 |
| A broken crossing is detected at system level | fault campaign: RX FIFO swapped for `broken_binary_cdc` / `broken_sync_cdc` with the skew model; control `skewed_gray_cdc` passes | 8 |
| Both reset release orders work | system runs with clk_cpu released first and clk_dsp released first | 8 |
| `report_cdc`: 0 unsafe, 0 unknown; inventory matches §2 | `scripts/cdc_report_parse.py` | 10 |
| MTBF at the implemented frequencies | Project 1 `mtbf` method with the SoC's clocks | 10 |

## 5. Evidence (Phases 5-10)

| Claim | Result | Source |
| --- | --- | --- |
| Each FIFO moves every beat exactly once, in order | stream ports through both FIFOs: 74 runs over the 11-pair clock matrix and one clock; SoC: end-to-end scoreboards on both stream FIFOs in every system run, 0 mismatches outside the fault campaign | `results/unit_summary.json`, `results/system_*_summary.json` |
| AXI4-Lite through `axil_cdc` | 44 runs over the clock matrix, single and pipelined (4 outstanding), 0 failures | `results/unit_summary.json` (tb_axil_cdc rows) |
| A broken crossing is detected at system level | 32 of 74 injected-fault runs flagged; the control (correct Gray FIFO with the same skew) flagged in 0 of 36. Which layer catches a broken FIFO depends on the traffic: the binary-pointer FIFO was caught only by Project 1's pointer-continuity assertions, never by the firmware; the one-flop synchronizer only when the CPU reads right behind the FFT (clk_dsp 10× slower), by the firmware and the scoreboard | `results/fault_campaign.md` |
| Both reset release orders work | 8/8 runs (cpu released first, dsp released first, two ratios) | `results/system_soc_reset_summary.json` |
| `report_cdc`: 0 unsafe, 0 unknown | run `d_125_200`: 199 endpoints between the two clocks, 0 unsafe, 0 unknown, 0 without ASYNC_REG; 2 FIFO-memory read endpoints waived as CDC-1 (constraints.xdc explains why); every crossing carries Max Delay Datapath Only; all 14 pointer buses constrained | `results/cdc.md`, `fpga/out/d_125_200/cdc_details.txt` |
| MTBF at the implemented frequencies | not computed for the SoC; Project 1's analysis covers the same `cdc_sync` / `rst_sync` cells | `deps/async_fifo/results/mtbf.json` |

**Inventory check.** `report_cdc` lists only the two clock pairs between
`clk_cpu_mmcm` and `clk_dsp_mmcm`, plus the reset input (false path) into each
domain. The rule summary shows only synchronizer structures (CDC-3, CDC-6, CDC-9)
and clock-enable-controlled FIFO memory reads (CDC-15). No crossing outside the
seven FIFOs exists.

**Seeds in the fault campaign.** Project 1's skew model draws its per-bit delays
in its own initial block, possibly before the bench seeds the random generator,
so different seeds mainly vary the clocks' initial phases, not necessarily the
skew pattern.
