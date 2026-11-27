# async_fifo — interface contract (frozen at v1.0)

This file is the contract that Project 2 (fft_amba) and Project 3 (rv_fft_soc)
build against. Anything not written here is an implementation detail. A change
to anything written here is a new major version; a bug fix that keeps it is a
`v1.0.x` patch with a regression test and a `docs/bug_postmortem.md` entry.

Numbers quoted here (latencies, capacity) are measured by the scripts named next
to them; `results/` holds the outputs.

## 1. Shared conventions (all three projects)

| Topic | Rule |
| --- | --- |
| Language | Synthesizable SystemVerilog-2017 subset, `` `default_nettype none `` at the top of every file and `` `default_nettype wire `` at the end. Input ports are `input wire logic` (an `input logic` port has no net type under `none`, which strict frontends reject: bug B2). RV32I stays Verilog-2001. |
| Naming | AMBA-style prefixes `s_axis_*`, `m_axis_*`, `s_axil_*`, `m_axil_*`; clocks `*_clk`; active-low resets `*_rst_n`. (The bare FIFO keeps the Cummings names `wclk`/`rclk`/`wrst_n`/`rrst_n`/`winc`/`rinc`.) |
| Complex samples | `{imag, real}` in every packed word |
| Lint gate | `verilator --lint-only -Wall` clean in every configuration listed in `sim/Makefile`; waivers listed in the README |
| Regression output | One JSON summary per run in the `rtl-regression-v1` schema (§7), roll-ups in `rtl-regression-summary-v1` |
| CI | GitHub Actions per repository: lint, smoke regression, Yosys synthesis |
| FPGA part | Kintex-7 `xc7k325tffg900-2` for every Vivado result |
| Integrity | No number is fabricated or rounded up; every reported number traces to a script output in the repository |

## 2. Modules

### 2.1 `async_fifo` (`rtl/async_fifo.sv`)

| Parameter | Default | Legal range | Meaning |
| --- | --- | --- | --- |
| `DATA_WIDTH` | 32 | ≥ 1 | word width |
| `ADDR_WIDTH` | 4 | 1 … 31 | depth = 2^ADDR_WIDTH (checked: `ADDR_WIDTH + 1 <= 32`) |
| `SYNC_STAGES` | 2 | ≥ 2 | flops per pointer synchronizer |
| `EN_LEVEL` | 0 | 0, 1 | 1 drives `wr_level` / `rd_level`, 0 ties them to 0 |

Illegal values stop elaboration with `$fatal`.

| Port | Dir | Width | Domain | Meaning |
| --- | --- | --- | --- | --- |
| `wclk` | in | 1 | — | write clock |
| `wrst_n` | in | 1 | wclk | active-low reset, asynchronous assert / synchronous release (see §3) |
| `winc` | in | 1 | wclk | write request; a write happens at a `wclk` edge where `winc && !wfull` |
| `wdata` | in | DATA_WIDTH | wclk | write data, sampled with `winc` |
| `wfull` | out | 1 | wclk | registered; 1 means no write will be accepted |
| `wr_level` | out | ADDR_WIDTH+1 | wclk | occupancy as seen by the writer (§4), 0 … 2^ADDR_WIDTH |
| `rclk` | in | 1 | — | read clock |
| `rrst_n` | in | 1 | rclk | active-low reset, asynchronous assert / synchronous release |
| `rinc` | in | 1 | rclk | read request; a read happens at an `rclk` edge where `rinc && !rempty` |
| `rdata` | out | DATA_WIDTH | rclk | **combinational** head of the FIFO (first-word fall-through): valid whenever `rempty` is low, consumed by the read |
| `rempty` | out | 1 | rclk | registered; 1 means no read will be accepted |
| `rd_level` | out | ADDR_WIDTH+1 | rclk | occupancy as seen by the reader (§4) |

Requests while full (or empty) are ignored, never queued; they are not errors.
Capacity is exactly 2^ADDR_WIDTH words (measured 16 for depth 16:
`results/xpm_compare.json`, async_fifo rows).

### 2.2 `axis_async_fifo` (`rtl/axis_async_fifo.sv`)

The same FIFO with AXI4-Stream ports. TLAST is stored as an extra bit.

| Parameter | Default | Legal range | Meaning |
| --- | --- | --- | --- |
| `DATA_WIDTH` | 32 | ≥ 1 | TDATA width (stored word is DATA_WIDTH + HAS_TLAST bits) |
| `ADDR_WIDTH` | 4 | 1 … 31 | depth = 2^ADDR_WIDTH beats |
| `SYNC_STAGES` | 2 | ≥ 2 | |
| `HAS_TLAST` | 1 | 0, 1 | 0: no TLAST storage, `m_axis_tlast` = 0 (e.g. the AXI4-Lite channel FIFOs) |
| `EN_LEVEL` | 0 | 0, 1 | |

