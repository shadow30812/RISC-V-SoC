# Project 5 design: AXI4 burst DMA, interrupt controller and coherent buffers (rv_fft_soc v2.0)

Status: written as the Phase 1 specification before any DMA RTL; since then
**implemented** (Phases 0, 2–6: `RV32IMC_Zicsr/src/axi4_ram_port.v`, `rtl/axi4_dma.sv`,
`rtl/axil_intc.sv`, `rtl/axis_route.sv`, `rtl/soc_top.sv` EN_DMA). Where the
implementation changed the specification, the text below says so ("v2.0
change"), and `docs/v2_findings.md` records why. The performance prediction
of §8 was fixed before measuring and is left as it was. Where
this document departs from the project's original plan, it says so and why
(§2).

## 1. Why a DMA, and what it can gain

On the v1.0 SoC every FFT sample crosses the MMIO bridge as one `sw` (push)
and one `lw` (pop), 8 clk_cpu cycles each. At N = 256 with clk_dsp twice
clk_cpu, a frame takes **7,318 clk_cpu cycles**. Push and pop take 7,262
of them and the FFT itself about 388 (`results/bench/cycle_breakdown.json`).
Phase G found the same 7,316 cycles on the RV32IM core: the accelerated
path is bound by bus round trips, not by the CPU. The speedup over RV32IM
software is 47.6× (`docs/phase_g.md`). A DMA engine moves the samples with
bursts on its own port while the CPU waits, sleeps or does other work.

Two bounds frame the expected gain:

- **FFT-limited bound** (v1.0 `cycle_breakdown.py`): PIO cycles divided by
  the FFT's own frame time, **18.9×** at N = 256 (dsp_faster).
- **Model** (§6, `scripts/dma_model.py`): DMA streams run at one beat per
  clk_cpu cycle, half the FFT's rate when clk_dsp = 2 × clk_cpu. That gives
  **720 cycles per frame, 10.2×**, 54 % of the bound. The measurement in
  Phase 8 confirms or refutes this.

## 2. Changes against the plan

| Plan | This specification | Why |
| --- | --- | --- |
| `axil_clint` at 0x8005_0000, `axil_intc` at 0x8006_0000 | `axil_clint` at **0x8006_0000** (built in Project 4 Phase G), `axil_intc` at **0x8005_0000** | Phase G placed the CLINT at 0x8006_0000 because v1 `bus_test` uses 0x8005_0000 as its "unmapped address" probe, and v1 firmware had to stay byte-identical. In v2.0 the intc takes 0x8005_0000, and `bus_test` moves its probe to **0x800F_0000**, which is unmapped in every version. The v1 images change in that one constant; the v1 numbers do not depend on it. |
| Phase 5 adds `axil_clint` | already done (Phase G) | `irq_timer`, `irq_software` and the `time` CSR work on v2/v2m/v2mc today. |
| "FENCE invalidates the D-cache" option | only `fence i,r` invalidates (predecessor: device input, successor: memory reads), and only in the software-coherency build (§4.3) | Plain `fence` is a legal no-op in v2.0, and existing firmware uses it. Restricting the side effect to the one FENCE form that means "device input before my reads" leaves all other code unchanged. |

## 3. Block diagram

```text
                 clk_cpu                                                          ||  clk_dsp
RV32IMC_Zicsr v2.1 --- dram port A <== AXI4 (point-to-point) ==+                          ||
  |  ^  ^         (axi4_ram_port)                       |                          ||
  |  |  +---- snoop: word address of every DMA write ---+                          ||
  |  +------- irq_external <-- axil_intc <-- mm2s_done, s2mm_done, dma_err        ||
  |  +------- irq_timer / irq_software <-- axil_clint                             ||
  v                                                     |                          ||
mmio2axil --> axil_interconnect (1 x 8) --+-> axil_spi     0x8000_0000             ||
                                          +-> axil_cdc     0x8001_0000 ===[FIFOs]===> fft_top.s_axil
                                          +-> axil2axis_tx 0x8002_0000 --+         ||
                                          +-> axis2axil_rx 0x8003_0000 <-+--+      ||
                                          +-> axil_timer   0x8004_0000   |  |      ||
                                          +-> axil_intc    0x8005_0000   |  |      ||
                                          +-> axil_clint   0x8006_0000   |  |      ||
                                          +-> axi4_dma     0x8007_0000   |  |      ||
                                                 | MM2S --> axis_route_tx --[axis_async_fifo]--> fft_top.s_axis
                                                 | S2MM <-- axis_route_rx <-[axis_async_fifo]--- fft_top.m_axis
                                                 +== AXI4 master (to dram port A) ==+
```

Everything new is in clk_cpu, so **no clock crossing is added**: `report_cdc`
must list the same crossings as v1.0, with 0 unsafe. The stream routers sit
on the clk_cpu side of the existing async FIFOs.

## 4. Core change (Phase 0, RV32IMC_Zicsr v2.1)

### 4.1 Port A of the data RAM as an AXI4 slave

`ram.v` port A drives the instruction RAM for the I-cache. The data RAM's
port A is unused. A new parameter `EN_DMA_PORT` brings it out of `rv32i_core`
through `axi4_ram_port`:

- INCR bursts of 1–256 beats, 32-bit data, WSTRB honoured;
- read and write channels arbitrated onto the single BRAM port, round-robin per
  burst (a burst is never interleaved with the other direction);
- read data pipelined so an unthrottled burst streams **1 beat per cycle**;
  v2.0 detail: a registered one-deep "next AR" slot lets chained read bursts
  follow with no gap (4 × 64 beats in 256 cycles, measured), and up to 5 short
  read bursts can be outstanding (2-entry output FIFO + RAM pipeline + current + slot);
- SLVERR for any beat outside the data RAM (the DMA reports it, §5.4);
- addresses: the data RAM's CPU view, `0x0001_0000 + 4·index`
  (`DATA_BASE`), so firmware passes ordinary pointers.

*Alternatives.* (a) Put the DMA on the CPU's D-cache port with an arbiter:
every DMA beat would stall the CPU, and it would put the DMA on the core's
timing-critical MEM path. (b) A separate buffer RAM for DMA: no coherency
problem at all, but the CPU must copy into it, which is the work the DMA is
meant to remove. The second BRAM port is free and costs nothing.

### 4.2 Coherency: snoop invalidation (default)

The D-cache is write-through, so data the CPU wrote is already in RAM when
the DMA reads it. That direction needs no action. The other direction does:
a DMA write to a word that the D-cache holds would leave a stale copy, and
the CPU would read old data.

Every DMA write beat presents its word address to the D-cache. If the line at
that index holds that tag, its valid bit clears in the same cycle. v2.0 detail: the
compare uses only the tag bits that select a RAM word, so an alias address of
the word is invalidated too. A DMA write to the word that a fill is fetching, in any
cycle of the fill, keeps that line invalid (a 1-bit `fill_poison`). So the cache
is coherent even after a same-cycle collision, which §4.4 forbids. The
D-cache has **one-word lines**, so one compare per beat is exact. There is
no partial line and no false sharing. The cost is one tag-array read port (the tags
are LUT RAM, so it is a second LUT-RAM read) and one comparator.

*Why the line length matters.* With multi-word lines (a future D-cache
study), a DMA write would have to invalidate the whole line, including words
the CPU wrote but the DMA did not. Write-through makes that safe (RAM has
the CPU's data), so the rule "snoop invalidates the line" stays correct;
it only costs refills.

### 4.3 Alternative kept behind a parameter: software invalidation

`DMA_COHERENCY = "snoop"` (default) or `"software"`. In the software build,
`fence i,r` (FENCE with predecessor = device input, successor = memory
reads, the RISC-V way to say "order device input before my reads")
invalidates the whole D-cache in one cycle (the valid bits are flip-flops).
Plain `fence` stays a no-op. Firmware for the software build must execute it
after a DMA write completes and before reading the buffer. The README reports
both builds' LUTs, cycles per frame, and what happens when the fence is
forgotten (a negative test: stale results, detected by the firmware's
checksum).

### 4.4 Same-address collisions

A 7-series BRAM gives undefined read data when its two ports access the same
address in the same cycle and at least one of them writes. The rule is the
firmware's: **the CPU does not touch a buffer while a DMA on it is active.**
A simulation assertion in `ram.v` flags every same-address collision, and a
negative test breaks the rule on purpose to show the assertion works.

## 5. `axi4_dma`

### 5.1 Channels

- **MM2S** (memory to stream): reads LENGTH words from ADDR and emits them on
  AXI4-Stream, with TLAST on the last beat of the transfer.
- **S2MM** (stream to memory): accepts beats and writes them from ADDR. It
  completes on TLAST or after LENGTH beats, whichever comes first, and
  reports ACTUAL_LENGTH. Beats that arrive after LENGTH without TLAST are an
  overflow error (§5.4).

### 5.2 Registers (AXI4-Lite slave, base 0x8007_0000)

MM2S at offset 0x00, S2MM at 0x40; same layout:

| Offset | Name | Access | Fields |
| --- | --- | --- | --- |
| +0x00 | CONTROL | RW | 0 START (write 1: start, self-clearing), 1 ABORT (write 1), 2 IRQ_EN, 3 QUEUE_NEXT (start NEXT_* when the current transfer completes), 7:4 BURST_LOG2 (0–8: 1–256 beats), 9:8 MAX_OUTSTANDING − 1 (MM2S only, 1–4) |
| +0x04 | STATUS | R / W1C | 0 BUSY (RO), 1 DONE (W1C), 2 ERROR (W1C), 3 NEXT_PENDING (RO), 5:4 error response (RO: 2 SLVERR, 3 DECERR), 6 ABORTED (W1C), 7 OVERFLOW (S2MM, W1C), 8 BAD_CONFIG (W1C; v2.0 change: misaligned ADDR, or LENGTH 0 or > 65535) |
| +0x08 | ADDR | RW | byte address, must be 4-byte aligned |
| +0x0C | LENGTH | RW | 1–65535 beats (32-bit words) |
| +0x10 | NEXT_ADDR | RW | queued transfer (double buffering, §5.5) |
| +0x14 | NEXT_LENGTH | RW | |
| +0x18 | ACTUAL_LENGTH | RO | S2MM: beats written by the last transfer |
| +0x1C | ERR_ADDR | RO | address of the first failing beat |
| +0x20 | BUSY_CYCLES | RO | clk_cpu cycles with BUSY = 1 since reset (performance counter) |
| +0x24 | COMPLETED | RO | v2.0 addition: transfers completed (DONE events) since reset. With back-to-back queued transfers two can complete before firmware reads the single DONE bit; streaming firmware counts frames with this register |

Shared: 0x80 MODE (bit 0: 0 = PIO, 1 = DMA, the stream routers, §5.6; bit 1
MODE_ERR, W1C: a refused change), 0x84 VERSION (0x0002_0000), 0x88 DROPPED
(v2.0 addition: S2MM beats dropped after overflows). Unknown offsets give SLVERR, as in every slave of this SoC. A
write to ADDR or LENGTH while BUSY is ignored and sets no flag. It is the
NEXT registers that are written while busy.

### 5.3 Burst engine rules

- A transfer is split into bursts of at most `2^BURST_LOG2` beats.
- **No burst crosses a 4 KB boundary** (an AXI4 rule; the RAM is only 16 KB,
  but the master must be correct for any slave). The burst is shortened at the
  boundary. The protocol checker asserts this on every burst.
- MM2S keeps up to MAX_OUTSTANDING read bursts in flight. v2.0 change: one ID
  per channel (MM2S 0, S2MM 1) instead of rotating IDs. AXI orders responses of
  one ID, so the DMA needs no reorder buffer, whatever the slave does. S2MM issues writes in order with one outstanding burst. With one RAM
  port that is all the bandwidth there is, and the README states it.
- AW is issued only when the whole burst's data is guaranteed: S2MM buffers
  one burst (`2^BURST_LOG2` words, ≤ 256 × 32 bits, one RAMB18) before
  issuing AW. So a started burst always completes, even if the stream stalls.
  *Alternative:* issue AW first and stream W as beats arrive. That is lower
  latency, but a stalled stream would hold the write channel (and the RAM
  port) mid-burst, and AXI4 forbids abandoning a started burst.

### 5.4 Errors and abort

- SLVERR or DECERR on any beat: the channel stops at the end of that burst
  (AXI4 requires the burst to finish), latches ERR_ADDR, sets ERROR and the
  response code, and raises the error interrupt.
- A misaligned ADDR: the transfer does not start, and MISALIGNED and ERROR are set.
- S2MM overflow (LENGTH beats without TLAST): the transfer completes, and OVERFLOW
  and ERROR are set. Further beats are dropped and counted, never written past the buffer.
- ABORT takes effect at the next burst boundary, never mid-burst. ABORTED is set and
  the queued transfer is discarded. MM2S puts TLAST on the last outstanding burst.
  v2.0 detail: TLAST never changes under a beat already presented, so an abort that
  arrives after the last outstanding beat is on the stream leaves the frame open.
  Firmware that aborts MM2S must also reset the consumer.

### 5.5 Double buffering instead of descriptor chains

Scatter-gather descriptors in memory are out of scope (plan §7). Instead each
channel has a NEXT_ADDR / NEXT_LENGTH pair and QUEUE_NEXT. Firmware queues
frame k + 1 while frame k runs. Two register writes per frame give
back-to-back frames with no gap for software. *Cost:* two 32-bit registers
and a 1-bit pending flag per channel, against a descriptor fetch engine, a
descriptor format and its tests.

### 5.6 Stream routing

`axis_route_tx` / `axis_route_rx` connect the FFT's streams either to the PIO
ports (v1.0, `axil2axis_tx` / `axis2axil_rx`) or to the DMA channels. MODE
changes only when both paths are idle: a switch with data in flight is
refused, sets a STATUS error, and is caught by an assertion. **PIO is the reset
mode**, so every v1.0 firmware test runs unchanged on v2.0.

## 6. Deadlock argument

v1.0 rule: the RX FIFO must hold a whole frame (depth ≥ N), because the
firmware pushes all N samples before it pops one. In DMA mode:

1. **MM2S and S2MM are independent agents.** S2MM drains RX while MM2S fills
   TX, so RX never has to hold a frame. A test with RX depth 16 and N = 1024
   must pass in DMA mode. The same configuration must still end in a watchdog
   SLVERR in PIO mode. This pair of runs is the evidence.
2. **The one remaining rule: arm S2MM before MM2S.** If MM2S runs first and RX
   is small, the FFT's output can fill RX before S2MM exists to drain it. The
   FFT then back-pressures its input, MM2S stalls, and the frame waits, but
   no data is lost. Once S2MM is armed it drains RX and the frame completes. So the wrong
   order is slow, not fatal. The negative test checks "stalls, loses
   nothing, recovers".
3. **The CPU never waits on a bus access to a DMA buffer.** The DMA uses its
   own RAM port, and the CPU's AXI4-Lite accesses to DMA registers are
   local (8 cycles), so the v1.0 watchdog argument for the AXI4-Lite side is
   unchanged.

## 7. Interrupts: `axil_intc` (0x8005_0000)

A small level-sensitive controller instead of a full PLIC (one hart, three
sources):

| Offset | Name | Access | Content |
| --- | --- | --- | --- |
| 0x00 | PENDING | RO | RAW & ENABLE |
| 0x04 | ENABLE | RW | per-source enable |
| 0x08 | CLAIM | R / W | read: lowest pending source number (1-based), 0 if none; write that number: complete |
| 0x0C | RAW | RO | the source lines |

Sources: 1 = MM2S done, 2 = S2MM done, 3 = DMA error (either channel). The
output, `|PENDING`, drives the core's `irq_external`. Sources are levels that
stay high until the handler clears the DMA STATUS bit (W1C). Claim/complete
therefore needs no gateway: it gives the handler a priority order and a
single register to dispatch on.

The FFT's sticky error lives in clk_dsp and is **not** a source. That would
add a clock crossing. The handler reads FFT STATUS through `axil_cdc` when a
frame's result is suspect.

## 8. Performance model (Phase 1 prediction)

`scripts/dma_model.py` → `results/bench/dma_model.md`, built from v1.0
measurements only. N = 256, dsp_faster: setup 48 + input 256 + FFT pipeline
131.5 + output 256 + crossings 4.5 + completion 24 = **720 clk_cpu cycles**,
against 7,318 for PIO: **10.2×** predicted, 54 % of the 18.9× bound.

What the model says before measuring:

- **The stream rate is the limit, not the bus.** At one 32-bit beat per clk_cpu
  cycle, input and output each take N cycles. That is 71 % of the predicted frame. Bursts
  longer than about 16 beats should change little (Phase 8's burst sweep tests
  this).
- **When clk_dsp is slower** (near_equal, cpu_faster, dsp_10x_slower) the FFT
  itself is the limit, and the DMA reaches 91–98 % of the bound.
- **Streaming** (double-buffered frames) shares one RAM port between MM2S of
  frame k + 1 and S2MM of frame k, so a frame needs ≥ 2N port cycles: at most
  244,000 frames/s at N = 256 and 125 MHz, against 17,016 with PIO.
- If the measurement confirms that the stream rate binds, the costed next step
  is **64-bit beats** (two samples per clk_cpu cycle), which halves input and
  output time.

## 9. Verification plan (summary; plan §4 is the full list)

- `axi4_protocol_sva.sv` (Phase 2): extends Project 2's AXI4-Lite checker
  to AXI4. It checks burst length against WLAST/RLAST, the 4 KB rule, stable
  payloads under back-pressure, and ID ordering, with its own pass and
  fail tests before it checks anything else.
- Unit: `axi4_ram_port` against a memory model (random bursts and strobes,
  interleaved directions, back-pressure); `axi4_dma` against a random-latency
  AXI4 slave and random stream ends (every word moved exactly once, in order;
  TLAST; ACTUAL_LENGTH; abort at a boundary; an error at a random beat;
  queueing); snoop sequences with snoop on (no stale read) and off (stale read
  detected); `axil_intc` claim order.
- System: every firmware mode (PIO, DMA polling, DMA + interrupt + WFI,
  streaming, streaming with overlapped |X|² computation) × the 7 clock ratios ×
  N = 64/256/1024, bit-exact against the Project 2 reference; the deadlock pair;
  the negative tests.
- Faults and mutants: a DMA that drops WLAST, re-issues a burst, or has the snoop disabled,
  and an RX FIFO that drops a beat. Each must be flagged, with the detecting layer recorded.
- Non-regression: v1.0 unit and system regression in PIO mode with
  identical frame cycle counts.

## 10. Design decisions at a glance

| Decision | Chosen | Alternatives | Cost of the choice |
| --- | --- | --- | --- |
| DMA memory path | dedicated BRAM port A | share the D-cache port; separate buffer RAM | an AXI4 slave adapter; the collision rule (§4.4) |
| Coherency | per-beat snoop invalidation | software fence; uncached buffers | one tag read port + comparator |
| Bus protocol | AXI4 point-to-point | AXI4-Lite (no bursts); a crossbar | none needed now; a crossbar becomes worth it with a second master (Project 6) |
| Chaining | double-buffered NEXT registers | scatter-gather descriptors | 2 registers per channel; no arbitrary chains |
| Write bursts | AW after the burst's data is buffered | AW first | one RAMB18 per S2MM channel; a burst of latency |
| Interrupt controller | 4-register level-sensitive intc | full PLIC | no priorities or thresholds beyond "lowest source first" |
| Error policy | stop at the burst end, latch ERR_ADDR | skip and continue | firmware restarts the transfer |
| Mode switch | idle-only, refused otherwise | allow any time | one status flag and an assertion |
