# asic_flow: the portfolio's designs on a real chip process (Sky130)

Every other number in this workspace comes from an FPGA (Kintex-7). This folder takes five of the designs through an
**ASIC flow**: the steps a chip design goes through before it can be manufactured, on the open-source SkyWater 130 nm
process (Sky130) with its high-density standard-cell library `sky130_fd_sc_hd`.

| Design | Project | Configuration |
| --- | --- | --- |
| `fifo` | 1 | `async_fifo`, 32-bit data x 16 words (the Phase 1 Sky130 configuration) |
| `fft` | 2 | `fft_top`, N = 256, 22-bit internal word (the default build) |
| `rv32` | 3a / 4 | `rv32i_core` v2.0 `zicsr_mc`: RV32IMC + Zicsr, precise traps, default caches (the CoreMark 1.810 build) |
| `kf` | 6 | `kf_top`, W = 18, 4 lanes, 256-word banks (the FPGA build) |
| `dbg` | 8 | `rv_debug_top`: JTAG TAP, DTM, DMI crossing, debug module and system bus router (two clocks: `clk` and `tck`) |

The whole SoC is not run: its 32 KB of RAM per core would have to be built from flip-flops (see "Memories" below).

The numbers are in [`results.md`](results.md) (generated) and `results.json`. In short (typical corner, post-route):

| | FIFO 32 x 16 | FFT N = 256 | RV32IMC core | Kalman | Debug module |
| --- | --- | --- | --- | --- | --- |
| Standard-cell area | 22,759 µm² | 709,183 µm² | 1,177,733 µm² | 553,132 µm² | 27,714 µm² |
| Clock target, met | 4.0 / 4.0 ns | 11 ns | 15 ns | 15 ns | 15 / 33.3 ns (clk / tck) |
| Register-to-register Fmax | 404.7 / 375.9 MHz | 94.6 MHz | 69.8 MHz | 70.6 MHz | 177 / 56.9 MHz |
| Routing / slew / cap / antenna violations | 0 / 0 / 0 / 0 | 0 / 0 / 0 / 0 | 0 / 0 / 0 / 0 | 0 / 0 / 0 / 0 | 0 / 0 / 0 / 0 |

The debug module is about 2.4 % of the core's standard-cell area; its place and route took 164 s.

Every design met its target, so the Fmax is the value reached at that target, not a maximum.

## The flow, step by step

```
RTL ──Yosys──▶ gate netlist ──OpenROAD──▶ floorplan ▶ power grid ▶ placement ▶ clock tree ▶ routing ──OpenRCX──▶ parasitics ──OpenSTA──▶ timing, power
     synth.tcl                                     pnr.tcl
```

1. **Synthesis** (`synth.tcl`, Yosys with the yosys-slang SystemVerilog front end). The RTL becomes a netlist of Sky130 cells
   (NAND gates, flip-flops, adders...) from the typical-corner timing library `sky130_fd_sc_hd__tt_025C_1v80`
   (25 °C, 1.80 V). Same script structure as `async_fifo/asic/yosys/synth_sky130.tcl` from Phase 1.
2. **Floorplan**: a square die sized so the cells fill 40 % of the core area; rows of cell sites; tap cells (they tie the
   transistor wells to the supplies) every 14 µm.
