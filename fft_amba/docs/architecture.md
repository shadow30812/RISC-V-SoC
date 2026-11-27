# Architecture

Streaming, single-clock, radix-2 single-path delay-feedback (R2SDF) FFT with an
AXI4-Stream datapath and an AXI4-Lite control slave. Measured numbers live in
[results.md](results.md); this document explains the design and why it is built
this way.

```text
            +-------------------------------- fft_top (clk) ---------------------------------+
 s_axis --> | axis_register --> fft_framer --> fft_core --> core FIFO --> reorder_buffer -->   |
 {im,re}    | (+SCALE, CONFIG     (count,       stage 0 ..    (4 entries,    (bitrev ->        |
            |  per beat)          TLAST, pad)   stage L-1     credit)        natural)          |
            |                        |          (SDF, adv)                       |              |
            |                        v                                           v              |
            |                 per-frame FIFO ----(OUT_SHIFT)----> axis_register -> output_scaler|
            |                                                         (slice)    (2 stages)    |
            |                                                                       |           |
 m_axis <-- | <------------------------------------------------- axis_register <----+           |
            |                                                                                    |
 s_axil <-> | axi_lite_slave <-> fft_control (registers, sticky status, soft reset)              |
            +------------------------------------------------------------------------------------+
```

## 1. Mathematics and its mapping onto the datapath

N-point DFT, N = 2^L:

```latex
X[k] = \sum_{n=0}^{N-1} x[n]\,W_N^{nk}, \qquad W_N = e^{-j2\pi/N}
```

**Radix-2 decimation in frequency.** Split the input into halves
a[n] = x[n], b[n] = x[n + N/2], n < N/2:

```latex
X[2r]   = \sum_{n<N/2} (a[n] + b[n])\,W_{N/2}^{nr}, \qquad
X[2r+1] = \sum_{n<N/2} \big((a[n] - b[n])\,W_N^{n}\big)\,W_{N/2}^{nr}
```

so one N-point DFT is a column of N/2 butterflies

```latex
A' = A + B, \qquad B' = (A - B)\,W_N^{n}
```

followed by two independent N/2-point DFTs (even and odd bins). Applying the
split recursively gives L stages. Stage s works on blocks of 2D = N/2^s
consecutive samples (span 2D), pairs elements n and n + D of a block and uses
twiddle W_(2D)^n = W_N^(n·2^s). After L stages the result sits in bit-reversed
order: position i holds X[bitrev_L(i)].

Complex multiplication (a + jb)(c + jd) = (ac − bd) + j(ad + bc) is done with
four real multiplies (`complex_mult.sv`, three registers, maps onto DSP48E1:
28 DSP slices at N = 256 = 7 stages × 4, the last stage needs no multiplier).
The 3-multiplier form would save one multiplier per stage but widens the
pre-adder operand; at these widths every product already fits one DSP48E1
(25 × 18), so it was not adopted.

## 2. One SDF stage (`fft_stage.sv`)

Each stage owns a delay memory of D words. For each block it

1. **first half** (block position `in_pos < D`): writes incoming samples to
   address `in_pos` — the memory holds the a-operands;
2. **second half** (`in_pos ≥ D`): reads `a = mem[in_pos − D]`, takes the incoming
   `b`, emits `a + b` immediately and writes `a − b` back to the same address;
3. during the first half of the **next** block it emits the D stored differences,
   multiplied by `W_(2D)^n`.

The output stream of a stage is therefore, block after block, D sums followed
by D twiddled differences — exactly the DIF order. Twiddle index 0 bypasses the
multiplier (W = 1 is exact, while +1.0 is not representable in Q1.(TW−1)).

### Valid-token control and self-draining (the key design decision)

The whole core advances one "slot" per cycle while `adv = 1`. A slot either
carries a sample (`in_valid = 1`) or is a bubble. Each stage keeps two
counters:

* `in_pos` — position in the current block, advanced **only by valid samples**,
  so bubbles never misalign a block;
* `out_pos` — number of stored differences already emitted (D = none pending).

In the first half, every slot emits the next pending difference whether or not
it also carries a sample. Hence:

* an isolated frame followed by bubbles **drains completely** (single-frame
  drain needs no special logic and no "flush frame");
* a new frame may begin at any time, even while the previous one is still
  draining — no padding, no throughput penalty for gaps at frame boundaries;
* invariants (checked by `tb/assertions/fft_design_sva.sv`):
  first half and pending ⇒ `out_pos ≥ in_pos` (a sample is never written over an
  unread difference); second half ⇒ `out_pos = D` (nothing pending).

