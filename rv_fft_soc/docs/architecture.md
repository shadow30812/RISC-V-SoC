# rv_fft_soc architecture

Written as the Phase 1 specification, before any RTL existed, and kept as the
reference since: the measurements of later phases are added where they
confirmed or changed a decision (§6 deadlock rule, §8 watchdog). This document
fixes the block structure, every module's interface and behaviour, the
exactly-once argument for MMIO, the deadlock rule, the watchdog, clocks and
resets. The register details are in
`memory_map.md`, the crossings in `cdc_analysis.md`, and the places where this
design departs from the plan or an upstream document in `upstream_notes.md`.

## 1. Block diagram

```text
                 clk_cpu domain                                         ║       clk_dsp domain
                                                                        ║
 ┌───────────────┐ mmio_*  ┌───────────┐ AXI4-Lite ┌──────────────────┐ ║
 │  rv32i_core   │────────▶│ mmio2axil │──────────▶│ axil_interconnect│ ║
 │ (RV32I v1.1)  │◀────────│ (master)  │◀──────────│  1 × 5 + default │ ║
 └───────────────┘         └─────┬─────┘           │  watchdog/orphan │ ║
                                 │ err event       └─┬──┬──┬──┬──┬────┘ ║
                                 ▼                   │  │  │  │  │      ║
 ┌───────────────┐ wdt/orphan  ┌─────────┐ [4]       │  │  │  │  │      ║
 │               │◀────────────│axil_timer│◀─────────┘  │  │  │  │      ║
 │               │             └─────────┘  TX_HWM/RX_HWM  │  │  │      ║
 │               │                ┌──────────┐ [0]        │  │  │      ║
 │               │                │ axil_spi │◀───────────┘  │  │      ║  SPI pins
 │               │                └──────────┘               │  │      ║
 │               │ ┌─────────────┐ [2]  m_axis ┌─────────────╫──┼────┐ ║ ┌──────────┐
 │               │ │axil2axis_tx │◀────┤──────▶│ TX axis_async_fifo  │═╬▶│          │
 │               │ └─────────────┘     │       └─────────────╫──┼────┘ ║ │ fft_top  │
 │               │ ┌─────────────┐ [3] │ s_axis┌─────────────╫──┼────┐ ║ │ (Proj 2) │
 │               │ │axis2axil_rx │◀────┤◀──────│ RX axis_async_fifo  │◀╬═│          │
 │               │ └─────────────┘     │       └─────────────╫──┼────┘ ║ │  s_axil  │
 │               │ ┌──────────────────────────────────────────────┐    ║ │    ▲     │
 │               │ │ axil_cdc [1]: 5 × axis_async_fifo (AW W AR ▶, B R ◀) ══╬═┼════╝     │
 │               │ └──────────────────────────────────────────────┘    ║ └──────────┘
 └───────────────┘                                                      ║
 ext_rst_n ─▶ rst_sync(clk_cpu) ─▶ cpu_rst_n           ext_rst_n ─▶ rst_sync(clk_dsp) ─▶ dsp_rst_n
```

`[i]` is the interconnect slave index (`memory_map.md` §2). Double lines (`═`)
are clock-domain crossings; all seven are Project 1 FIFOs.

## 2. Top-level parameters (`soc_top`)