3. **Power grid**: met1 rails along every cell row, met4 / met5 straps on top (OpenROAD's Sky130 HD grid).
4. **Placement**: global placement (timing- and routability-driven), pin placement on the die edge, then electrical repair
   (buffers on long or high-fanout nets, gate resizing) and legal detailed placement.
5. **Clock tree synthesis**: a buffered tree from the clock pin to every flip-flop, built to minimise skew; then setup
   repair (resizing / buffering the worst path) and hold repair (delay cells where data arrives too early).
6. **Routing**: global routing; a second electrical and timing repair on the global-route wire estimates (the
   placement estimate misses detours: the first FFT run without this step ended at −0.40 ns WNS with 36 slew violations,
   kept in `runs/fft/pnr_v1/`); antenna repair, then a third repair of the nets the antenna diodes load (the Kalman
   accelerator's second run, kept in `runs/kf/pnr_v2/`, met timing but had 13 diodes on one net and a 1.82 ns slew against
   the 1.50 ns limit); then detailed routing with TritonRoute on five metal layers until there are
   no design-rule violations, and up to three rounds of antenna repair (diodes) and re-routing.
7. **Checkpoint**: the routed design is saved (`routed.odb`, `final.def`, `final.v`) before any report runs.
8. **Extraction and sign-off timing** (`report.tcl`, which can also be re-run alone on the saved design:
   `ASIC_DESIGN=kf ASIC_REPORT_ONLY=1 openroad -no_init -exit asic_flow/report.tcl`): OpenRCX extracts the real resistance and capacitance of every routed wire; OpenSTA
   times the design with them, and reports power.
9. **Antenna fix, only where violations are left** (`antenna_fix.tcl`, a separate run on the saved design): diodes,
   an incremental re-route, then step 8 again. See "Antennas" below.
10. **Slew fix, only if the diodes slowed a net** (`eco_upsize.tcl`, a separate run): the driver of each net over the
   slew or capacitance limit becomes the next stronger cell of the same function, in place; its nets are re-routed;
   then step 8 again. See "Antennas" below.

```bash
. ./tools_env.sh
asic_flow/run.sh all fifo fft rv32 kf dbg                        # synth + place and route, one design after another
ASIC_STOP_AT_DR=1 ASIC_DESIGN=rv32 ASIC_OUT=asic_flow/runs/rv32/precheck openroad -no_init -exit asic_flow/pnr.tcl
                                                            # quick check: stop before detailed routing (the slow step:
                                                            # 34 / 48 / 75 min for fft / kf / rv32, times.txt)
ASIC_DESIGN=fft openroad -no_init -exit asic_flow/antenna_fix.tcl
                                                            # only for a design whose summary.txt shows antenna violations
ASIC_DESIGN=rv32 openroad -no_init -exit asic_flow/eco_upsize.tcl
                                                            # only if summary.txt then shows slew / cap violations
python3 asic_flow/summarize.py                               # results.md / results.json
for d in fifo fft rv32 kf; do ASIC_DESIGN=$d openroad -no_init -exit asic_flow/layout_images.tcl; done
asic_flow/asicpy/bin/python asic_flow/compose_images.py      # img/: the layout pictures (Pillow; ../setup_python.sh)
```

`run.sh` runs each tool at nice 19, pinned to the cores in `CPUS` (default: cores 0 to min(cores, 12) − 1, so `0-11`
on the 16-thread machine used here), with `THREADS` OpenROAD threads (default: that many cores). Set both to choose
other cores, for example `CPUS=4-7 THREADS=4`. It runs the OpenROAD named by `OPENROAD`, by default `OPENROAD_BIN` from
`tools_env.sh`. The commands after it call `openroad` from `PATH`; `tools_env.sh` does not put it there (here `/usr/local/bin/openroad`
links to it), so elsewhere write `"$OPENROAD_BIN"` in their place.

Each run writes `asic_flow/runs/<design>/synth/` (netlist, cell statistics, memory lists, Yosys log) and
`asic_flow/runs/<design>/pnr/` (`summary.txt`, timing, power and skew reports, the routed `routed.odb` / `final.def`,
`final.spef`, OpenROAD log; the repository keeps the netlists and reports, not `routed.odb`, `final.def` and
`final.spef`, which a run makes again). The kit is read in place from `~/eda` (read-only): the liberty that `tools_env.sh` names, and
the LEF, tracks, power-grid, RC and extraction-rule files of OpenROAD's own `sky130hd` regression.

**Hooks for Project 9.** `pnr.tcl` has optional environment variables that `dft_flow` uses, all off by default, so the
runs above are unchanged: `ASIC_NETLIST` (another input netlist), `ASIC_OUT` (another output folder), `ASIC_DFT=1` (scan
insertion: `scan_replace` after linking, `execute_dft_plan` after the first global placement) with `ASIC_DFT_CHAINS` and
`ASIC_DFT_MAXLEN`. See `../dft_flow/README.md`.

## Antennas

While a chip is being made, its metal layers are added one at a time. A long wire on a lower layer can sit for a while
connected only to the gate of a transistor (its driver arrives with a higher layer). Plasma etching charges that wire
like an antenna, and the charge can break through the gate's thin oxide. The process rules cap the ratio of wire area
to gate area per layer; Sky130's side-area limit on met1 / met2 is 400. The standard fix is a small **diode** next to
the gate (`sky130_fd_sc_hd__diode_2`), which drains the charge; the other fix, a **jumper**, hops the wire up a layer to
cut the long segment.

`pnr.tcl` repairs antennas after global routing and again after detailed routing (up to three rounds). That left 2 (FFT),
3 (RV32) and 2 (Kalman) violations: wires 1.0–1.9x over the limit. Each repair round fixes the nets it is given, and
the re-route around the new diodes pushes one or two other nets just over (FFT, in `pnr.tcl`: 55 → 3 → 1 → 2).

`antenna_fix.tcl` finishes the job on the saved design, without routing again from scratch:

* The first round also repairs nets **within 10 % of the limit** (`repair_antennas -ratio_margin 10`; on the FFT, 32 nets and
  42 diodes instead of 2 nets and 3 diodes), so a small re-route cannot tip them over; later rounds repair only what is
  still over the limit.
* The detailed router then re-routes only the nets that changed, keeping every other wire.
* Jumpers are not an option here: OpenROAD inserts them only into global routes, not into a detailed-routed design.
* The router runs **without** `-no_pin_access` (which `pnr.tcl` uses): the new diodes have no pin-access data in the saved
  design, and without this step the router crashed (signal 11) while reading the routing guides.
* The design and reports from before are kept in `runs/<design>/pnr/pre_antenna/`; the script re-runs `report.tcl`, because
  the diodes add a little load to their nets.

**A side effect, and its fix.** Each diode adds a little capacitance to its net. On the RISC-V core, two diodes landed on
a net driven by a weak `o22ai_1` cell: after `antenna_fix.tcl` that net's slew was 1.560 ns against the 1.50 ns limit,
and its capacitance 0.077 pF against 0.073 pF (timing still met). `repair_design`, the usual fix, works only before
routing, so `eco_upsize.tcl` makes a targeted change on the routed design (an *ECO*, engineering change order):

* it reads the extracted parasitics (`final.spef`) and lists every pin over the slew or capacitance limit;
* the driver of each such net becomes the next stronger cell of the same function (`o22ai_1` → `o22ai_2`), placed
  where it was, and only if the wider cell fits in the filler space beside it, so no other cell moves;
* the routes of that cell's nets are deleted and routed again, antennas are checked again, the fillers go back in, and
  `report.tcl` runs again. The state before is kept in `pnr/pre_eco/`.

| | FFT | RV32 | Kalman |
| --- | --- | --- | --- |
| Antenna violations left by `pnr.tcl` | 2 | 3 | 2 |
| Diodes added by `antenna_fix.tcl` (rounds, seconds) | 44 (2, 674) | 251 (2, 1,032) | 231 (3, 1,074) |
| Antenna violations after | 0 | 0 | 0 |
| Drivers upsized by `eco_upsize.tcl` (seconds) | – | 1: `o22ai_1` → `o22ai_2` (400) | 1: `a21oi_1` → `a21oi_2` (224) |
| Setup WNS before → after (ns) | +0.436 → +0.434 | +0.674 → +0.671 | +0.365 → +0.343 |

**A mistake caught on the way.** The first reports after the antenna fix used *ideal* clocks: `pnr.tcl` calls
`set_propagated_clock` after clock tree synthesis, but a session that reloads `routed.odb` reads the SDC again, whose
clocks are ideal. kf_top suddenly showed +0.865 ns of slack, which gave it away. `report.tcl` (and `eco_upsize.tcl`) now
always set propagated clocks, and every number here comes from the corrected reports.

## Design choices

| Choice | Alternatives | Why | Cost |
| --- | --- | --- | --- |
| **Memories: what Vivado put in block RAM is cut out as an SRAM macro; everything else is flip-flops** | Build every memory from flip-flops; or use real SRAM macros | The installed Sky130 kit has no SRAM macro (only the bit-cell layout). Building a 16 KB RAM from flip-flops would make the "core" number mostly RAM and meaningless; a real chip would use an SRAM macro there. Cutting those memories out (their read data become inputs of the block, their address / data / enables become outputs) gives the logic's own area and timing. The rule is objective: it is what the FPGA flow already decided | No area or power is claimed for the cut-out memories; `macros.txt` counts their bits. Small memories (register file, caches, branch predictor, FIFOs) stay as flip-flops, which is what makes the core's area large (below) |
| **Typical corner (tt, 25 °C, 1.80 V)** | Slow corner (ss, −40 °C, 1.40 V: `sky130_fd_sc_hd__ss_n40C_1v40`) for sign-off | Matches the Phase 1 FIFO numbers and the FPGA figures, which are also nominal | A chip for production would be signed off at the slow corner, at a lower Fmax |
| **20 % of the clock period for the outside world on every input and output** | 0 (ideal I/O), or a full I/O budget per interface | One stated assumption for every design; the macro ports get the same budget | Paths through I/O look worse or better than a real system; so the **register-to-register Fmax** (free of this assumption) is the headline speed |
| **Data inputs driven by a `buf_2`; the clock input by nothing** | The same weak driver on every input | A real clock arrives from a pad or a PLL, not a small gate; a `buf_2` driving the clock-tree root was itself a slew violation | None for the block's numbers |
| **40 % core utilization** | 50–70 % (denser, smaller die) | Leaves room for buffers, the clock tree and routing, so every design routes with zero routing (DRC) violations on the first try | A larger die than a tuned flow would use; the standard-cell area, not the die, is the area figure |
| **Vectorless power (10 % input activity)** | Activity from a simulation (VCD / SAIF) | Needs no simulation run per design | An estimate: real activity differs; the energy figures elsewhere come from Vivado's estimates for the same reason |
| **OpenROAD's sky130hd regression settings** (tracks, power grid, RC) | OpenLane / LibreLane configuration | The regression set is what OpenROAD itself is tested with | Not a tape-out flow: no IO pads, no seal ring, no DRC/LVS sign-off with Magic / Netgen |

## Limits (honest list)

* **Not a tape-out.** No pad ring, no physical sign-off (Magic DRC, LVS) and no SRAM macros. Routing DRC is OpenROAD's own
  check.
* **`kf`'s `final.v` cannot be simulated as is.** Found later, in Project 9: OpenROAD named 7 internal nets after memory
  ports they are not on. In Verilog a net and a port with the same name are one wire, so those 7 wires get two drivers in
  `final.v`. The layout (`final.def`, `routed.odb`) is correct, and timing and power are computed from the database, so no
  number here changes. A simulation netlist is written by `dft_flow/scripts/sim_netlist.tcl`
  (dft_flow/docs/findings.md T15). The other four designs do not have this.
* **One corner.** Typical only.
* **Antenna check is OpenROAD's.** It uses the antenna rules in the kit's LEF; Magic's antenna check was not run.
* **Cut-out memories are not in the area.** Their size is given in bits only; no area is claimed for them, because no
  Sky130 SRAM macro is installed to measure.
* **`initial` values are FPGA-only.** The branch predictor, caches and register file start from `initial` blocks on the FPGA;
  an ASIC flop has no initial value, so a chip would need a reset sweep of the valid bits. Yosys reports this; it does not change
  area or timing.
