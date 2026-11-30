# RV32IMC_Zicsr v2.1 findings log (DMA port, Project 5 Phase 0)

Bugs, surprises and design corrections found while adding the DMA port, in
the order found. The v2.0 log is `v2_findings.md`, and `bug_postmortem.md`
gets a v2.1 section at the end. The v2.0 behaviour is the default build (`EN_DMA_PORT = 0`), cycle for cycle.

### D1. The FENCE-invalidate decode was first inserted into the JALR case (my editing slip)

- **Seen:** reviewing the diff, before any simulation: the line setting
  `ctrl_fence_inv` sat in the `OP_JALR` case. The scripted edit had anchored on the first
  `ctrl_legal = (funct3 == 3'b000);`, a text that occurs in both cases.
- **Effect had it stayed:** in the software-coherency build, a JALR with bits 27 and 21 set would
  have flushed the D-cache, and FENCE i,r would not have. The FENCE i,r negative test
  (forgotten fence) and the positive test would both have caught it.
- **Change:** moved into `OP_FENCE`. Lesson, the same as the Project 4 troubleshooting
  note on script edits: anchor a scripted edit on text that occurs once, and diff
  the result against the backup.

### D2. Lint warnings doubled in the default build (26 → 52)

- **Why:** the disabled DMA port's inputs (`s_axi_*`, RAM port C) are unused when
  `EN_DMA_PORT = 0`, and string parameters of different lengths cause width warnings.
- **Change:** unused-signal sinks in the disabled `generate` branches, `!= 0` on
  the integer parameters, and a scoped `lint_off WIDTH` for the string compare.
  The default configurations lint exactly as v2.0 (26 / 40 warnings, 0 errors).

### D3. Snoop extended to a fill in progress (fill_poison)

A DMA write to the word that a D-cache fill is fetching, in any cycle of the fill,
now keeps that line invalid. Without this, a same-cycle CPU/DMA access to one word
would leave a stale line. That access breaks the firmware rule, and `ram.v` asserts
on it, but the cache now stays coherent anyway. Cost: 1 flip-flop. Measured in
`rv_fft_soc/tb/unit/tb_dma_ram_port.sv` (race profile): 0 stale reads in 900 races.
Details: `rv_fft_soc/docs/v2_findings.md` P4.

### D4. Chained read bursts: a registered "next AR" slot instead of a combinational chain

The first version accepted the next AR when the current burst's issue count reached
zero. That left a one-cycle bubble between chained bursts. Removing the bubble
combinationally would have made ARREADY depend on RREADY. Instead, a 1-deep slot
takes the next AR during a burst, gated by registered conditions only, and the burst
switches over in the cycle of its last RAM read. Measured: 4 chained 64-beat reads
deliver 256 beats in 256 cycles.