| Port | Dir | Domain | Notes |
| --- | --- | --- | --- |
| `wr_clk`, `wr_rst_n` | in | write | as `wclk` / `wrst_n` |
| `s_axis_tvalid`, `s_axis_tdata`, `s_axis_tlast` | in | write | |
| `s_axis_tready` | out | write | `= !wfull`; may fall without a handshake (allowed by AXI4-Stream) |
| `wr_level` | out | write | |
| `rd_clk`, `rd_rst_n` | in | read | |
| `m_axis_tvalid` | out | read | `= !rempty`; once high it stays high until a handshake |
| `m_axis_tdata` | out | read | head word; stable while `tvalid && !tready`; don't-care while `tvalid` is low |
| `m_axis_tlast` | out | read | head TLAST gated by `tvalid` (never high while `tvalid` is low: bug B1) |
| `m_axis_tready` | in | read | |
| `rd_level` | out | read | |

Protocol compliance is checked by `tb/sva/axis_protocol_sva.sv` on both ports
in every `axis_*` regression configuration.

### 2.3 `rst_sync` (`rtl/rst_sync.sv`)

| Parameter | Default | Legal | |
| --- | --- | --- | --- |
| `STAGES` | 2 | ≥ 2 | release flops |

Ports `clk`, `arst_n` (any asynchronous active-low source), `rst_n` (to the
`clk` domain). `rst_n` falls in the same instant as `arst_n` (no clock
needed) and rises STAGES `clk` edges after `arst_n` rises, always just after a
`clk` edge. Checked by `tb/sva/rst_sync_sva.sv` in every simulation run. Use one
per clock domain, all fed from the same external reset.

### 2.4 Checkers and models for reuse (simulation only)

| File | Use |
| --- | --- |
| `tb/sva/axis_protocol_sva.sv` + `tb/sva/sva_pkg.sv` | AXI4-Stream checker: payload stable while `tvalid && !tready`, `tvalid` not withdrawn before the handshake, no X on `tvalid` after reset, TLAST only with TVALID. Parameters `W`, `NAME`. Failures increment `sva_pkg::fail_count`. Projects 2 and 3 bind it unchanged. |
| `fault_injection/broken_binary_cdc.sv`, `broken_sync_cdc.sv` | Same ports and parameters as `async_fifo`; drop-in for fault campaigns |
| `fault_injection/skewed_gray_cdc.sv` | The correct design with the skew model, the control for fault campaigns |
| `tb/tb_fault_injector.sv` | `cdc_skew_model` (per-bit transport delay up to `+SKEW_PS`), `glitch_capture`, checker binds for the fault variants |

## 3. Reset requirements

* Each domain's reset must be asserted asynchronously and released
  synchronously to that domain's clock, i.e. come from a `rst_sync` (or
  equivalent) clocked by that domain's clock. The FIFO does not synchronize its
  own resets, so a SoC with one `rst_sync` per domain does not pay twice.
* Both resets must be asserted together (from the same external source). They
  may be released in either order and at any relative time; while one side is
  still in reset the other sees an empty (reader) or empty-and-not-full (writer)
  FIFO. Resetting only one side while the other keeps running is not supported:
  the pointers would disagree.
* During reset: `wfull = 0`, `rempty = 1`, pointers and synchronizers at 0.
  The memory is not reset (it never needs to be: a word is only read after it
  has been written).

## 4. Timing contract

All in edges of the *destination* clock; time ranges depend on where the source
edge falls in the destination period.

| Event | Latency | Measured |
| --- | --- | --- |
| word written into an empty FIFO → `rempty` low | SYNC_STAGES + 1 `rclk` edges (3 for the default), i.e. between SYNC_STAGES and SYNC_STAGES + 1 read periods | `results/latency_profile.json`: 3 edges in every run of every clock pair (SYNC_STAGES 2), 4 edges (SYNC_STAGES 3) |
| read from a full FIFO → `wfull` low | SYNC_STAGES + 1 `wclk` edges | same file |
| `rdata` after the read edge | combinational from `raddr` (one LUTRAM read) | — |
| sustained rate | one word per cycle of the slower clock, given enough depth | `results/throughput.json` |

`wr_level` and `rd_level` are combinational in their own domain from the local
binary pointer and the synchronized remote pointer (note that `wfull` and
`rempty` are registered, so for one cycle after a remote pointer arrives the
level has moved and the flag has not; combine them with care, e.g. report
FREE = 0 whenever `wfull`, as Project 3 does). They are **conservative**:
the reader never sees more data than is really there, the writer never sees more
free space than is really there (checked by `a_rd_level_safe` / `a_wr_level_safe`
against the true cross-domain occupancy in every regression run). The error is
at most the synchronizer latency's worth of remote operations.

## 5. FPGA constraints (copy into the SoC XDC, once per FIFO instance)

Vivado form, verified on Kintex-7 (`fpga/vivado/constraints.xdc`;
`report_cdc` shows every pointer endpoint Safe with exception
`Max Delay Datapath Only`).

