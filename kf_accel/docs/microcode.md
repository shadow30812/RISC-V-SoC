# kf_accel microcode (Phase 2 specification)

Status: **specification, written before the sequencer RTL (Phase 4)**; the sequencer is built (v1.0) and runs exactly these words. The datapath that
executes these words is in `docs/architecture.md`. The model already runs exactly these
operations: `python/kf_program.py` `step_program` produces the operation list that
`python/kf_fixed.py` interprets. The microassembler (`python/uasm.py`, Phase 4) encodes that same
list into the words below, and decodes words back into operations for the model. The RTL and the
model therefore cannot run different schedules (plan §4.3).

## 1. Execution model

- One **step** runs the program from address 0 to HALT. It starts on CONTROL.STEP, or in BATCH mode
  whenever s_axis has a complete input set.
- Operations run one at a time, in order. There are no branches. The loop over measurements is unrolled (§5).
- An operation names its operands by **matrix id** (0–31). Each id has a descriptor (§2) and
  an exponent register.

## 2. Descriptors (DESC[0..31], 32 bits)

| Bits | Field | Meaning |
| --- | --- | --- |
| 31:22 | BASE | per-bank word address of element (0, 0) |
| 21:19 | ROWS − 1 | 1–8 rows |
| 18:16 | COLS − 1 | 1–8 columns |
| 15 | UPPER | symmetric, upper triangle stored; reads with i > k are reflected (architecture.md §4.4) |
| 14 | CHKDIAG | writing it checks the diagonal for negative elements (divergence) |
| 13 | STATIC | the exponent never changes (inputs u, z; and every matrix in static scaling) |
| 12 | VALID | the descriptor is in use; an operation naming an invalid id is BAD_PROGRAM |
| 11:0 | – | reserved, 0 |

The assembler allocates BASE so that no two matrices overlap in any bank:
⌈rows / LANES⌉ · cols words each (architecture.md §4.2).

## 3. Instruction words (UCODE[0..63], 32 bits)

| Bits 31:28 | Op | Fields | Does |
| --- | --- | --- | --- |
| 0 | HALT | – | end of step: DONE, STEP_COUNT += 1, interrupt |
| 1 | GEMM | 27:23 dst, 22:18 a, 17 ta (0), 16:12 b, 11 tb, 10:6 d, 5 has_d, 4 neg, 3 sym | dst = [d] ± a · op(b); sym: only i ≤ j is computed (dst must be UPPER) |
| 2 | RECIP | 27:23 dst, 22:18 src | dst = 1 / src (1 × 1); s ≤ 0 → divergence |
| 3 | IN | 27:23 dst, 22 last | the next ROWS·COLS words of s_axis into dst (row-major); *last* marks the step's final input, whose final word must carry TLAST |
| 4 | OUT | 22:18 src | src's elements to m_axis in the OUT_EXP format, TLAST on the last |
| 5–15 | – | – | BAD_PROGRAM |

neg negates the product term: dst = d − a·op(b). That is how the innovation zᵢ − hᵢ x and the
standard-form update P − k phᵀ are written.

The plan's op list (§4.3) also has ADD, SUB, AXPY, SCALE, COPY, SYMM, LOOP, WAIT_INPUT and
EMIT_OUTPUT. WAIT_INPUT and EMIT_OUTPUT are IN and OUT. The others are left out on purpose:

| Plan op | Here | Why |
| --- | --- | --- |
| ADD, SUB, AXPY, SCALE | GEMM forms: x ← B u + tx is a GEMM with an addend, k ← ph · rinv is a GEMM with a 1 × 1 operand | one datapath, one verified path through the combine stage; no program of the study needs anything else |
| COPY | not needed | the programs never copy |
| SYMM | not built | the study's symmetry choice is "upper", which needs no symmetrize pass (architecture.md §0). If the study had chosen "symmetrize", SYMM would be GEMM-like: dst = (P + Pᵀ)/2 through the writeback with one extra shift |
| LOOP | unrolled | §5 |

## 4. Rules the assembler checks (and the decoder repeats)

