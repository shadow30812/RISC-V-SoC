# dft_flow v1.0: design for test on Sky130 (Project 9)

A chip that comes back from the factory has to be tested before it is sold: a speck of dust can leave a wire stuck at
0 or 1. This project makes the five Sky130 designs of the portfolio testable and measures how well:

- **Scan chains.** OpenROAD replaces every flip-flop with a scan flip-flop and joins them into shift registers, so a
  tester can load any state into the chip and read any state out.
- **Test patterns (ATPG).** Atalanta generates the patterns; the project's own cell-level simulator measures which
  stuck-at faults on the cells' pins they detect, and random patterns top up what is missed.
- **Proof on the chip as built.** Every pattern set is replayed through the real chains of the *routed* netlist, with the
  Sky130 cell models; faults are injected to cross-check the simulator; and with scan off, the scanned chip must behave
  exactly like the original.
- **Memory BIST.** A March-algorithm self-test controller for the memories, with a detection matrix per fault class.

It reads `../asic_flow` (the synthesized netlists and the place-and-route script, through optional hooks) and leaves
every published `asic_flow` result unchanged.

| Design | Project | Flip-flops | Chains (16 per design; also 1, 4, 8 for the small two) |
| --- | --- | --- | --- |
| `fifo` (async FIFO) | 1 | 552 | longest 34 |
| `dbg` (debug module) | 8 | 570 | longest 23 |
| `fft` | 2 | 9,400 | longest 588 |
| `kf` (Kalman filter) | 6 | 8,513 | longest 533 |
| `rv32` (RV32IMC core) | 4 | 25,141 | longest 1,572 |

## Results

Every number comes from a result file; `scripts/summarize.py` regenerates [`docs/results.md`](docs/results.md) from
them.

| Check | Result |
| --- | --- |
| Cell-pin stuck-at coverage, final pattern set | FIFO 99.662 %, debug module 99.823 % (every fault); FFT 99.95 %, Kalman 98.70 %, RV32I 98.80 % (2,000-fault samples, 95 % intervals in `docs/results.md`) |
| Pattern replay on the routed netlists, flush test included | 0 mismatches on all 11 scan layouts |
| Fault injection against the coverage simulator | 200 / 200 verdicts agree (40 per design) |
| Mission mode, scan off, against the original | 0 mismatches on all 11 layouts; scan forced on: thousands of mismatches (the check can fail) |
| Cell-area cost of scan (16 chains) | +7.9 % (FFT) to +21.8 % (debug module) |
| Timing with scan | met on every layout but one: the Kalman filter misses by 48 ps (`docs/findings.md` T18) |
| Memory BIST | 7 fault classes x 3 March algorithms; 4 / 4 controller mutants caught; 375–442 cells per memory |

## How to run it

From this folder, after sourcing `../tools_env.sh`:

```bash
python3 scripts/run_design.py fifo --steps 1,2,3,4,5                       # rule check, model, ATPG, coverage, top-up
(cd .. && BASELINE=1 bash dft_flow/scripts/run_pnr_scan.sh fifo 1 4 8 16)  # the scan layouts and a no-scan baseline
python3 scripts/run_design.py fifo --steps 6,7,8                           # replay, injection, mission mode
python3 scripts/run_mbist.py
python3 scripts/summarize.py
```

The large designs take most of a day each and need `DFT_ATALANTA=big` (the corrected Atalanta in
`../third_party/atalanta_big`).

## Folders

| Folder | Contents |
| --- | --- |
| `docs/` | `spec.md` (the design of the flow, with a table of every major choice: alternatives, why, cost), `findings.md` (T0–T18: every bug, tool problem and wrong first result), `results.md` (generated) |
| `scripts/` | the flow: `run_design.py` (steps 1–8), `run_pnr_scan.sh`, the rule check, the netlist and bench tools, the cell-level simulator, replay, injection and mission-mode checks, `summarize.py` |
| `mbist/` | the BIST controller, the memory fault model and its bench |
| `qual/` | the tool qualification done before the project (`QUAL.md`) |
| `runs/` | every run, per design; `runs/logs/` the logs of the long runs. A full set of runs is about 24 GB; the repository keeps only the JSON results, `summary.txt`, `chains.json`, `stat.txt` and the logs (the patterns, netlists and layout databases are git-ignored and made again by the steps above) |
| `results/` | `summary.json` (generated) |
| `build/` | simulation build files (regenerated on demand, safe to delete) |