```tcl
# One block per FIFO instance; set fifo to its hierarchical path, and the two
# clock periods. Bound = min(T_wr, T_rd): Gray pointers tolerate skew below one
# SOURCE period (results/cdc_faults.json, control variant), so the smaller
# period is a safe bound in both directions.
set fifo   u_soc/u_tx_fifo/u_fifo
set bound  [expr {min($t_wr_ns, $t_rd_ns)}]
foreach {sync} {u_sync_w2r u_sync_r2w} {
  set cap [get_cells -hier -filter "NAME =~ ${fifo}/${sync}/sync_pipeline_reg\[0\]*"]
  # Launch cells are DERIVED from the capture flops: synthesis merges the Gray
  # MSB flop into the binary MSB flop, so naming *ptr_gray_reg* misses a bit (B3)
  set src [get_cells -of_objects [all_fanin -flat -startpoints_only \
             [get_pins -of_objects $cap -filter {REF_PIN_NAME == D}]]]
  set_max_delay -datapath_only -from $src -to $cap $bound
  set_bus_skew                 -from $src -to $cap $bound
}
```

**Do not combine this with `set_clock_groups -asynchronous` on the same two
clocks.** In Vivado a clock-group exception takes precedence over
`set_max_delay`, and both pointer max-delay exceptions are then reported
"Totally overridden path by CG" (measured: `fpga/vivado/constraints.xdc`
style `groups`, `report_exceptions -ignored`). `set_bus_skew` would survive, the
route-delay bound would not. If other paths between the two clocks need
cutting, cut them by name (`set_false_path -from/-to` specific cells) or keep
the clock-group exception off these two clocks.

> **Recorded discrepancy.** The portfolio plans (Project 1 §7, Project 3 §0.6)
> describe the XDC as `set_clock_groups -asynchronous` *plus*
> `set_max_delay -datapath_only`. That combination silently drops the max-delay
> bound in Vivado, as shown above. This file is authoritative (Project 3 §0.2),
> so Project 3 uses the form above.

The memory read path (LUTRAM written in the write domain, read through the
combinational port by read-domain logic) is a cross-clock path in a full design.
It is safe by construction: a location is only read after its pointer has
crossed through SYNC_STAGES flops, so its data has been stable for at least
SYNC_STAGES read periods. Constrain it with
`set_max_delay -datapath_only` of one read period from the RAM cells
(`*u_fifo_mem/mem_reg*`) to the read-domain capture flops, or with a
`set_false_path` naming exactly those cells, never with a blanket clock
exception. Project 3 confirms the exact cell names in its own `report_cdc`.

## 6. Throughput / depth sizing rule

The FIFO sustains the slower clock's rate once its depth covers one pointer
round trip. The minimum full-rate depth per clock pair is measured by
`scripts/throughput_bench.py` (`results/throughput.json`,
`min_full_rate_depth`); use the measured value for the clock pair at hand,
plus any burst the producer can issue while the consumer is stalled. Project 3
sizes its TX FIFO with this rule. Its RX FIFO depth is set by the deadlock rule
instead (depth ≥ one FFT frame).

## 7. Regression JSON schema

Per run, schema `rtl-regression-v1` (one file per run):

| Field | Type | Meaning |
| --- | --- | --- |
| `schema` | string | `"rtl-regression-v1"` |
| `project` | string | repository name |
| `bench` | string | testbench top |
| `test` | string | test / profile name |
| `seed` | int | the seed that reproduces the run |
| `config` | object | every parameter and plusarg that shaped the run |
| `counts` | object | event counters; always includes `mismatches`, `assert_failures`, `check_failures` (all must be 0 for PASS) |
| `timing` | object | simulated time and cycle counts, plus bench-specific measurements |
| `result` | string | `"PASS"` or `"FAIL"` |
| `run_id`, `wall_s`, `returncode` | | added by the runner script |

Project-specific objects are allowed beside these (`coverage`, `sva`,
`first_failure`, `txn_hash` here; `numerical`, `stimulus` in fft_amba).

Suite roll-up, schema `rtl-regression-summary-v1`: `schema`, `project`,
`suite`, `wall_s`, `tools` (tool versions), `totals` (summed counters, plus
`runs`, `pass`, `fail`), `failed_runs` (list with `run_id`, `seed` and the
failure record). Project 3 writes and reads the same two schemas
(`rv_fft_soc/scripts/soclib.py`, `rv_fft_soc/scripts/parse_metrics.py`; the plan's
name for that script was `portfolio_metrics.py`).

## 8. Clock-ratio matrix (shared)

`scripts/afifo_lib.py` `CLOCK_MATRIX`, write/read periods in ps:
5000/11000, 7000/11000, 7000/13000, 10000/20000, 11000/7000, 13000/7000,
20000/10000, 10000/100000 (100 MHz → 10 MHz), 100000/10000 (10 → 100 MHz),
10000/10050 (100 MHz vs 99.5 MHz), 7519/27027 (133 MHz → 37 MHz). Every
simulation clock has a random initial phase and ±1 % half-period jitter.