1. Dimensions agree: a is r × K, op(b) is K × c, dst and d are r × c.
2. sym ⇒ dst is UPPER and square. The addend is read only at i ≤ j, so it may be stored either way (Q is stored in full).
3. ta = 0 (architecture.md §4.1).
4. In-place updates are allowed only as the addend: dst may equal d, never a or b. Each element
   of d is read before the same element of dst is written, and nothing else reads dst
   (architecture.md §5).
5. IN targets STATIC descriptors that are not UPPER (inputs keep their static format in both scalings).
   The assembler sets *last* on the final IN of the program.
6. A GEMM whose dst is UPPER must be sym (otherwise it would write elements that reads reflect away).
7. The program ends with HALT within 64 words.
8. Every descriptor in use fits its bank: BASE + ⌈ROWS / LANES⌉ · COLS ≤ bank depth.

A violation is an assembler error. In the RTL, the same check on the decoded word sets
BAD_PROGRAM before the step starts, so a corrupted microcode RAM cannot produce a silent wrong step.

## 5. Unrolling the measurement loop

The scalar update runs once per measurement row hᵢ (i = 0…m−1). Each has its own descriptors for hᵢ,
rᵢ and zᵢ, and the assembler emits the update's operations m times. Program sizes from
`kf_program.step_program`, each plus one HALT:

| Form | n, m, p | Operations | Words |
| --- | --- | ---: | ---: |
| standard | 4, 2, 1 (cart-pole) | 22 | 23 |
| Joseph | 4, 2, 1 | 30 | 31 |
| standard | 8, 4, 2 | 38 | 39 |
| Joseph | 8, 4, 2 | 54 | 55 |

The largest fits 64 words. *Alternative:* a LOOP op with an index register added to the
descriptor ids of hᵢ, rᵢ and zᵢ, which would save up to 34 words (Joseph form, m = 4: twelve operations per measurement, written once instead of four times, plus two loop words). It costs an adder
on three id fields, a loop counter, and a branch in the sequencer that must be verified. The
microcode RAM is LUT RAM of 64 × 32 bits, so the words it would save are worth less than the
logic.

## 6. Example: the standard-form step, n = 4, m = 2, p = 1 (cart-pole)

```text
 0  IN    u                       u ← s_axis
 1  GEMM  tx = A · x
 2  GEMM  x  = tx + B · u
 3  GEMM  AP = A · P
 4  GEMM  P  = Q + AP · Aᵀ        sym
 5  IN    z0
 6  GEMM  ph = P · h0ᵀ            P read with reflection (UPPER)
 7  GEMM  s  = r0 + h0 · ph
 8  RECIP rinv = 1 / s
 9  GEMM  k  = ph · rinv
10  GEMM  inn = z0 − h0 · x       neg
11  GEMM  x  = x + k · inn        in place (addend)
12  GEMM  P  = P − k · phᵀ        sym, neg, in place
13–19     the same for z1, h1, r1
20  OUT   x                       x̂ → m_axis
21  HALT
```

Cycle estimate from `kf_program.cost` (W = 18, BFP, recip W + 4): 416 cycles with 1 lane,
278 with 2, 209 with 4. Measured on the RTL (findings N14, N18): 514, 388 and 325, equal to
`kf_program.cost_rtl` on every step.

## 7. The assembler's outputs (`python/uasm.py`, Phase 4)

- `microcode/<program>.hex`: the 64 words (HALT-padded), the reset image of the microcode RAM;
- `microcode/<program>.desc.hex`: the 32 descriptors, and the initial exponents for static scaling;
- `microcode/<program>.json`: the operation list, decoded back from the words, which is what
  `kf_fixed.py` runs in the block test;
- a listing like §6.

Encode → decode → compare with `step_program` is the assembler's own first test: every system of
the study, both forms.

Phase 7 additions (findings N22):

- `assemble` now checks rule 6 (an UPPER dst is written by sym operations only) and, given the build's
  bank depth (`depth=`), rule 8. Before, rule 8 was only reported as `bank_depth`, and rule 6 was left
  to the RTL. Every rule of §4 is now checked in both places, and the directed file has a bad program
  for each condition of the RTL's check.
- `encode_op(op, ids, last)` is the encoder on its own. `gen_core_random.py` uses it to encode random
  programs, so the random bench and the filter programs share one encoder.
- `assemble(..., prog=...)` assembles an operation list other than the filter step.
  `scripts/program_mutation.py` uses it to show that the illegal mutant is rejected.
