# SDRAM in the SoC (rv_fft_soc v2.2, Project 7 Phase 10): design

What changes in `soc_top` when the SDRAM controller is built in, and what stays as it was. Written
before the RTL, as for every earlier phase; as-built notes are added at the end when they differ. The
blocks: `deps/sdram_ctrl` (the controller), `docs/xbar.md` (crossbar and bridge).

## 1. Parameters

| Parameter | Values | Meaning |
| --- | --- | --- |
| `EN_SDRAM` | 0 (default), 1 | 0 builds exactly the v2.1 SoC (same RTL paths, same slaves, the DMA point-to-point to the RAM port). 1 adds the crossbar, the bridge and the controller. Needs `EN_DMA = 1` (the DMA is the crossbar's M0) |
| `SDRAM_DQ` | 16, 32 | one MT48LC16M16A2 or two |
| `SDRAM_GRADE` | "6A", "7E" | the fitted part; sets the controller's reset timing (`TIMING_RST`), which initialisation uses before firmware can program anything |

`EN_SDRAM = 0` is the default so that every existing configuration, script and FPGA build keeps its exact
meaning; v2.2 is selected explicitly (`SOC_CORE=v2m_sdram`, section 7).

## 2. Structure with EN_SDRAM = 1

```text
 axi4_dma (M0) ──AXI4, ID[0]──┐                         ┌─ S0 ─► core's axi4_ram_port (data RAM, 0x0001_0000, 16 KB)
                              ├─► axi4_xbar (2 x 2) ────┤
 axil2axi4 (M1) ─AXI4, ID 0───┘   slave IDs 2 bits      └─ S1 ─► sdram_ctrl_top ──pins──► SDRAM device(s)
     ▲                                                              ▲
 axil_interconnect [W] 0x9000_0000 window          axil_interconnect [C] 0x800A_0000 CSR
```

- **IDs.** The DMA drives constant IDs (reads 0, writes 1) on a 2-bit port; only bit 0 enters the crossbar
  (bit 1 is always 0; asserted). Slave-side IDs are {master index, ID}: 2 bits, the RAM port's fixed width.
  `sdram_ctrl_top` is built with `ID_W = 2`.
- **Addresses.** S0 decodes `0x0001_0000`/`0xFFFF_C000` (the RAM port's own view), S1 `0x9000_0000`/`0xF000_0000`.
  The DMA's existing programs only address the data RAM, so they reach S0 unchanged. A DMA burst outside both
  windows is now answered DECERR by the crossbar instead of SLVERR by the RAM port; the DMA reports both as
  its error status, but the response code differs (section 6).
- **Interconnect slaves.** Two are appended after the v2.1 slaves (after `plant_io` when it is compiled in):
  `[C]` the controller's CSR block at `0x800A_0000` (mask `0xFFFF_FF00`) and `[W]` the SDRAM window at
  `0x9000_0000` (mask `0xF000_0000`) through `axil2axi4`. Indexes are computed, not hard-coded, because
  `plant_io` exists only in simulation.
- **Clock.** Everything new is in clk_cpu (125 MHz): no new clock crossing. The controller's `sdram_clk`
  output is the device clock.
- **Pins.** `soc_top` gains the SDRAM ports. With `EN_SDRAM = 0` they are driven inactive (CKE low, CS#
  high, DQ released) so every bench and wrapper can connect them unconditionally.

## 3. The interconnect watchdog

`axil_interconnect` answers SLVERR and orphans a slave when a request has waited `WDT_CYCLES` (16,384 at
N = 256). A CPU access to the SDRAM window passes through the bridge and the crossbar, where it can wait
behind DMA bursts (round-robin: at most one 256-beat burst from the other master per grant) and then
inside the controller (queues, a forced refresh episode, the age cap). The plan's risk table names this:
a legitimate access must never trip the watchdog. The worst case is bounded in principle (one 256-beat
DMA burst, up to 16 queued column bursts, a forced refresh of 9 commands, the age cap of 256 cycles, all
far below 16,384), and Phase 10 measures it: the longest CPU-to-SDRAM access under a DMA stream to the
same SDRAM, with `WDT_CYCLES` required to stay at least 4 times above it (the rule `architecture.md` §8
already applies to the stream ports).

## 4. Firmware

`sw/include/sdram_drv.h` and `sw/lib/sdram_drv.c`: wait for INIT_DONE, program policy and address map,
read the performance counters (SNAPSHOT, then the counter registers), and helpers for word access through
the window. Register offsets come from the generated header `deps/sdram_ctrl/sw/sdram_regs.h`, the same
SystemRDL source as the RTL's register model, so firmware cannot drift from the hardware.

## 5. Tests (new system suite `soc_sdram`, SOC_CORE=v2m_sdram)

| Test | What it shows |
| --- | --- |
| `sdram_basic` | INIT_DONE, the CSR identity registers, CPU word and byte writes through the window read back, a walk over the device's address bits |
| `sdram_dma` | DMA copies RAM → SDRAM and back; the data compared by the CPU; the performance counters read back plausibly (reads, writes, data cycles) |
| `sdram_fft` | the FFT test with its samples staged in SDRAM: DMA SDRAM → FFT and FFT → SDRAM, results compared bit-exactly as in v2.0 |
| `sdram_contend` | CPU accesses to the window while the DMA streams to SDRAM: every value correct, the longest CPU access measured (section 3) |
| `sdram_err` | a DMA burst to an address no slave decodes: error status set, the system continues |

Each runs on the ×16 and the ×32 build, at the clock ratios the DMA suites use.

## 6. Non-regression

Every v2.1 system suite reruns on the `EN_SDRAM = 1` build with the SDRAM idle and must reproduce every
recorded counter of its v2.1 run, as Project 5 proved for v1.0. Expected and accepted differences, each
checked rather than assumed: any latency the crossbar adds to DMA bursts (measured, not
assumed), which would change cycle counts of DMA tests (recorded and explained, not hidden), and DECERR in
place of SLVERR for a DMA burst outside every window (only fault tests produce one).

## 7. Simulation of the device

System benches are compiled with Verilator 5 (`--timing`). The device is the behavioural model
(`deps/sdram_ctrl/dv/tb/sdram_model.sv`) by default and Micron's model (`third_party/micron_sdram`) with
a define, as in the block environment; the block-level `ctrl_micron` suite already ran the controller
against Micron's model at both widths and both grades.

## 8. As built (Phase 10)

Differences from the design above, each found while building it:

- **The CPU's window is word-only.** RV32IMC_Zicsr's MMIO contract has no byte strobes (`deps/rv32imc_zicsr/src/memory.v`:
  word accesses only), so `sdram_basic` writes and reads words; byte strobes and narrow transfers are
  covered by the controller's block regression (`deps/sdram_ctrl`, `ctrl_full`), not at system level.
- **No memory-to-memory DMA.** `axi4_dma` moves memory to a stream and a stream to memory, so "RAM → SDRAM
  and back" is the FFT with its samples and / or results in SDRAM: `sdram_fft_s2r` (samples from SDRAM,
  results to the data RAM), `sdram_fft_r2s` and `sdram_fft_s2s`. Each frame's results are compared word by
  word with the reference and the controller's counters are checked exactly: READS and WRITES equal the
  bursts the DMA issued plus the CPU's single-word accesses.
- **Micron's model is not used at system level.** Verilator 5.030 rejects it: its delayed tri-state
  assignment to DQ (`Dq_reg <= #tOH {data_bits{1'bz}}`) is an unsupported tristate construct. The system
  bench uses the behavioural model; Micron's model checks the controller in its own xsim regression
  (`ctrl_micron`: 98 runs, both widths and grades, 0 violations). Its clock delay (postmortem T18 of
  `deps/sdram_ctrl`) is therefore not needed here either.
- **The firmware driver is header-only** (`sw/include/sdram_drv.h`, as `dma_drv.h`), and takes only the
  register offsets from the generated `sdram_regs.h` (`offsetof`): the generated structs are packed, and
  GCC may access a packed member with byte loads, which the word-only bus would turn into errors.
- **The tests run with clk_cpu at 125 MHz** (`fpga_125_200`): the controller's timing and refresh interval
  are counted in cycles of its design frequency; at the 100 MHz of other ratios its refresh would come
  25 % late in time.
- **Watchdog margin, measured** (`sdram_contend` and `sdram_interf`, both enforced by `scripts/run_system.py`,
  which fails the run if 4 × the longest MMIO stall exceeds `WDT_CYCLES`): the longest CPU access while the
  DMA moved single frames to and from SDRAM was 152 cycles on ×16 and 144 on ×32 (`sdram_contend`; at least
  22 window accesses alongside the DMA in every frame); under a continuous 16-frame stream with random CPU
  accesses it was 710 and 383 cycles (`sdram_interf`, §9), so `WDT_CYCLES` = 16,384 is at least 23 times the
  worst. (Before controller fix #7, §9, the same tests measured 306 and 258 cycles; before fix #8, 150 / 138 and
  743 / 327.)
- **Error paths** (`sdram_err`): a DMA burst to 0x7000_0000 is answered DECERR by the crossbar (DMA STATUS
  response 3, ERR_ADDR the address); one just beyond the device SLVERR by the controller (response 2,
  STATUS.ERR_RANGE). The failing burst still reaches the FFT as zeros ending in TLAST, which the FFT
  treats as an early TLAST (a zero frame); a normal frame afterwards is correct.

Results: `soc_sdram`, 12 / 12 (6 programs × 2 builds), records in `results/core_v2m_sdram/system/`.

## 9. Benchmarks and memory tests (Phase 10, plan section 6)

Suite `soc_sdram_bench` (both builds, 125 / 200 MHz; `scripts/sdram_bench.py` writes the tables to
`results/bench/sdram_results.md` and `.json`; every number below is from there):

| Program | What it does |
| --- | --- |
| `sdram_stream` | Project 5's 16-frame FFT stream with every buffer in SDRAM; Project 5's own test on the same build is the data-RAM baseline (`base_dma_stream_n256`) |
| `sdram_policy` | the same stream under all 18 scheduler × page × map settings, written between runs (ADDR_MAP only while idle, the data copied in again after each map change) |
| `sdram_interf` | the CPU path with the SDRAM idle (lw / sw to an open row and to another row of the same bank), then per scheduler (FCFS, FR-FCFS with AGE_MAX 256 and 64) the stream alone and with random CPU accesses |
| `sdram_march` | March C- (10n, two data backgrounds) over 16 KB through the window |
| `sdram_kf_batch` | a 2,000-step Kalman batch from SDRAM (56 KB of inputs and estimates, more than the data RAM), against Project 6's 200-step batch from the data RAM (`base_kf_batch`) |
| `sdram_locked` | an ADDR_MAP write while BUSY: ignored, STATUS.ERR_LOCKED set, then an idle write accepted |

What they showed:

- **Streaming.** ×32 (FR-FCFS, its shipped setting) streams at 86 % of the data-RAM rate. ×16 in its shipped
  setting (FCFS) reaches 32 %; with FR-FCFS, a register write, 55 %. The CPU's SDRAM read latency under the
  stream is no worse with FR-FCFS on ×16 (`sdram_interf`), so on this SoC's traffic the policy study's
  reason for FCFS on ×16 (CPU latency under FR-FCFS, `deps/sdram_ctrl/docs/policy_study.md` §6.1) does not
  hold. The reset value stays as published (v1.0); firmware that streams on ×16 should set CONTROL.SCHED = 1.
- **The address map matters mostly under FCFS**: bank-row-column costs FCFS 35 % of its stream rate on ×16
  and 47–51 % on ×32; FR-FCFS recovers almost all of it by reordering (within 5 %). Under FR-FCFS the page
  policy changes the rate by under 1 %; under FCFS by up to 5 % on ×16 and 12–19 % on ×32, where closed pages
  are the fastest with the bank XOR and bank-row-column maps (not investigated further). FCFS on ×32 is the
  setting most sensitive to the controller's latency: the Phase 12 scheduler redesign for 125 MHz
  (`deps/sdram_ctrl/docs/bug_postmortem.md` #8) added two cycles to a request's first command, and with
  bank-row-column its rate fell from 109,367 to 58,527 frames/s (open page), while every shipped setting moved
  by under 1 %: with slightly later answers the DMA's reads and writes arrive more finely interleaved, and in
  that map they fall in different rows of one bank (read-write turns and row conflicts both doubled).
- **Interference.** "DMA loss" compares the stream with and without the CPU's accesses; the CPU's polling loop
  also re-arms the DMA later when it is busy, so the figure is the whole program's slowdown, not memory
  contention alone (it is even negative once).
- **The Kalman batch is compute-bound**: the same cycles per step from SDRAM as from the data RAM.
- **Controller fix #7** (`deps/sdram_ctrl/docs/bug_postmortem.md`): the first run of these benchmarks showed
  page policy having no effect and no row conflicts at all. The cause was in the controller: under Verilator
  (the SoC's simulator) the per-bank row ages never cleared, so once 15,000 cycles had passed every row was
  closed by the tRAS max guard as soon as allowed. Data was always correct. After the fix the whole block
  regression and every SoC suite with the controller were rerun; all figures in this document are after it.

## 10. On the FPGA (Phase 12)

Wrapper `fpga/vivado/fpga_top_sdram.sv` (`fpga_top.sv` unchanged, so every earlier build keeps its meaning),
pin constraints `fpga/vivado/constraints_sdram.xdc`; build with `fpga/run_cores.sh v2m_sdram v2m_sdram32`,
tables from `scripts/fpga_sdram.py` into `results/fpga_sdram.md` (Kintex-7 xc7k325tffg900-2, clk_cpu 125 MHz,
clk_dsp 200 MHz, post-route).

- **Clocking.** Every SDRAM pin is launched from and DQ captured into a flop in the pin's I/O block on the rising
  edge of clk_cpu. The device clock is a third MMCM output at 202.5 degrees (4.5 ns), forwarded through an ODDR.
  The forwarded clock's path to its pin is about 2 ns longer than a data pin's, so at the pins the device edge is
  about 6.5 ns after the launch, which is what the controller's Micron simulation uses (postmortem T18).
- **Board assumption.** No board exists: every trace, clock included, is taken as matched at 0.5 ns. The data
  sheet's setup / hold (1.5 / 0.8 ns) are output delays; read data valid 0.5 + 5.4 + 0.5 ns after the forwarded
  edge and held 0.5 + 3.0 + 0.5 ns are input delays, with a multicycle path of 2 (capture on the second
  clk_cpu edge, as the controller's read pipeline expects).

| Build | clk_cpu WNS | Out setup / hold | DQ in setup / hold | Flops in I/O blocks | LUT / FF over v2.1 |
| --- | ---: | --- | --- | ---: | --- |
| v2.1 (`d_125_200_v2m_kf`) | +0.099 ns | | | | |
| v2.2 ×16 | +0.125 ns | +2.113 / +0.572 ns | +1.117 / +1.382 ns | 69 / 69 | +14,557 / +8,160 |
| v2.2 ×32 | +0.128 ns | +2.120 / +0.557 ns | +1.072 / +1.388 ns | 119 / 119 | +12,043 / +6,145 |

clk_dsp meets with +0.365 / +0.339 ns. The controller inside the SoC is 13,885 LUT / 7,834 FF (×16; alone, out of
context, 13,772 / 7,945) and 11,375 / 5,753 (×32). It runs on clk_cpu only: 232 clock-crossing endpoints, 0 unsafe,
the same as v2.1. The slowest clk_cpu path is in axi4_dma on ×16 and in kf_accel on ×32, not in the controller.

Two builds before this one failed; their reports are in `results/core_v2m_sdram/fpga_history/`:

1. The single-cycle scheduler missed clk_cpu by 27.6 ns (controller `bug_postmortem.md` #8: redesigned as three
   stages). The same build had the device clock at 292.5 degrees, the simulation's 6.5 ns taken directly, and
   failed the DQ input setup by 0.883 ns and the output hold.
2. The three-stage scheduler, still at 292.5 degrees: the logic missed by 0.043 ns on three kf_accel paths
   (placement noise: v2.1 had +0.099 ns there and both final builds pass), the DQ input setup still failed by
   0.883 ns, and only 53 of 69 pin flops went into I/O blocks: the per-pin data-bus enable was stored active high,
   so an inverter sat between it and the output buffer's active-low T pin, and the flop stayed in the fabric.
   Fix: phase 202.5 degrees (the input setup moved by exactly the 2 ns) and the enable stored active low
   (`dq_oe_n_q` in `deps/sdram_ctrl/rtl/sdram_phy.sv`).
