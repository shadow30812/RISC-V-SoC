# Bug and issue log

Real problems found during development, in the order they appeared. Injected
validation defects (the mutation test) are listed separately in
verification.md §5. Each entry: symptom → stimulus → expected vs actual →
root cause → correction → regression test.

### 1. Per-frame OUT_SHIFT latched at an ambiguous point (specification bug)
* **Symptom:** while writing the testbench's SCALE scheduler it became clear that
  "latched at the first sample of each frame" had two possible meanings: the
  `s_axis` handshake, or the moment the framer consumes the beat (which can be
  many cycles later if the input register slice is stalled by backpressure).
* **Stimulus/expected/actual:** SCALE written after frame f's first beat was
  accepted on `s_axis` but while that beat still waited in the input slice —
  expected: old shift for frame f; the first RTL version would have applied the
  new shift. Found by design review before a simulation exposed it; the
  `shift_latched_late` mutant reproduces the old behaviour and fails the
  regression.
* **Root cause:** the shift was sampled from the register when the framer pushed
  the per-frame FIFO, not at the port.
* **Correction:** SCALE.OUT_SHIFT and CONFIG.TLAST_IGNORE now travel with every
  beat through the input register slice; the frame uses the first beat's copy.
  Documented in interface.md §4.
* **Regression:** every run with changing shifts writes SCALE mid-frame; mutation
  `shift_latched_late` (the old behaviour) is detected.

### 2. Vivado rejected two constructs accepted by Verilator and Yosys
* **Symptom:** `synth_design` errors: "expression must be of a packed type" on
  `(* ram_style = RAM_STYLE *)` with a string parameter, and "unable to resolve
  RND_HALF_EVEN" for `fixed_point_pkg::RND_HALF_EVEN` used as a parameter default.
* **Correction:** literal `ram_style` attribute per generate branch (`STYLE`
  parameter); numeric defaults (2 = half-even) with the code documented.
* **Regression:** the Vivado runs of `scripts/resource_scaling.py` (11 points).

### 3. Timing: three critical paths (Kintex-7 post-route)
* **Symptom:** N = 256 failed a 2.5 ns target badly on the first implementation.
  Critical paths, in the order they surfaced: (a) reorder-RAM read → shift mux →
  rounding adder → saturation → statistics adder in one cycle; (b) stage-RAM read
  (block RAM, ~1.8 ns clock-to-out) → butterfly subtract → RAM write;
  (c) combinational `adv` (from the reorder buffer's ready comparator) fanning
  out to ~3000 loads, routing-dominated.
* **Correction:** (a) register slice after the reorder buffer and a two-stage
  output scaler; (b) distributed RAM for D < 128 and a delayed (registered) write
  for block-RAM stages, proven collision-free for D ≥ 4 (architecture.md §2);
  (c) `adv` made a flop, with a 4-entry credit FIFO behind the core.
* **Regression:** unit (D = 1 … 512 stages exercise both memory variants), smoke
  and full suites rerun after each change; mutation `core_fifo_no_credit`.
* **Note:** the intermediate Vivado reports were overwritten by later runs, so
  only the final post-route numbers (results.md) are quoted.

### 4. Testbench: stage bench compared outputs before their expectation existed
* **Symptom:** `tb_fft_stage` failed for every D ≥ 2 (errors ≈ checks) while the
  composed core matched the Python model bit-exactly.
* **Root cause:** sums leave a stage in the second half of a block, before the
  bench had the whole block and could compute its expectation; the first output
  was counted "unexpected" and every later comparison was off by one.
* **Correction:** observed outputs are queued and compared once the expectation
  exists. **Regression:** the stage benches themselves.

### 5. Testbench: skid-buffer drain skipped one handshake
* **Symptom:** `tb_axis_register` reported 8073 sent / 8072 received.
* **Root cause:** the drain loop set TREADY and advanced to the next negedge
  without checking the handshake of that cycle.
* **Correction:** check in the same cycle; data also compared during the drain.

### 6. Testbench: W1C check could not see a wrong-bit clear
* **Found by:** mutation `w1c_wrong_bit` survived the first mutation run.
* **Root cause:** the end-of-run check cleared all sticky bits with one write.
* **Correction:** each sticky bit is cleared on its own and the others are
  checked unchanged; the mutant is now killed.

### 7. Vector generator: TLAST_IGNORE with truncated frames
* **Symptom:** the `tlast_ignore` regression run raised "stimulus ends with an
  unterminated partial frame".
* **Root cause:** with TLAST ignored, frames are formed by count only, so frames
  shortened by the error injector left a partial frame at the end.
* **Correction:** in that mode the generator pads the stream to a whole frame.

### 8. Tooling: paths with spaces
* Verilator's generated makefiles and Yosys' ABC temporary files both break on
  the space in the workspace path. Work-arounds (documented in README):
  `-MAKEFLAGS CURDIR=obj` for Verilator; a relative `TMPDIR` for Yosys.