The first-considered alternative — a global stall plus bubble injection aligned
to frame boundaries — needs either N bubbles per drain or a "pipeline empty"
re-alignment, and it delays the next frame by up to N cycles when input pauses
at a frame boundary. The per-stage token scheme costs one extra counter per
stage and removes all of that.

### SDF memory schedule (why no read-during-write behaviour is assumed)

For D ≥ 2 the delay memory is a synchronous-read simple dual-port RAM
(`sdp_ram.sv`). The data a slot needs must already be in the RAM output
register, so the read address is computed from the **next** state and the RAM
reads every cycle (during a stall the next state equals the current one, so the
same address is re-read). Read address of a slot: the next pending difference
(`out_pos`) in the first half, the matching a-operand (`in_pos − D`) in the
second half.

*No collision with an immediate write (D ≥ 2).* At the edge where a slot writes
address w, the prefetch reads the address of the following slot:

| Situation at the write | write addr | next read addr |
| --- | --- | --- |
| first half, pending | in_pos | out_pos + 1 > in_pos (or, when pending ends, in_pos + 1) |
| first half, none pending | in_pos | in_pos + 1 (mod D; second half starts at 0) |
| second half | in_pos − D | in_pos − D + 1, or 0 at block end where w = D − 1 |

All differ from w whenever D ≥ 2; D = 1 uses a plain register.

*Delayed write for block RAM (D ≥ 128).* Kintex-7 block RAM without its optional
output register has ~1.8 ns clock-to-out; read → subtract → write in one cycle
was the critical path. Large stages therefore register the write (address, data,
enable) and commit it one edge later. The prefetch issued at that later edge
targets the address of the slot after next, which is at least two positions away
from the delayed write (same table, one more step), so the two differ for D ≥ 4.
Stages with D < 128 use distributed RAM (fast clock-to-out) with an immediate
write. Both variants are exercised by `tb_fft_stage` (D = 1 … 512) and by every
core and top-level run.

### Pipeline after the memory

`complex_mult` (operand, product and sum registers) plus one rounding/output
register: four slots. The rounding uses the selected policy once on the full
product (`fxp_round`), then `fxp_narrow` drops MSBs that are provably sign
copies; its overflow flag is asserted never to fire.

**Measured stage latency** (`tb_fft_stage`, asserted): the first output of an
isolated block is valid D + 3 enabled edges after the edge that consumed its
first sample.

## 3. The core (`fft_core.sv`)

`generate` instantiates L stages; stage s gets STAGE_INDEX = s, its own input
width and scale flag (section 4 of [fixed_point.md](fixed_point.md)). Inter-stage
buses are sized for the widest stage and sign-extended.

**Core latency** (asserted in `tb_fft_core`): an isolated frame's first output
is valid **N − 2 + 4·L** enabled edges after its first sample: Σ(D_s + 3) over the
stages plus one hand-over edge between consecutive stages, Σ D_s = N − 1.

## 4. Flow control and backpressure

`adv` reaches every stage register, memory write enable and prefetch address —
thousands of loads — so it is a flip-flop, not a function of downstream ready.
A 4-entry FIFO behind the core absorbs the one-cycle lag:

```text
adv(t+1) = (count(t+1) <= CF_DEPTH - 2)   computed at edge t from count + push - pop
```

If adv(t) = 1 then count(t) ≤ 2, so the token pushed at t always fits. (A
threshold of CF_DEPTH − 1 would also be safe — the mutation test found it to be
an equivalent mutant — so the FIFO has one entry of slack.) With the consumer
ready, the FIFO drains one entry per cycle and adv stays high: the core never
throttles a continuous stream.

Downstream of the FIFO, every block is an elastic valid/ready stage: reorder
buffer → register slice → two-stage scaler → output register slice. A stall on
`m_axis_tready` fills these and the FIFO, adv drops, the framer stops accepting,
and the input register slice deasserts `s_axis_tready`. No sample is dropped or
duplicated (scoreboard + `fft_top_sva` + AXIS checker on both ports).
`s_axis_tready` never depends on `s_axis_tvalid`.

Both stream ports have a two-entry register slice (`axis_register.sv`), so all
port outputs are flops and the module has no input-to-output combinational path.

## 5. Output ordering (`reorder_buffer.sv`, NATURAL_ORDER = 1)

One N-word memory, in place. Frame f is written with an address map a_f and read
in natural order with r_f(m) = a_f(bitrev(m)); the next frame is written into the
slots in the order they are freed, a_(f+1)(n) = r_f(n). Because bit reversal is an
involution, a_f alternates between identity and bitrev — one bit of state.

