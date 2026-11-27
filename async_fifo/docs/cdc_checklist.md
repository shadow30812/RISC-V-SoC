# CDC sign-off checklist

Concise sign-off list, reused unchanged by Project 3 for the whole SoC. Each
item records the answer for this repository and the evidence. For a new design,
copy the table and fill in the last two columns.

| # | Question | async_fifo answer | Evidence |
| --- | --- | --- | --- |
| 1 | All asynchronous control signals synchronized? | Yes. The only control signals that cross are the two pointers (through `cdc_sync`) and the resets (through `rst_sync`) | `cdc_analysis.md` §2; `report_cdc`: 0 unsafe, 0 unknown |
| 2 | Multi-bit CDC signals handled correctly? | Yes. Both multi-bit crossings are Gray-coded registers; data crosses only through pointer-protected memory | `cdc_analysis.md` §3, §7; exhaustive Gray test; `gray_chk_sva` |
| 3 | Gray-coded counters used where appropriate? | Yes. Both pointers; the binary alternative is shown failing under skew | `results/cdc_faults.json` (`broken_binary_cdc`) |
| 4 | Synchronizer stages placed in the destination domain? | Yes. `u_sync_w2r` is clocked by `rclk`, `u_sync_r2w` by `wclk` | `rtl/async_fifo.sv`; `cdc_sync_sva` (output = input delayed by exactly SYNC_STAGES destination edges) |
| 5 | Synchronizer outputs used rather than asynchronous inputs? | Yes. Flags, levels and comparators read only `*_gray_sync` | RTL; the `broken_sync_cdc` variant shows what using an unsynchronized/combinational source does |
| 6 | Reconvergence hazards considered? | Yes. The only reconvergence is the bits of one Gray pointer, which is safe because one bit is in flight at a time | `cdc_analysis.md` §5 |
| 7 | Resets handled consistently? | Yes. Async assert / sync release per domain, common source, either release order | `rst_sync_sva`; random-reset profile in the regression |
| 8 | Full/empty generated entirely within their owning domains? | Yes. Registered, look-ahead, from local pointer + synchronized remote pointer | `a_wfull_binary`, `a_rempty_binary`; bounded proof `p1_occupancy` |
| 9 | Any combinational paths crossing domains? | One by design: the memory read port (written in wclk, read combinationally in rclk). Safe by pointer protection; constrained per `interface.md` §5 in a full design | `cdc_analysis.md` §2 |
| 10 | Any unguaranteed assumptions about clock frequency or phase? | No. Clock-ratio matrix including integer, prime, 10:1 both ways and near-equal ratios with random phase and jitter; bounded proof with fully free clocks | `results/regression/full_summary.json`; `results/formal.json` |
| 11 | Parameter changes still CDC-safe? | Yes for every legal value (ADDR_WIDTH ≥ 1 including the N = 1 branch, SYNC_STAGES ≥ 2 enforced by `$fatal`) | 12 regression configurations; formal at ADDR_WIDTH 2 and 3 |
| 12 | Timing constraints bound the crossing (not a blanket false path)? | Yes. `set_max_delay -datapath_only` + `set_bus_skew` of min(Tw, Tr) on every pointer bit, launch cells derived from the capture flops; no clock-group exception on the pointer paths | `fpga/vivado/constraints.xdc`; `cdc_constraint_cells.txt` per run; `report_cdc` exception column |
| 13 | Synchronizer flops marked for the tool? | Yes. `ASYNC_REG` (placement, no SRL), `dont_touch` | `rtl/cdc_sync.sv`, `rtl/rst_sync.sv`; `report_cdc` "No ASYNC_REG" column = 0 |
