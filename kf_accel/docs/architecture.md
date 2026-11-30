# kf_accel microarchitecture (Phase 2 specification)

Status: **specification, written before the RTL of Phases 4–5**; the RTL is built (v1.0), and §0 and the as-built notes record what was implemented. It turns
`docs/design.md` §4 into what the RTL will implement: the data representation, the lane
datapath, the scratchpad layout, the order of operations inside a GEMM, the register map and
the stream format. The microcode format and the programs are in `docs/microcode.md`.

Three parameters come from the numerics study (Phase 1, `docs/numerics.md`): the word length
**W**, the **scaling** (static Q formats or per-matrix block floating point), and the **update
form**. The fourth, **LANES**, comes from the study's cost table and the DSP budget. This document
is written for every value of them. Where a choice changes the hardware, both variants are
specified, and §0 records which one was built.

The arithmetic primitives of Phase 3 are done and verified: `rtl/kf_arith.sv` (`kf_blen`,
`kf_writeback`, `kf_recip`), bit-exact with `python/kf_fixed.py` at W = 16/18/25/32, and the
rounding and saturation block proved by SymbiYosys (`formal/`). Everything below is built
around them.

## 0. Parameters of the built engine

Filled in from the numerics study (`docs/numerics.md`). No configuration met the study's
pre-registered rule, and neither did float64 (findings N11), so these are the rule's "closest
configuration". W and LANES stay RTL parameters, and Phase 6 also builds W = 22 and LANES = 8.