Handshake rules make the RAM collision mode irrelevant (no address is read and
written on the same edge):

* writer and reader on the same frame (`ahead = 0`): writes are free; read step m
  waits until arrival bitrev(m) has been written;
* writer one frame ahead (`ahead = 1`): reads are free; write step n waits until
  read step n has happened.

Cost: N × 2·W_INT bits of memory and about N cycles of latency, against
2N words for a ping-pong buffer. In steady state the reader runs a few steps ahead
of the writer and neither side stalls (`tb_reorder_buffer` asserts zero stalls in
continuous flow). The bit-reversed option (NATURAL_ORDER = 0) removes the buffer;
its cost difference is in [results.md](results.md).

## 6. Output scaler (`output_scaler.sv`)

`y = sat_16(round(x / 2^s))`, s from the frame's settings. Implemented as a left
alignment z = x << (S_MAX − s) — an (S_MAX + 1)-input multiplexer per component —
then a single rounding by S_MAX and saturation. For every rounding policy this
equals rounding x by s (the shifted-in bits are zero; the kept LSB is bit s of x).
Two register stages: shift + round, then saturate + statistics. PEAK_EXP is the
bit length of the OR of x ^ sign over the frame; SAT_COUNT counts saturated
components.

## 7. Frame control (`fft_framer.sv`) and per-frame settings

Frames are formed by count; TLAST is checked against the count (table in
[interface.md](interface.md)). A premature TLAST is completed with zero samples so
every frame produces N outputs — a consumer waiting for N results can never
deadlock on a short frame. SCALE.OUT_SHIFT and CONFIG.TLAST_IGNORE are sampled
with each beat at its `s_axis` handshake and travel through the input register
slice; the framer pushes the first beat's OUT_SHIFT into an 8-entry per-frame FIFO
that the scaler pops at the frame's last sample. This gives a port-level
definition: *a frame uses the settings in effect at the handshake of its first
beat* (a mutation that latched later is caught by the regression).

## 8. Control path

`axi_lite_slave.sv` accepts AW and W independently into holding registers,
issues one request to the register bank when both are present, and answers
B/R from flops; the bank (`fft_control.sv`) may insert wait states and
acknowledges each request exactly once. Sticky status bits are write-1-to-clear
with set-wins-over-clear.

## 9. Reset and clocking

One clock. `rst_n` is synchronous active-low (DSP48 and block-RAM registers only
support synchronous reset; the SoC supplies a synchronised reset). Only control
state is reset; datapath registers and memories are not (their contents are
qualified by valid bits). CONTROL.SOFT_RESET pulses `clr` for one cycle: the same
state is cleared, except a beat already presented on `m_axis` (AXI4-Stream
forbids withdrawing TVALID).

## 10. Timing closure history (design changes made for Fmax)

Each change below was driven by a Vivado critical-path report, verified by the
unit, smoke and full regressions afterwards, and kept only if the path moved.
The intermediate reports were overwritten by later runs, so only the final
numbers are quoted (results.md):

1. reorder RAM → shift → round → saturation → statistics adder in one cycle:
   register slice after the reorder buffer and a two-stage scaler;
2. stage RAM read → butterfly → RAM write: distributed RAM for D < 128, delayed
   write for block-RAM stages;
3. combinational `adv` with high fanout: registered `adv` with the credit FIFO.

The remaining limiter at N ≥ 256 is block-RAM clock-to-out into the stage-0/1
butterfly; enabling the BRAM output register would need a two-slot-ahead
prefetch, left as future work.

## 11. File map

| File | Role |
| --- | --- |
| `fft_top.sv` | structural top, flow control, per-frame FIFO, status |
| `fft_core.sv`, `fft_stage.sv` | SDF core and stage |
| `complex_add.sv`, `complex_mult.sv` | butterfly adder, pipelined complex multiplier |
| `twiddle_rom.sv`, `fft_twiddle_pkg.sv` | registered ROM; generated coefficient package |
| `sdp_ram.sv` | simple dual-port RAM template (block / distributed) |
| `reorder_buffer.sv` | bitrev → natural order, one N-word buffer |
| `output_scaler.sv` | run-time shift, round, saturate, statistics |
| `fft_framer.sv` | frame count, TLAST checks, zero padding |
| `axis_register.sv`, `sync_fifo.sv` | register slice, small FIFO |
| `axi_lite_slave.sv`, `fft_control.sv` | AXI4-Lite front end, register bank |
| `fixed_point_utils.sv` | rounding / saturation / narrowing primitives |
| `axis_if.sv` | AXI4-Stream interface bundle (testbench) |
