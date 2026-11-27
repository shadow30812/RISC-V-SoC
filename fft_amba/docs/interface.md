# fft_amba — interface contract (v1.0)

This file is the contract Project 3 (two-clock RV32I + FFT SoC) builds against.
It is frozen at `v1.0`; a change here is a new release with a regression test
and a postmortem entry. Every number below is either a parameter value or a
measurement reproduced by a script named next to it.

## 1. Module and parameters

`rtl/fft_top.sv`, module `fft_top`. File list in synthesis order: `synth/files.f`
(add `rtl/axis_if.sv` only for the testbench).

| Parameter | Default | Legal values | Meaning |
| --- | --- | --- | --- |
| `LOG2_N` | 8 | 2 … 10 | FFT size N = 2^LOG2_N (validated: 4, 8, 16, 64, 128, 256, 512, 1024) |
| `W_IN` | 16 | 16 (validated) | input component width (two's complement, Q1.15) |
| `W_INT` | 22 | W_IN+1 … W_IN+1+LOG2_N, and W_INT − OUT_W ≤ 15 | core output width; chosen by `scripts/precision_sweep.py` |
| `TW_W` | 16 | 8, 10, 12, 14, 16, 18, 20 | twiddle width (generated tables) |
| `OUT_W` | 16 | ≤ W_INT | output component width at `m_axis` |
| `ROUND_MODE` | 2 | 0 trunc, 1 half-up, 2 half-even, 3 half-away | rounding everywhere in the datapath |
| `SCHEDULE` | 0 | 0 grow-first, 1 scale-all | internal word-length schedule |
| `NATURAL_ORDER` | 1 | 0, 1 | 1: natural-order output; 0: bit-reversed |
| `AXIL_ADDR_W` | 8 | ≥ 5 | AXI4-Lite address width (offsets above 0xFF answer SLVERR) |
| `FRAME_FIFO_DEPTH` | 8 | power of two ≥ 2 | frames in flight (per-frame settings FIFO) |
| `OUT_SHIFT_RESET` | W_INT − OUT_W | 0 … S_MAX | reset value of `SCALE.OUT_SHIFT` |
| `FIXED_SHIFT` | −1 | −1, 0 … S_MAX | characterisation only: hard-wire the output shift |

Derived: `S_MAX = W_INT − OUT_W` (6 at the defaults); `n_scaled = W_IN + 1 + LOG2_N − W_INT`
(3 at N = 256).

## 2. Ports (single clock)

| Port | Dir | Width | Notes |
| --- | --- | --- | --- |
| `clk` | in | 1 | all logic on the rising edge |
| `rst_n` | in | 1 | active-low, **sampled synchronously**; assert ≥ 2 cycles; deassertion must be synchronous to `clk` (e.g. Project 1 `rst_sync`) |
| `s_axis_tvalid/tready/tdata/tlast` | in/out/in/in | 1/1/2·W_IN/1 | sample input, `tdata = {imag, real}` |
| `m_axis_tvalid/tready/tdata/tlast` | out/in/out/out | 1/1/2·OUT_W/1 | result output, `tdata = {imag, real}`; `tlast` is driven only together with `tvalid` |
| `s_axil_aw*`, `w*`, `b*`, `ar*`, `r*` | | addr AXIL_ADDR_W, data 32 | AXI4-Lite slave; `*prot` accepted and ignored |

There is no other port (no interrupt; status is polled through `STATUS`).

All outputs come from flops: `s_axis_tready`, `m_axis_*` and every AXI4-Lite
output are register outputs (register slices on both stream ports). No
combinational path crosses the module from input to output.

## 3. Data format

* Input sample `x[n] = real + j·imag`, each a signed W_IN-bit integer (Q1.15 at
  W_IN = 16; −32768 is legal).
* Output bin `k`: `y[k] ≈ X[k] / 2^(n_scaled + s)` where `X[k] = Σ x[n]·e^(−j2πkn/N)`
  in input-LSB units and `s` is the frame's `OUT_SHIFT`. With 16-bit in/out this is
  `y ≈ X · 2^(S_MAX − s) / (2N)` for any W_INT:

  | `OUT_SHIFT` | `S_MAX` | `S_MAX − 1` | `S_MAX − k` |
  | --- | --- | --- | --- |
  | output | X / (2N) (never saturates) | X / N | X · 2^(k−1) / N |

* Rounding: `ROUND_MODE` at every rounding point; the output is then saturated to
  OUT_W bits (never wraps). Internal arithmetic cannot overflow (guard bit,
  docs/fixed_point.md); this is asserted in simulation.
* Ordering (`NATURAL_ORDER = 1`): output beat `m` of a frame is bin `X[m]`,
  `m = 0 … N−1`. With `NATURAL_ORDER = 0` beat `m` is `X[bitrev(m)]`.

## 4. Frames

A frame is exactly N accepted input samples; frames are formed by **count**, and
`s_axis_tlast` is checked against the count (unless `CONFIG.TLAST_IGNORE = 1`):

| Input | Behaviour | Sticky flag |
| --- | --- | --- |
| TLAST on sample N−1 | normal frame | — |
| TLAST on sample k < N−1 | frame completed with N−1−k zero samples (input stalled meanwhile); still N outputs | `ERR_EARLY_TLAST` |
| no TLAST on sample N−1 | frame ends by count; next sample starts a new frame | `ERR_MISSING_TLAST` |
| more than N samples | = missing TLAST, then the excess starts the next frame (padded at its TLAST) | both |

Every frame produces exactly N output beats with `m_axis_tlast` on the last.

**Single-frame drain:** a frame followed by idle input (`s_axis_tvalid = 0`
forever) emerges completely; no further input is needed. Tested by every
regression run (each ends with idle input) and the `single_frame_drain` runs.

**Per-frame settings:** `SCALE.OUT_SHIFT` and `CONFIG.TLAST_IGNORE` are sampled
with each beat at its `s_axis` handshake; a frame uses the values in effect when
its **first** beat was handshaken. A SCALE write whose B response arrives before
that handshake applies to the frame; a write during the frame applies to later
frames only.

## 5. Register map (AXI4-Lite, 32-bit, word aligned)

| Offset | Name | Access | Fields |
| --- | --- | --- | --- |
| 0x00 | CONTROL | RW | [0] ENABLE (reset 1; 0 stalls the input, frames in flight still drain) · [1] SOFT_RESET (write 1: one-cycle datapath clear, reads 0) · [2] CLEAR_COUNT (write 1: FRAME_COUNT := 0, reads 0) |
| 0x04 | STATUS | RO / W1C | [0] BUSY (RO) · [1] DONE (W1C) · [2] ERROR = [4]∨[5] (RO) · [3] SAT (W1C) · [4] ERR_EARLY_TLAST (W1C) · [5] ERR_MISSING_TLAST (W1C) · [8] IN_FRAME (RO) |
| 0x08 | CONFIG | RW / RO | [0] TLAST_IGNORE (RW, reset 0) · [7:4] LOG2_N · [8] NATURAL_ORDER · [10:9] ROUND_MODE · [15:11] W_IN · [20:16] W_INT · [25:21] TW_W · [29:26] S_MAX · [30] SCHEDULE |
| 0x0C | SCALE | RW | [3:0] OUT_SHIFT (writes above S_MAX are clamped; read back to discover S_MAX) |
| 0x10 | VERSION | RO | `{8'h46 ('F'), major, minor, patch}` = **0x4601_0000** for v1.0.0 |
| 0x14 | FRAME_COUNT | RO | frames delivered on `m_axis` (wraps at 2^32) |
| 0x18 | SAT_COUNT | RO | output components (real and imaginary counted separately) that saturated in the last completed frame |
| 0x1C | PEAK_EXP | RO | [4:0] largest magnitude-bit count of any core output component of the last frame, before shifting · [31] VALID |

* Sticky bits stay set until written with 1 (a set event in the same cycle wins).
  They exist because a CPU in another clock domain reads them late.
* `DONE` and `FRAME_COUNT` advance when a frame's last beat is handshaken on
  `m_axis`. `SAT_COUNT`/`PEAK_EXP` update when the scaler processes a frame's last
  sample (two to four cycles earlier); read them after popping the frame.
* `BUSY` = a frame has started at the input and not yet left `m_axis`.
* Unmapped offsets answer **SLVERR** (read data 0). Writes to RO fields are ignored
  with OKAY. WSTRB byte enables apply to every writable field.
* Firmware shift rule (validated by `scripts/scaler_study.py`):
  `next OUT_SHIFT = clamp(PEAK_EXP − (OUT_W − 1), 0, S_MAX)`.

## 6. Reset sequence

1. Hold `rst_n` low ≥ 2 clock cycles (the bench uses 8). All valids, counters and
   registers reset; CONTROL.ENABLE = 1, SCALE.OUT_SHIFT = `OUT_SHIFT_RESET`.
2. Release `rst_n` synchronously. `s_axis_tready` rises within 2 cycles; streaming
   may start immediately, no register write is required.
3. `SOFT_RESET` (CONTROL[1]) clears the datapath and frame state, FRAME_COUNT,
   SAT_COUNT and PEAK_EXP; the other registers keep their values. AXI4-Stream
   forbids withdrawing TVALID, so **at most one output beat** that was already
   presented on `m_axis` when the soft reset hit is still delivered afterwards
   (it belongs to the aborted stream; firmware should discard data up to its next
   expected frame). During a soft reset `s_axis_tready` is low, so no input beat
   is accepted and lost; during `rst_n` the upstream master must keep TVALID low
   (AXI rule).

## 7. Latency and throughput (measured, `scripts/throughput_latency.py`)

* Throughput: one sample per cycle in steady state in and out
  (`results/throughput_latency.json`, input rate 1.000 at every N with continuous
  input and `m_axis_tready = 1`). Under backpressure the rate follows the
  probability of `m_axis_tready`.
* Isolated frame, continuous input and output, cycles from the first input
  handshake: first output valid after **N + 4·log2N + 6** cycles (94, 162, 294,
  554, 1070 for N = 64 … 1024); the whole frame has left after 207, 395, 775,
  1531, 3055 cycles. The minimum is set by the transform itself: X[0] needs every
  input sample.
* Clock: Fmax per size in `results/synthesis.json` (Kintex-7 xc7k325t-2, OOC);
  the SoC's clk_dsp must not exceed the value for the chosen N.

## 8. Reusable deliverables for Project 3

* `rtl/axi_lite_slave.sv` — generic AXI4-Lite front end with a wait-state-capable
  register-bank interface (`wr_req/wr_ack/wr_err`, `rd_req/rd_ack/rd_data/rd_err`;
  each request acknowledged exactly once, so reads may have side effects).
  Channel acceptance is independent; B and R valid ≥ 2 cycles after the request
  handshakes.
* `tb/assertions/axil_protocol_sva.sv` — standalone AXI4-Lite checker (handshake
  stability on all five channels, one response per accepted request, none without).
* `tb/assertions/axis_protocol_sva.sv` — Project 1's AXI4-Stream checker,
  implemented here to Project 1's specification because Project 1 had not
  delivered it when this file was frozen. *Status note (Oct 18, 2026):* Project 1
  now ships the master copy (`async_fifo/tb/sva/axis_protocol_sva.sv`, identical
  check logic); Project 3 binds that one.
* `python/run_reference.py` — stimulus/expected hex files for firmware constants.

## 9. Regression JSON schema (`rtl-regression-v1`)

Project 1's `docs/interface.md` owns this schema (§7 there, written after this
file was frozen, with the same top-level fields). The fields used here are: `schema`, `project`, `bench`, `test`, `seed`, `config{…}`,
`counts{frames_in, frames_out, samples_in, samples_out, compared, mismatches,
unexpected, missing, assert_failures, check_failures, …}`, `timing{…}`,
`numerical{…}`, `result` ("PASS"/"FAIL"). Suite roll-ups use
`rtl-regression-summary-v1` with `totals` and `failed_runs`.