| Parameter | Default | Meaning / constraint |
| --- | --- | --- |
| `LOG2_N` | 8 | FFT size N = 2^LOG2_N, 6 … 10 (64 … 1024) |
| `RX_ADDR_W` | `LOG2_N` | RX FIFO depth 2^RX_ADDR_W. **Must be ≥ LOG2_N** (§6); a smaller value is legal only in the negative-test configuration (`ALLOW_SMALL_RX = 1`) |
| `TX_ADDR_W` | 4 | TX FIFO depth 16 (§6) |
| `CDC_ADDR_W` | 1 | depth 2 for each of the five `axil_cdc` FIFOs (§5.6) |
| `SYNC_STAGES` | 2 | every FIFO pointer synchronizer and both `rst_sync` |
| `WDT_CYCLES` | 64 · N | interconnect watchdog, clk_cpu cycles (§8; 16384 at N = 256; set by measurement, the plan's example was 4096) |
| `RAM_ADDR_WIDTH` | 12 | RV32I instruction / data RAM, 16 KB each |
| `INIT_HEX`, `DINIT_HEX` | — | firmware images (`sw/build_fw.py`) |

## 3. Data paths

**Sample path (CPU → FFT).** `sw x, 0(TX_DATA)` → `mmio2axil` (AW + W) →
interconnect → `axil2axis_tx` → beat into the TX `axis_async_fifo` (clk_cpu
write side) → clk_dsp read side → `fft_top.s_axis`. The B response returns once
the beat is in the FIFO, so the store completes with the sample already on its
way to the FFT.

**Result path (FFT → CPU).** `fft_top.m_axis` → RX `axis_async_fifo` (clk_dsp
write side) → clk_cpu read side → `axis2axil_rx` → interconnect →
`mmio2axil` (R) → `lw` result.

**Control path.** FFT register accesses → interconnect slave 1 → `axil_cdc` →
`fft_top.s_axil` in clk_dsp, with the response coming back the same way.

## 4. The RV32I MMIO contract

Measured from the v1.1 RTL (`deps/rv32imc_zicsr/src/memory.v`, `hazard.v`). These
properties are what the bridge relies on, and Phase 2 asserts every one of
them in the unit bench and Phase 7 in the SoC bench:

| # | Property | Source |
| --- | --- | --- |
| C1 | `mmio_req`, `mmio_wr_en`, `mmio_addr`, `mmio_wdata` are functions of the EX/MEM pipeline register only, so they are constant while one instruction sits in MEM | `memory.v`: `is_mmio = is_mem_access && ex_mem_alu_result[31]`, `mmio_addr = ex_mem_alu_result`, `mmio_wdata = ex_mem_rs2_data` |
| C2 | The MEM-stage instruction leaves MEM at the end of every cycle in which `stall_mem` is low. For an MMIO instruction `stall_mem = !mmio_ready`, so it leaves at the end of exactly the cycle in which `mmio_ready` is high | `memory.v` `stall_mem`; MEM/WB loads when `!stall_mem`; `hazard.v` `stall_ex = stall_mem` |
| C3 | Nothing else removes an instruction from MEM: mispredicts flush IF/ID, I-cache misses flush EX, halts freeze fetch | `hazard.v` (`flush_ex` only when `!stall_mem`), `decode.v` |
| C4 | `mmio_rdata` is sampled combinationally in the `mmio_ready` cycle | `memory.v` load mux |
| C5 | Back-to-back MMIO instructions keep `mmio_req` high across the boundary: in the cycle after `mmio_ready`, a high `mmio_req` belongs to the *next* instruction | C2 |

## 5. Modules

Each entry gives purpose, interface, state, behaviour and the phase that builds
and tests it. Every new module is SystemVerilog-2017 (synthesizable subset,
`` `default_nettype none ``, `input wire logic` ports, as Project 1 requires),
with a **synchronous** active-low reset, like the `axi_lite_slave` front end and `fft_top`
from Project 2. Each domain's `rst_n` comes from `rst_sync`, and clocks run during
reset (§9). RV32I v1.1 keeps its asynchronous reset (upstream, unchanged).
AXI4-Lite ports use `s_axil_*` / `m_axil_*` with 32-bit data.

### 5.1 `mmio2axil` (Phase 2)

**Purpose.** It turns the core's level-held MMIO request into exactly one
AXI4-Lite transaction per instruction.

**Interface.** It takes `clk`, `rst_n` and the core's MMIO port (`mmio_req`,
`mmio_wr_en`, `mmio_addr`, `mmio_wdata`, `mmio_rdata`, `mmio_ready`). It drives
a full AXI4-Lite master port `m_axil_*`, with 32-bit address and data and
`*prot = 3'b000`. It also emits an error event: `err_valid` (one-cycle pulse),
`err_resp[1:0]`, `err_addr[31:0]` and `err_write`.

**State.** One FSM: `IDLE → ISSUE → WAIT_RESP → DONE → IDLE`. Alongside it:
- registered copies of the address, write data and direction;
- `aw_done` / `w_done` flags;
- the captured read data and response.

**Behaviour.**

| State | Outputs | Leaves when |
| --- | --- | --- |
| IDLE | all valids 0, `mmio_ready = 0` | `mmio_req`: latch address, data and direction, go to ISSUE |
| ISSUE (read) | `arvalid = 1` until the AR handshake | AR handshake → WAIT_RESP |
| ISSUE (write) | `awvalid` and `wvalid` raised together, each held until its own handshake (`aw_done`, `w_done`), `wstrb = 4'hF` | both done → WAIT_RESP |
| WAIT_RESP | `rready` (read) or `bready` (write) = 1 | R / B handshake: capture `rdata` (0 if `rresp ≠ OKAY`) and the response → DONE |
| DONE | `mmio_ready = 1` for this one cycle, `mmio_rdata` = captured data; `err_valid` = 1 if the response was not OKAY | always → IDLE |

All AXI and MMIO outputs come from flops. A B or R response can only arrive
after the last request handshake, which is no earlier than the first cycle in
WAIT_RESP, so `bready`/`rready` need only be high there. Read data on an error
is 0 (plan §5: RV32I has no bus-error trap, so the access completes and the
timer latches the error).

**Exactly-once argument.**
- ISSUE is entered only from IDLE.
- IDLE is entered only from DONE or reset.
- DONE lasts one cycle, with `mmio_ready = 1`, so by C2 the instruction that caused the transaction leaves MEM at the end of DONE.
- In the following IDLE cycle, a high `mmio_req` therefore belongs to a new instruction (C5).

So each instruction causes exactly one ISSUE: one AR handshake per MMIO load, and one AW plus one W handshake per MMIO store.

**Latency.** One cycle from `mmio_req` to the first valid (IDLE → ISSUE),
plus the interconnect and slave, plus one cycle (DONE). Phase 9 measures it per
slave (`mmio_latency.py`). A combinational IDLE-cycle issue would save one cycle
per access, at the price of combinational AXI outputs; the registered version
is the baseline, and the alternative is measured before it is considered.

**Why DONE exists, and the fault variant.**
- `mmio_ready` is a flop, so it is high one cycle after the response handshake. In that cycle the instruction is still in MEM with `mmio_req` high, and it leaves only at the end of the cycle (C2).
- A bridge that went from WAIT_RESP straight to IDLE would see that same request in IDLE and issue it a second time. DONE is the state that ignores `mmio_req` for exactly that cycle.
- `fault_injection/mmio2axil_double_issue.sv` is this bridge with the DONE state removed. Every MMIO access is issued twice. An RX `DATA` read pops two results, and the duplicate's `mmio_ready` completes the *next* MMIO instruction with stale data.
- It must trip the exactly-once checks in the unit bench, and lose samples in the SoC (Phase 8).

**Verification (Phase 2).**
- Bench: a behavioural MEM-stage driver that obeys C1–C5, against a memory slave with random latency and random OKAY/SLVERR/DECERR responses.
- Stress: long slave stalls and random back-to-back sequences.
- Assertions: `axil_protocol_sva` on the master port, and per-instruction counts of AR, AW and W handshakes, which must be exactly 1 or 0 as appropriate.

### 5.2 `axil_interconnect` (Phase 3)

**Purpose.** Address decode from one master to `N_SLAVES` slaves, with a
default slave and a watchdog.

**Interface.**
- One slave port `s_axil_*` (from the bridge).
- `N_SLAVES` master ports `m_axil_*[i]` with 32-bit addresses; each slave uses only its low address bits.
- Parameter arrays `BASE[i]`, `MASK[i]`, plus `WDT_CYCLES`.
- Event outputs `wdt_event`, `orphan_event` and `evt_slave` (index).

**State.**
- Holding registers for AW, W and AR from the master, accepted independently, so AW and W may arrive in either order or together.
- The selected slave index and direction.
- A watchdog counter.
- Per slave: an `orphan` flag plus `orph_aw` / `orph_w` / `orph_ar` pending-handshake flags.

**Behaviour.**

1. **One transaction outstanding.** The interconnect accepts a new master request only after it has returned the response to the previous one. An in-order CPU with a blocking MMIO port never has more than one, so this costs nothing (README states it).
2. **Decode.** A write is decoded once AW is held; W is held until then. The decode is `hit[i] = (addr & MASK[i]) == BASE[i]`.
   - No hit → the internal default slave answers DECERR one cycle later, with read data 0.
   - Overlapping regions are a parameter error (`$fatal` at elaboration).
3. **Forward.** The request is presented to slave `i`, with each valid held until its own handshake (AXI rule), and the response is returned to the master unchanged.
4. **Watchdog.** The counter starts when the request is first presented to the slave and runs until its response. If it reaches `WDT_CYCLES`:
   - the master immediately gets SLVERR (read data 0), and `wdt_event` pulses;
   - slave `i` becomes **orphaned**: any request handshake not yet done stays presented until it completes (a VALID is never withdrawn), and the one response the slave still owes is accepted and discarded when it comes;
   - while slave `i` is orphaned, new master requests to it are answered SLVERR at once, without being forwarded, and `orphan_event` pulses;
   - requests to other slaves proceed normally;
   - the orphan state clears when the owed response has been swallowed.

   A hang therefore becomes a bounded, diagnosable error: the CPU continues, and the timer records the watchdog event, the address and the direction.

**Verification (Phase 3).**
- Bench: random-latency slave models, including a slave that never answers and one that answers after the watchdog.
- Checks: the decode table, DECERR, watchdog SLVERR, orphan swallowing, and AW/W in every relative order.
- `axil_protocol_sva` bound on the master port and on every slave port.

### 5.3 `axil_timer` (Phase 4)

**Purpose.** Cycle counter, error capture, FIFO high-water marks and the test
signature register (`memory_map.md` §8).

**Interface.**
- `s_axil_*` (via `axi_lite_slave`).
- The bridge's error event and the interconnect's events.
- `tx_wr_level`, `rx_rd_level` (clk_cpu-local FIFO levels).
- Debug outputs `test_we`, `test_value`, `console_we`, `console_char` for the testbench; unconnected on FPGA.

**State.** A 64-bit counter and the latched high word, BUS_ERR, ERR_ADDR,
ERR_COUNT, the two high-water marks, TEST.

### 5.4 `axil_spi` (Phase 4)

**Purpose.** The legacy SPI master behind AXI4-Lite at its old addresses
(`memory_map.md` §4).

**Structure.** The register logic of RV32IMC_Zicsr's legacy `system.v` (the CPHA/CPOL
register, status assembly, push on DATA write) behind an `axi_lite_slave` bank
that acknowledges in the request cycle. The SPI master itself is
`core.v`/`fifo.v`/`top.v`, from the copies imported into the RV32IMC_Zicsr Vivado
project (the same sources RV32IMC_Zicsr's own regressions compile).

**Test.** RV32IMC_Zicsr's `spi_loopback` program, unchanged, on core + bridge +
interconnect + `axil_spi`, with MISO looped to MOSI.

### 5.5 `axil2axis_tx`, `axis2axil_rx` (Phase 5)

**Purpose.** The memory-mapped stream ports (`memory_map.md` §6, §7).

**Structure.** An `axi_lite_slave` front end with a bank that answers with wait
states:
- **TX:** a DATA / DATA_LAST write drives `m_axis_tvalid = wr_req && addr_is_data && wstrb == 4'hF`, with `tdata = wr_data` and `tlast = (addr == DATA_LAST)`, and `wr_ack = m_axis_tready` for those addresses. The beat is pushed in the same cycle the write is acknowledged, so the two happen exactly together. TVALID depends only on registered state, never on TREADY, and it stays high until the handshake because `wr_req` is held until `wr_ack`.
- **RX:** a DATA read drives `s_axis_tready = rd_req && addr_is_data`, with `rd_ack = s_axis_tvalid` and `rd_data = s_axis_tdata`. One pop per acknowledged read.

**Verification (Phase 5).**
- Single-clock loopback (TX → RX directly): beat count, TLAST placement, blocking, and STATUS accuracy against a model.
- The same through the two `axis_async_fifo` instances across the clock matrix.
- `axis_protocol_sva` on every stream port.

### 5.6 `axil_cdc` (Phase 6)

**Purpose.** It carries the FFT control port from clk_cpu to clk_dsp and back.

**Structure.** Each AXI4-Lite channel is a valid/ready stream, so each is one
Project 1 `axis_async_fifo` with `HAS_TLAST = 0`:

| Channel | FIFO direction | Payload (bits) |
| --- | --- | --- |
| AW | cpu → dsp | `awaddr[7:0]`, `awprot[2:0]` (11) |
| W | cpu → dsp | `wdata[31:0]`, `wstrb[3:0]` (36) |
| AR | cpu → dsp | `araddr[7:0]`, `arprot[2:0]` (11) |
| B | dsp → cpu | `bresp[1:0]` (2) |
| R | dsp → cpu | `rdata[31:0]`, `rresp[1:0]` (34) |

`s_axil_xREADY = s_axis_tready = !wfull` and `m_axil_xVALID = m_axis_tvalid =
!rempty`. The Project 1 contract (`m_axis_tvalid` stays high until the handshake,
the head is stable) gives AXI-compliant channels on the far side.

- **Depth.** 2 per channel (`CDC_ADDR_W = 1`, inside Project 1's validated range). The interconnect has at most one transaction outstanding, so each channel holds at most one beat; depth 2 is the smallest legal FIFO.
- **Alternative.** A req/ack toggle handshake per channel would need a new CDC primitive with its own verification. The FIFO version reuses Project 1's verified crossing, so the SoC has one crossing mechanism. The cost (five FIFOs instead of five toggle synchronizers) is measured in Phase 10.

**Verification (Phase 6).** A random AXI4-Lite master in clk_cpu and a memory
slave in clk_dsp, across the Project 1 clock matrix. Every request must get
exactly one response with the right data, in order, with protocol SVA on both
sides.

### 5.7 Upstream blocks (unchanged)

| Block | Instances | Configuration |
| --- | --- | --- |
| `rv32i_core` | 1 | `RAM_ADDR_WIDTH = 12`; MMIO port to `mmio2axil`; halt outputs to the testbench |
| `axis_async_fifo` | 2 stream + 5 in `axil_cdc` | TX: `DATA_WIDTH 32`, `ADDR_WIDTH TX_ADDR_W`, `HAS_TLAST 1`, `EN_LEVEL 1`. RX: `ADDR_WIDTH RX_ADDR_W`, `HAS_TLAST 1`, `EN_LEVEL 1`. CDC: `HAS_TLAST 0`, `EN_LEVEL 0` |
| `rst_sync` | 2 | `STAGES = SYNC_STAGES`, one per domain, both fed by `ext_rst_n` |
| `fft_top` | 1 | `LOG2_N`, other parameters at their defaults (`NATURAL_ORDER = 1`, `W_INT = 22`, `AXIL_ADDR_W = 8`) |

### 5.8 `soc_top` (Phase 7)

**Purpose.** The structural top: it instantiates and wires the above.
- **Ports:** `clk_cpu`, `clk_dsp`, `ext_rst_n`, the SPI pins, and debug outputs for the testbench (halt status, timer TEST/CONSOLE).
- **Generation:** clock generation (MMCM) belongs to the FPGA wrapper, not to `soc_top`.

## 6. Deadlock rule and FIFO sizing

**Blocking points.**
- A TX DATA write waits while the TX FIFO is full.
- An RX DATA read waits while the RX FIFO is empty.
- The FFT input waits while the FFT cannot advance, which ultimately happens when its output is backpressured.

**Possible wait-for cycle.** The CPU, blocked in a TX write, waits for TX space. TX space waits for the FFT input, the FFT input waits for its output, and the output waits for RX space. RX space waits for the CPU to read, and the CPU is blocked. So the system deadlocks when the beats the CPU has pushed but not yet popped exceed what the path can hold: `C = TX_DEPTH + C_fft + RX_DEPTH`, where `C_fft` is the number of beats the FFT can hold with its output stalled.

**Rule.** `C_fft` is **not** part of the FFT's interface contract, so the SoC must not depend on it. The firmware rule F1 (§7) keeps the outstanding beat count at most N, and the hardware rule `RX_DEPTH ≥ N` makes that safe with `C_fft = 0`:

> **RX FIFO depth ≥ N, and firmware pushes a frame only after it has popped
> every result of the previous one.** The FFT consumes all N inputs of the frame
> without its output ever being blocked, because the RX FIFO can absorb all N
> results. Single-frame drain (FFT interface §4) then delivers the whole frame
> with no further input, so the CPU's N reads all complete.

The second cycle is the CPU waiting for RX data before it has pushed the whole
frame. F2 rules that out, since a frame is always pushed completely, with
DATA_LAST, before the first read.

**Negative tests (Phase 8).** These show the rule is necessary, and that
breaking it ends in a watchdog SLVERR, not a hang:
1. **Push without popping:** frames pushed back to back with no reads. The CPU stalls once the beats outstanding exceed the path capacity. The watchdog must answer that TX write with SLVERR, BUS_ERR.WDT_TIMEOUT must be set, and ERR_ADDR must be TX DATA. The beat index at which the stall happened is recorded, which measures `C` for the configuration (and so `C_fft`).
2. **Small RX** (`ALLOW_SMALL_RX = 1`, RX depth < N): the same push-then-pop firmware as the normal tests. The result, a stall plus SLVERR or completion, is recorded together with the measured `C_fft`. Plan §6 expects a stall; whether it happens depends on `C_fft`, which this test measures instead of assuming.
3. **Incomplete frame:** N − 1 samples are pushed and then a read is attempted. The FFT waits for the last sample, so the read must end in SLVERR with ERR_ADDR = RX DATA.

**Measured (Phase 8, `results/system/logs/neg_*.log`).**

| Test | Configuration | Result |
| --- | --- | --- |
| push without popping | N = 256, RX 256, TX 16 | stalls after 786 (dsp faster), 788 (cpu faster), 801 (clk_dsp 10× slower) beats; watchdog SLVERR on the TX write |
| push without popping | N = 64, RX 64, TX 16 | stalls after 210 beats |
| small RX, push a frame then pop | N = 256, RX 64 (`ALLOW_SMALL_RX`) | the frame **completes** at all three ratios |
| incomplete frame | N = 256 | RX DATA read answered SLVERR after 16399 cycles (watchdog 16384 plus the path); after the frame is completed, the orphaned RX port releases and the other N − 1 results pop normally |

The path holds about TX + RX + 2N beats, so `C_fft` is about 2N: the FFT keeps about two frames while its output is blocked (786 − 16 − 256 = 514 at N = 256; 210 − 16 − 64 = 130 at N = 64). With this FFT, an RX FIFO smaller than N therefore does **not** deadlock a single frame. The plan's §6 expectation does not hold here, because it depends on `C_fft`, which the FFT's interface does not specify. The rule stays `RX_DEPTH ≥ N`: it is the only depth that is safe without relying on unspecified FFT buffering, which a future FFT revision could shrink.

**TX depth.** Project 1's measured minimum full-rate depth is 8 for every
SYNC_STAGES = 2 clock pair in its matrix (16 for one near-equal pair at
SYNC_STAGES = 3; `deps/async_fifo/results/throughput.json`). The CPU's own MMIO
rate is far below one beat per clk_cpu cycle, since each store is a full bridge
round trip, so TX depth 16 is not a bottleneck. Phase 9 records TX_HWM to show
how much of it is used.

**RX depth.** `RX_DEPTH = N` by the rule above. An overlapped mode, pushing frame
k+1 before popping frame k, would need `RX_DEPTH ≥ 2N`. It is future work
because the rule above already permits the plan's back-to-back-frames test:
frames whose pushes follow the previous pops without idle time.

## 7. Firmware rules

| # | Rule | Why |
| --- | --- | --- |
| F1 | Push frame k+1 only after popping all N results of frame k | deadlock freedom with `RX_DEPTH ≥ N` (§6) |
| F2 | A frame is exactly N beats; the last one is written to DATA_LAST | the FFT checks TLAST against its count (interface §4) |
| F3 | Write SCALE / CONFIG before the frame's first TX write | settings apply to a frame if their B response precedes its first input handshake; the blocking bridge makes the order program order |
| F4 | Read SAT_COUNT / PEAK_EXP only after popping the frame's last beat | they update before the last beat leaves the FFT (interface §5); the read crosses `axil_cdc` afterwards |
| F5 | MMIO accesses are word loads and stores only | `mmio2axil` sends `WSTRB = 4'hF`; the core asserts against sub-word MMIO |

## 8. Watchdog limit

`WDT_CYCLES` must exceed the longest *legitimate* stall, or the watchdog turns a
slow but correct access into an error. Under F1 and F2, the longest legitimate
stall is the first RX DATA read of a frame. It waits for:
- the last sample to cross the TX FIFO: SYNC_STAGES + 1 clk_dsp edges plus the FIFO write cycle (Project 1 interface §4);
- the FFT to produce its first output after its last input;
- that output to cross the RX FIFO: SYNC_STAGES + 1 clk_cpu edges.

The FFT interface gives the first-output time from the first input under
continuous input, N + 4·log2N + 6 cycles, but not the time from the last input
under a slow, irregular input. That term is measured in Phase 7 as the maximum
observed MMIO stall per clock ratio (`mmio_latency.py`). The plan's example was 4096.
Phase 7 records the measured maximum stall at the slowest ratio in the matrix
(clk_dsp 10× slower than clk_cpu) and either confirms at least a 4× margin or
raises the default, with the measurement recorded here.

**Measurement (Phase 7, N = 256, `results/system_soc_summary.json`).** The longest MMIO stall over 54 firmware runs at six clock ratios was 2402 clk_cpu cycles. It was the first RX DATA read of a frame in `fft_early_tlast` with clk_dsp 10× slower than clk_cpu: the FFT first pads the short frame with zeros at its own clock rate. That is a 1.7× margin against 4096. The N = 1024 runs (Phase 8) measured 5285 cycles in the same case, which is only 3.1× below 16384. The legitimate wait grows with N, so the default is **64 · N** clk_cpu cycles: 16384 at N = 256 (6.8× margin), 65536 at N = 1024 (12.4×), and 4096 at N = 64, where the same case measured 624 cycles (6.6×). Every size therefore keeps at least the 4× margin (`results/system/*.json`, `max_mmio_stall`).

## 9. Clocks and resets

* **Simulation.** Independent `clk_cpu` and `clk_dsp` generators over Project 1's clock matrix (interface §8), with random initial phase and ±1 % jitter. The matrix covers dsp faster, cpu faster, near-equal and prime ratios.
* **FPGA (Phase 10).** Two MMCM outputs at the frequencies each domain closes at:
  - clk_cpu: below the RV32I v1.1 limit (Fmax 154.4 MHz alone on `xc7k325tffg900-2`, before the SoC logic);
  - clk_dsp: below the FFT's measured limit (276.5 MHz out of context for N = 256, `fft_amba/results/synthesis.json`).
  
  The two clocks are treated as unrelated. Constraints follow Project 1 interface §5: `set_max_delay -datapath_only` plus `set_bus_skew` on every Gray-pointer bit, and **no** `set_clock_groups` on the two clocks, which would override those bounds (`upstream_notes.md` N1).
* **Resets.** `ext_rst_n` feeds one `rst_sync` per domain: asynchronous assertion, SYNC_STAGES-edge synchronous release.
  - The two domains may leave reset in either order (Project 1 interface §3). While one side is still in reset, each FIFO looks empty to its reader and not full to its writer: a CPU access to the FFT, or a TX push, waits in the FIFO until clk_dsp leaves reset.
  - `fft_top` samples `rst_n` synchronously and needs it low for at least 2 cycles. `rst_sync` holds it low for at least SYNC_STAGES clk_dsp edges after `ext_rst_n` rises, provided clk_dsp runs during reset, which is a stated requirement for the board.
  - The FFT's CONTROL.SOFT_RESET clears its datapath only; it does not touch the AXI4-Lite slave or the FIFOs.
  - Phase 8 tests both release orders.

## 10. Phase plan and evidence

| Phase | Builds | Lands in the repository |
| --- | --- | --- |
| 1 | this specification | `docs/architecture.md`, `memory_map.md`, `cdc_analysis.md` (inventory), `cdc_checklist.md` (planned answers), `upstream_notes.md` |
| 2 | `mmio2axil`, unit bench | `rtl/mmio2axil.sv`, `tb/unit/tb_mmio2axil.sv`, `tb/sva/mmio2axil_sva.sv`, `fault_injection/mmio2axil_double_issue.sv`; runs by `scripts/run_unit.py` |
| 3 | `axil_interconnect`, unit bench | `rtl/axil_interconnect.sv`, `tb/unit/tb_axil_interconnect.sv`, `tb/unit/axil_mem_slave.sv` |
| 4 | `axil_timer`, `axil_spi`; core + bridge + interconnect running `spi_loopback` | `rtl/axil_timer.sv`, `rtl/axil_spi.sv`, `tb/tb_cpu_bus.sv`; `scripts/run_system.py --suite cpu_bus` |
| 5 | `axil2axis_tx`, `axis2axil_rx`: loopback, then through `axis_async_fifo` | `rtl/axil2axis_tx.sv`, `rtl/axis2axil_rx.sv`, `tb/unit/tb_stream_ports.sv` |
| 6 | `axil_cdc` across the clock matrix | `rtl/axil_cdc.sv`, `tb/unit/tb_axil_cdc.sv` |
| 7 | `soc_top` with `fft_top`, firmware | `rtl/soc_top.sv`, `sw/`, `tb/tb_soc.sv`, `tb/sva/soc_binds.sv`; `run_system.py --suite soc` |
| 8 | system regression, negative tests, fault campaign | `scripts/run_system.py` (suites `soc_sizes`, `soc_reset`, `soc_neg`, `faults`), `fault_injection/axis_fault_fifo.sv`, `scripts/fault_campaign.py`, `scripts/mutation_check.py` |
| 9 | benchmarks | `sw/gen_bench.py`, `sw/bench/`, `scripts/bench_speedup.py`, `cycle_breakdown.py`, `mmio_latency.py`, `energy_per_frame.py` |
| 10 | FPGA implementation | `fpga/vivado/` (`fpga_top.sv`, `constraints.xdc`, `run_vivado.tcl`), `scripts/utilization_breakdown.py`, `cdc_report_parse.py`, `yosys_synth.py` |
| 11 | documentation, results table | `README.md`, `docs/results.md`, `results.json` (`scripts/parse_metrics.py`) |