| Parameter | Value | Source |
| --- | --- | --- |
| W (mantissa bits) | **18** | numerics.md §5: ΔRMSE ≤ 0.038 %, 0 divergences, NEES within 9 / 9,900 steps of float64; one DSP48E1 per MAC. W = 22 is the runner-up (exact NEES; one DSP per MAC plus +17 % LUTs, findings N19), built and verified as an option |
| scaling | **BFP** (per-matrix block floating point) | numerics.md §4.1: static formats diverge up to W = 20 on the small-noise system |
| update form | **standard**, P ← P − k (P hᵀ)ᵀ | numerics.md §4.5: Joseph is no more accurate, has more rounding and needs 12 operations per measurement instead of 8 |
| symmetry | upper triangle, reflected reads (§4.4) | numerics.md §4.4: as accurate as symmetrizing, at no cost; "none" diverges in the standard form (N1) |
| rounding | half-even (with the divider's sticky bit) | numerics.md §4.3: truncation costs 11 % RMSE |
| LANES | **4** | numerics.md §6; as built (N14, N18): 325 cycles per cart-pole step (514 at 1 lane, 325 at 8) |
| W_ACC | 2W + 4 = **40** | design.md §3.1 (n ≤ 8 products plus a W + 3-bit aligned addend) |
| G (reciprocal guard bits) | 2; a reciprocal takes W + G + 2 = 22 cycles | Phase 3, N9 |
| n, m, p | ≤ 8, ≤ 4, ≤ 2 | design.md §1 |
| scratchpad | 4 banks × 256 words × 18 bits × 3 read copies | 170 words per bank for the largest program (Joseph, n = 8, m = 4, `uasm.py`), rounded up to a power of two |

Where this document describes both scaling modes, the RTL builds BFP. Static scaling remains in the model for the study only.

## 1. Data representation

Every operand is a **matrix** (vectors and scalars are matrices with one column or one
element). A matrix has:

- r × c **mantissas**, W-bit two's complement, in the scratchpad (§4);
- one **exponent** e (8-bit signed, −128…127): element value = mantissa · 2^e. Exponents live in a
  32-entry register file, one per matrix;
- a **descriptor** (microcode.md §2): rows, columns, base address, and flags (upper-stored
  symmetric, check the diagonal, static input format).

The two scaling modes differ only in who writes the exponent:

| | static | block floating point (BFP) |
| --- | --- | --- |
| exponent of a result | fixed per matrix, loaded by the host with the program | set by every writeback: the largest computed element uses all W − 1 magnitude bits |
| writeback shift | e_dst − e_c, known when the operation starts | from the leading-bit detector over all results, known after the last one |
| extra hardware | none | a staging buffer for one result matrix's accumulators, and a second pass to write it back |

Inputs (u, zᵢ) are in a static format in both modes. A sensor word has one format, so their
descriptors carry the static flag, and the input op never changes their exponent.

## 2. Block diagram

```text
 s_axil ──> kf_regs (axi_lite_slave) ── CONTROL/STATUS/counters, descriptor table, exponent
   │                                     registers, microcode RAM, matrix window (host port)
   v
 kf_seq: PC, microcode decode, op FSM, scalar exponent ALU (e_c, s1, d, writeback shift),
   │     loop counters (i0, c, k), lane masks, hazard-free serial issue
   │
   ├── addresses ──> kf_scratch: LANES banks × 3 read ports (operand, broadcast, addend)
   │                 + 1 write port; skewed layout (§4); read and write rotators
   │                       │ operand[l]      │ broadcast        │ addend[l]
   │                       v                 v                  v
   ├── control ───> LANES × kf_lane: DSP48 MAC (W × W → W_ACC) ─> combine (align addend) ─┐
   │                                                                                       v
   │                 [BFP] staging buffer (per lane) + running max of kf_blen ─> kf_writeback
   │                                                                                       │
   ├── kf_recip (restoring divider, W + 4 cycles) ── q, sticky ──> lane 0's writeback ─────┤
   │                                                                                       v
   │                                         scratchpad write port (rotated), SAT count, divergence
 s_axis (u, z) ──> IN op ──> scratchpad      OUT op ──> writeback in OUT_EXP format ──> m_axis (x̂)
```

All of it runs in one clock. In the SoC that is clk_cpu (design.md §4.2, argued with
measurements in Phase 8).

## 3. The lane datapath

### 3.1 Multiply-accumulate

Each lane computes one output element at a time: acc = Σₖ a[k] · b[k] over the inner dimension K
(≤ 8). One product per cycle, accumulated at full precision in W_ACC bits.

| W | multiplier | DSP48E1 per lane | accumulator |
| --- | --- | --- | --- |
| ≤ 18 | W × W fits 25 × 18 | 1 | the DSP's 48-bit P register (W_ACC ≤ 40) |
| 19–25 | needs 25 × 25 | 2 (two 25 × 18 partial products) | 48-bit P register (W_ACC ≤ 54 needs the second DSP's cascade) |
| 26–32 | 32 × 32 | 4 | 68 bits: DSP cascade plus fabric |

The cost table of the study uses this column (`dsp_per_mac` in `numerics_study.py`). The
DSP's own pipeline registers (A/B, M, P) are used, so a dot product issues one product per
cycle and its result appears 3 cycles after the last product.

### 3.2 Combine: aligning the addend

A GEMM may add a matrix D: dst = D ± op(A) op(B). The products have exponent e_a + e_b, and D has
e_D. The model (`kf_fixed.py` `_gemm`) aligns them to a common exponent

    e_c = max(e_a + e_b,  e_D − (W + 3))

and computes, per element,

    acc' = shift_round(Σ products, e_c − (e_a + e_b))      (right shift, ≥ 0, rounded)
         + align(D, e_D − e_c)                             (left shift ≤ W + 3, exact; or a rounded right shift)

The sequencer computes e_c and the two shift amounts once per operation (scalar
arithmetic on exponent registers). Each lane has a **combine stage** after the DSP: one
right shift with rounding (the products), one bidirectional aligner (the addend), and an adder.
In most operations both shifts are 0 or the addend is absent. The stage is still one fixed
pipeline step for every element, so the timing never depends on data. W + 3 bounds the left
shift, so acc' fits W_ACC bits (design.md §3.1).

### 3.3 Writeback

`kf_writeback` (Phase 3, verified) turns acc' into a W-bit mantissa: shift right with half-even
rounding (and the divider's sticky bit) or left exactly, then saturate and flag.

- **Static:** shift = e_dst − e_c, from the operation's exponents. Results go from the combine
  stage through the writeback unit straight into the scratchpad, one per lane per cycle.
- **BFP:** the exponent depends on the largest result, so no result can be written before the
  last one is known. Each lane writes its acc' into a **staging buffer** (W_ACC bits ×
  ⌈n² / LANES⌉ entries per lane) while `kf_blen` feeds a running maximum. For an upper-stored result,
  only computed elements (i ≤ j) count, as in the model. After the last element:

      shift = bmax − (W − 1)         (0 if every element is 0)
      e_new = e_c + shift, clamped to −128…127; above 127 sets the divergence flag

  A second pass reads the staging buffer (LANES elements per cycle), writes back and stores
  e_new. The cost model counts this pass: ⌈r·c / LANES⌉ cycles per operation.

Every saturated element increments SAT_COUNT (computed elements only), and writing a
descriptor marked *check diagonal* flags divergence if a diagonal element is negative.
SAT_COUNT is a diagnostic, not a divergence signal: a rounding carry at the top of the range
also saturates, by 1 LSB (findings N13).

### 3.4 Reciprocal

`kf_recip` (Phase 3) computes q = ⌊2^(2W−2+G) / (s · 2^c)⌋ with G = 2 guard bits, a sticky bit, and
the normalisation shift c, in W + G + 2 cycles. s ≤ 0 sets `bad`. The sequencer forms the
quotient's exponent e_q = c − e_s − (2W − 2 + G) and sends q through lane 0's writeback with
the sticky bit. If `bad`, it writes the largest mantissa and flags divergence, exactly as the model does.

*Why not the RV32I divider:* finding N5. A 32-bit dividend gives only a 15-bit quotient at
W = 18.

## 4. The scratchpad

### 4.1 What the lanes need every cycle

Lane l computes output row i_l = i₀ + l of the current row block, i₀ a multiple of LANES. In
one cycle of a GEMM with inner index k and output column c:

| Read | Element | Who |
| --- | --- | --- |
| operand | op(A)[i_l][k] | every lane, a different row |
| broadcast | op(B)[k][c] | one element, sent to all lanes |
| addend | D[i_l][c] | every lane, once per output element |

and up to LANES writes dst[i_l][c] per cycle (with K = 1, every cycle).

**Every program of the study uses a transpose only on B** (`kf_program.py`: AP·Aᵀ, P·hᵢᵀ,
k·phᵀ, T·Lᵀ, kr·kᵀ). A transposed broadcast element is still one element, so it costs nothing.
`ta` is reserved in the microcode and rejected as BAD_PROGRAM in v1.0.

### 4.2 The skewed layout

LANES banks. Element (i, k) of a matrix with base address `base` and C columns lives at

    bank(i, k) = (i + k) mod LANES
    addr(i, k) = base + ⌊i / LANES⌋ · C + k

*Unique:* two elements in the same bank at the same address have equal ⌊i / LANES⌋ and
equal k (because 0 ≤ k < C), so i ≡ i' (mod LANES) within one block of LANES rows, i.e. i = i'.
*Compact:* a matrix takes ⌈r / LANES⌉ · C words in every bank.

*Conflict-free:*

- **Operand reads** (i₀ + l, k), l = 0…LANES−1, fall in banks (i₀ + l + k) mod LANES. These are
  all different, and the set is a rotation by k mod LANES (i₀ ≡ 0).
- **Addend reads and result writes** (i₀ + l, c) fall in banks (l + c) mod LANES: a rotation by c.
- **The broadcast** reads one element from bank (k + c) mod LANES through its own port.

Each bank therefore has three read ports (operand, broadcast, addend) and one write port. The
lanes reach them through two rotators of log₂ LANES stages, one for reads and one for writes.
The broadcast uses a LANES : 1 multiplexer.

### 4.3 Why skewed and not plain row-interleaved

With bank = i mod LANES (rows interleaved, the first idea in design.md §4.2), operand reads
and writes are conflict-free too. But a symmetric P is the reason for the skew:

### 4.4 Symmetric P: upper storage with reflected reads

The "upper" option computes only the elements i ≤ j of P. Then P[j][i] has to come from somewhere:

| Option | Cost |
| --- | --- |
| write each result twice, also at (j, i) (the model's "mirror") | with row interleaving every mirror write of output column c goes to the same bank, c mod LANES: up to LANES − 1 extra cycles per column. With K = 1 (the outer product P − k phᵀ) that doubles the operation |
| a separate MIRROR pass after each P update | n(n−1)/2 single writes: 28 cycles at n = 8, per P update (1 + m per step) |
| **store only i ≤ j, and read (i, k) with i > k as (k, i)** | with the skewed layout, nothing extra |

The skew makes the third option free because bank(i, k) = (i + k) mod LANES is
symmetric in i and k. A reflected operand read (k, i_l) is in the same bank as (i_l, k) would be,
so the lanes still hit LANES different banks. Only the address differs, and each bank computes its
own address from the row it is serving. Writes of an upper-stored result happen only for i ≤ j,
so they are never reflected. The lower triangle of an upper-stored matrix is never written and
never read, and its words are left unused. The host's matrix window reflects reads the same way,
so firmware reads P as a full matrix.

The model mirrors the upper triangle into the lower one after every write. Reading (k, i) for
i > k returns exactly the value the model's mirror holds, so the two are bit-identical.

### 4.5 Size

Words per bank for the largest program (Joseph form, n = 8, m = 4, p = 2): the n × n matrices A,
Q, I, P, AP, L, T take 7 · ⌈8 / LANES⌉ · 8 words. The vectors, the hᵢ rows and the scalars take
the rest:

| LANES | words per bank | memory |
| ---: | ---: | --- |
| 1 | 610 | 1,024 deep: block RAM |
| 2 | 320 | 512 deep |
| 4 | 170 | 256 deep: LUT RAM (RAM256X1S) |
| 8 | 100 | 128 deep: LUT RAM |

The RTL infers the memory (registered read). The tool picks LUT RAM or block RAM, and Phase 6
reports which. Three read ports cost three copies of each bank, each written in parallel.

## 5. Inside one GEMM

```text
for i0 in 0, LANES, 2·LANES, ... < r:                 row block (lanes with i0 + l ≥ r are masked)
    for c in (upper ? i0 : 0) ... cols − 1:           output column (lanes with i0 + l > c are masked if upper)
        for k in 0 ... K − 1:                         one product per lane per cycle
            lane l: acc_l += op(A)[i0 + l][k] · op(B)[k][c]
        lane l: combine with D[i0 + l][c] → static: writeback and write / BFP: stage
[BFP] second pass: writeback every staged element, write; store e_new
```

Cycles: ⌈r / LANES⌉ · c · K products (upper: Σ over blocks of (cols − i₀) · K), plus the
pipeline fill. The fill is read, rotate, DSP, combine and writeback, about 4–6 cycles once per
operation, because consecutive columns stream without gaps. In BFP the second pass adds
⌈r · c / LANES⌉. This is the cost model of `kf_program.cost`.

*As built (Phase 4, findings N14):* 1 fetch cycle per operation, then for a GEMM one cycle per
issued (row block, column, k), 7 drain cycles and one pass cycle per staged (row block, column).
`kf_program.cost_rtl` is this exactly (plus one cycle per pass and per output word since N18). The block
test checks CYCLES_LAST_STEP against it on every step with non-stalling streams. Cart-pole: 325 cycles
at 4 lanes, 2.6 µs at 125 MHz.

Operations run strictly one after another. An operation starts reading only after the previous
one's last write. That rules out read-after-write hazards between operations without any
scoreboard. In-place updates (x ← k·inn + x, P ← P − k phᵀ) read each element as an addend
before its own writeback, and no other read of dst occurs in the same operation (the assembler
checks this, microcode.md §4).

## 6. Interfaces

### 6.1 Registers (AXI4-Lite, 16 KB window; Project 2's `axi_lite_slave`, SLVERR on unknown offsets)

| Offset | Name | Access | Content |
| --- | --- | --- | --- |
| 0x0000 | CONTROL | RW | 0 STEP (write 1: run one step), 2 IRQ_EN, 3 BATCH (run a step whenever a full input set has arrived on s_axis) |
| 0x0004 | STATUS | R / W1C | 0 BUSY (RO), 1 DONE, 2 SAT (sticky), 3 DIVERGED (sticky), 4 BAD_PROGRAM, 5 BAD_INPUT (TLAST in the wrong place) |
| 0x0008 | CONFIG | RO | W, LANES, scaling, microcode depth, bank depth (synthesis parameters) |
| 0x000C | VERSION | RO | 0x0001_0000 |
| 0x0010 | STEP_COUNT | RO | steps completed since reset |
| 0x0014 | SAT_COUNT | R / W1C-all | saturated writebacks since cleared |
| 0x0018 | CYCLES_LAST_STEP | RO | from the step's start to its HALT |
| 0x001C | OUT_EXP | RW | exponent of the x̂ words on m_axis (§6.2) |
| 0x0020 | DIV_CAUSE | RO | 0 s ≤ 0, 1 negative diagonal, 2 exponent overflow; 15:8 the matrix id; 31:16 STEP_COUNT at the first event |
| 0x0100–0x017C | DESC[0..31] | RW | descriptors (microcode.md §2) |
| 0x0180–0x01FC | EXP[0..31] | RW | exponents, sign-extended reads |
| 0x0200–0x02FC | UCODE[0..63] | RW | microcode words |
| 0x2000–0x3FFC | MAT | RW | matrix window: offset 0x2000 + 4·(id·64 + i·8 + k), mantissa sign-extended; reads of an upper-stored matrix reflect |

Writes to DESC, UCODE and MAT while BUSY are ignored, as in the DMA (`rv_fft_soc/docs/dma_design.md` §5.2).

### 6.2 Streams

- **s_axis (inputs):** per step, p words of u then m words of z, each a W-bit mantissa
  sign-extended to 32 bits, in the static input formats. TLAST on the last word. An IN op waits for its
  word. TLAST must come with the final word of the IN marked *last* (microcode.md §3). TLAST earlier
  sets BAD_INPUT, and every later input element of the step is written as 0 without waiting, so the
  step still finishes. A missing TLAST on that final word also sets BAD_INPUT. The core does not
  drain words: the next step then sees an early TLAST and resynchronizes.
- **m_axis (output):** the OUT op sends the n elements of x̂ converted to exponent OUT_EXP
  by the writeback unit (half-even, saturating), sign-extended to 32 bits, TLAST on the last. A fixed output
  format is what the control firmware needs for u = −K x̂. The internal mantissas and exponents stay readable
  through the matrix window, and the block test compares those.
- **step_done:** a level output, DONE & IRQ_EN, for source 4 of `axil_intc` (Phase 8).

## 7. Divergence and failure handling

The engine never hangs and never stops mid-step on a numeric event. It completes the step,
sets the sticky flag, and records the first cause:

| Event | Detected at | Model equivalent |
| --- | --- | --- |
| s ≤ 0 in RECIP | `kf_recip` `bad` | `_recip` `bad` |
| a negative diagonal element of a *check diagonal* matrix (P) | writeback, i = j | `_writeback` for dst P |
| a BFP exponent above 127 | writeback | `_writeback` `over` |
| an illegal microcode word or descriptor | decode | – (BAD_PROGRAM, the step is not started) |

The diagonal check is weaker than the study's divergence test, which looks at P's eigenvalues. A P
with a positive diagonal and a slightly negative eigenvalue is not flagged. The study saw this at
W = 16 (findings N12), never at the built W = 18. An eigenvalue check would need a Cholesky
factorization per step, which costs more than the step itself.

## 8. Decisions in this phase

| Decision | Chosen | Alternatives | Why | Cost |
| --- | --- | --- | --- | --- |
| Scratchpad layout | skewed banks, bank = (i + k) mod LANES | row-interleaved banks; one wide memory | conflict-free for row, column and reflected access, so upper storage of P needs no mirror writes (§4.4) | two rotators and per-bank address generators |
| Symmetric P | upper triangle stored, reflected reads | mirror writes; a mirror pass | zero cycles (§4.4); the model's mirror is reproduced exactly | the lower triangle's words are wasted (≤ 28 at n = 8) |
| Read ports | 3 per bank (operand, broadcast, addend) | 1 port, with the addend fetched in a separate cycle per element | no stall at K = 1 (outer products) | 3 memory copies per bank |
| A-transpose | not supported in v1.0 | rotate-and-skew addressing for op(A) = Aᵀ | no program of the study needs it; for column access to A the skew would already allow it, so v2.x can add it | none now; BAD_PROGRAM if used |
| BFP result exponent | staging buffer + second pass | predict the exponent from the operands' exponents (no staging) | the model and the study define BFP as "largest element uses all bits"; a predicted exponent loses up to log₂(K) bits | ⌈r·c / LANES⌉ cycles per op, a W_ACC-wide buffer per lane |
| Operation issue | strictly serial | overlap an op's pass with the next op's products | no hazard logic to verify; the cost model already assumes it | the fill and the BFP pass are not hidden |
| Output format | x̂ converted to OUT_EXP on m_axis | raw mantissas plus exponent | firmware multiplies by K in fixed point and needs one format | one more writeback use per output element |
| Loop over measurements | unrolled by the assembler | a LOOP op with index-relative descriptor ids | 55 words for the largest program (Joseph, n = 8, m = 4) fits a 64-word microcode RAM | microcode words (microcode.md §5) |

## 9. As built in Phase 4 (`rtl/kf_core.sv`)

What the RTL settled that the specification above left open:

| Item | As built | Why |
| --- | --- | --- |
| Split between core and top | `kf_core` holds the scratchpad, lanes, sequencer, descriptor / exponent / microcode registers and the counters behind a simple host port (request, then acknowledge two cycles later). `kf_top` (Phase 5) adds the AXI4-Lite slave, CONTROL / STATUS / CONFIG / VERSION and BATCH mode | the block test drives the core directly, without bus protocol in the way |
| Program check | runs once at the first start after any write to DESC or UCODE (one word per cycle, up to HALT). A checked program is not scanned again | checking at every start would add up to 64 cycles to a 325-cycle step |
| Rejected start | BAD_PROGRAM and DONE are set, STEP_COUNT does not change | firmware waiting for DONE never hangs |
| IN *last* bit | bit 22 of the IN word marks the step's final input (microcode.md §3) | the core must know which word should carry TLAST without looking ahead |
| Matrix window while busy | writes ignored, reads return 0 | the window shares the scratchpad's addend port with the sequencer |
| Pipeline | scratchpad read, A/B, M, P, combine (shift), combine (add), staging: 7 cycles from issue to staging | one DSP48-shaped multiply-accumulate, and the combine split for timing |
| BFP pass | one (row block, column) per cycle in two stages (staging read into registers, then writeback and rotation), then the scratchpad write. One cycle after the last element, the next fetch | serial operations make that safe without a hazard check; the stages close 125 MHz (N18) |
| Divergence order | an exponent overflow is reported at the start of the pass, before that operation's diagonal check | the model checks the exponent first; DIV_CAUSE must agree with it |
| OUT saturation | counted in SAT_COUNT | a saturated output word is a saturated writeback |

Verification (findings N14–N15; `scripts/run_regression.py`, `scripts/mutation_check.py`):
- Bit-exact with the model on every system of the study at 1, 2, 4 and 8 lanes, with randomly stalling streams.
- Cycle-exact with `kf_program.cost_rtl` whenever the streams do not stall.
- The directed file covers the failure paths.

## 10. As built in Phase 5 (`rtl/kf_top.sv`)

| Item | As built | Why |
| --- | --- | --- |
| AXI4-Lite | Project 2's `axi_lite_slave` (14-bit addresses). A write and a read can both be pending, and they share one core host port. A write goes first; local registers answer in the same cycle | one verified protocol implementation for every slave of the portfolio |
| Unknown or read-only offsets | SLVERR on reads of 0x024–0x03F and 0x040–0x0FF (below DESC), on writes to CONFIG, VERSION, STEP_COUNT, CYCLES_LAST_STEP and DIV_CAUSE, and past UCODE below MAT | a firmware bug shows up as a bus error instead of a silent no-op |
| Byte strobes | ignored: every register is written as a whole word | the registers hold 32-bit values or W-bit mantissas; firmware writes words |
| STATUS.SAT | reads SAT_COUNT != 0; writing 1 clears SAT_COUNT | one source of truth instead of a second sticky bit |
| STATUS.DIVERGED W1C | also clears DIV_CAUSE | the next divergence then records its own first cause |
| BATCH | a step starts whenever the engine is idle and s_axis has a word; suspended while BAD_PROGRAM is set | the IN operations wait for the rest of the inputs, so no input buffer is needed |
| irq | DONE & IRQ_EN, a level until DONE is cleared | what `axil_intc` source 4 expects (Phase 8) |

Verification:
- `tb/unit/tb_kf_top.sv` replays the block test's command files through AXI4-Lite with random VALID / READY
  delays, under Project 2's AXI4-Lite and AXI4-Stream checkers: 8 runs, including BATCH mode and the register map.
- All 12 kf_top mutants are detected.
