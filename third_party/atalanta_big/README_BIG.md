# atalanta_big

A copy of `../atalanta` (same sources) built for dft_flow's large designs (Project 9, dft_flow/docs/findings.md T10):

- `parameter.h`: MAXTEST 10000 -> 50000 (the pattern store is MAXTEST/10 packets of 32 patterns: 32,000 -> 160,000
  patterns before compaction), MAXPI 100000 -> 40000 (the largest model has about 25,500 primary + pseudo-primary
  inputs), so the static arrays stay about 3.2 GB of virtual memory. Originals: `parameter.h.orig`.
- `sim.cpp`: a bound check where the packet counter advances, in all three places (`random_fsim`, `random_hope`,
  and the third one in test generation after `fill_patterns`, added 2026-11-27): the
  original writes past the end of the store silently and crashes later; this copy stops with
  "ATALANTA_BIG: pattern store full" and exit code 3. Original: `sim.cpp.orig`.
  - The third site was found with `atalanta_chk` (dft_flow findings T10). It was added here only after the
    `rv32` run had finished with this binary (114,897 patterns before compaction, below the 160,000 limit, so
    that run never reached it). After the rebuild, the FIFO and dbg pattern files are byte-identical.
- Built with `make atalanta CFLAGS="-O -g -mcmodel=medium"` (the arrays exceed 2 GB).
- `sim.cpp`, `randomizePatterns_FSIM`: its two local arrays of MAXTEST x 32 ints (6.4 MB each at MAXTEST 50000)
  overflow the default 8 MB stack, so they are `static` (the function is not recursive).
- Checked: on dft_flow's `fifo` bench (`-s 7`) the pattern file is byte-identical to the original's.
- `sim.cpp`, `randomizePatterns_FSIM` (the shuffle step of compaction): the original line
  `iNoPI = 3357; //what the hell is this??` is removed. It made the shuffle reorder only the first 3,357 inputs of
  each pattern, so on a model with more inputs the compacted patterns were scrambled. Atalanta then printed
  "Error in test compaction" and a coverage from before compaction. Found on dft_flow's `fft` and `kf`
  (dft_flow/docs/findings.md T10).
  The original `third_party/atalanta` still has the line.
- Checked after that change: on dft_flow's `fifo` and `dbg` benches (`-s 7`) the pattern files are still
  byte-identical to the original's (both have fewer than 3,357 inputs).
