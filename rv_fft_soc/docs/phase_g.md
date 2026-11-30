# Phase G: the SoC on the RV32IMC_Zicsr v2.0 core

Project 4 (the RV32IMC + Zicsr core) ends by moving this SoC onto the new
core. This file records what changed, why, the alternatives, how to
reproduce every number, and the results. Every number below is in a results
file named next to it.

## 1. What changed

| Piece | Change | File |
| --- | --- | --- |
| Core configuration | `soc_top` parameters `PRECISE`, `EN_M`, `EN_C` (default 0, 0, 0: the v1.0 SoC, bit for bit) | `rtl/soc_top.sv` |
| Bus errors | the bridge's `err_valid` drives the core's new `mmio_err` input | `rtl/soc_top.sv`, `tb/tb_cpu_bus.sv` |
| Interrupts | new slave 5, `axil_clint` (`msip`, `mtimecmp`, `mtime`) at `0x8006_0000`, only when `PRECISE = 1` | `rtl/axil_clint.sv`, `docs/memory_map.md` §9 |
| Firmware | `-march` and `-DTRAPS` per core; trap vector, default handler, end-of-run loop | `sw/build_fw.py`, `sw/crt0.S`, `sw/lib/soc_rt.c` |
| Tests that provoke bus errors | accesses through `bus_probe.h` (32-bit, rd cleared), trap record checked | `sw/include/bus_probe.h`, `sw/tests/bus_test.c`, `neg_*.c` |
| New tests | `tb_axil_clint` (unit, 5 seeds, 4 mutants); `soc_irq` (FFT under interrupts, 7 clock ratios) | `tb/unit/tb_axil_clint.sv`, `sw/tests/fft_irq_n256.c` |
| Scripts | `SOC_CORE=v1|v2|v2m|v2mc` selects the core everywhere; non-v1 results go to `results/core_<name>/` | `scripts/soclib.py`, `scripts/run_system.py`, `scripts/bench_speedup.py` |

## 2. Design choices

**Keep v1 reachable and unchanged (no silent behaviour change).**
The published v1.0 numbers (370× at N = 256, 149/149 system runs, the FPGA
results) were measured on the v1.1 core. The defaults of every new parameter
reproduce that SoC exactly: the v2.0 core in `TRAP_MODE "halt"` is
cycle-identical to v1.1 (RV32IMC_Zicsr regression), the CLINT is not instantiated,
and every v1 firmware image is byte-identical to the one before this phase
(checked with `cmp` for `bus_test` and the three negative tests, whose
sources changed). *Alternative:* switch the SoC to the new core outright.
That is simpler, but it makes the old numbers unreproducible and leaves
nothing to compare the new ones against.

**One switch, `SOC_CORE`, read by every script.** The core parameters, the
firmware ISA, the build directory and the results directory all follow from
it, so a v2 run can never be mixed with v1 firmware or overwrite v1 results.
*Alternative:* a `--core` option on each script. Several scripts import each
other (`run_system` imports `build_fw`, `bench_speedup` imports both), so
one environment variable read in one place (`soclib.CORES`) is harder to
get out of step.

**Bus errors trap, through the existing bridge signal.** `mmio2axil`
already registered `err_valid` in its DONE cycle, the same cycle as
`mmio_ready`, which is exactly when the core samples `mmio_err`. So the
wiring is one connection and the bridge is unchanged (its unit bench and
mutants still apply). *Alternative:* keep "an error read returns 0" on the
new core too. That hides bus errors from software, which is what the
plan's precise-trap work exists to fix.

**The CLINT is a separate slave with the standard layout, at `0x8006_0000`.**
Standard offsets (`msip` 0x0, `mtimecmp` 0x4000, `mtime` 0xBFF8) let
off-the-shelf RISC-V firmware find it. It is not folded into `axil_timer`,
which has its own published register map and unit tests. It runs on
clk_cpu, because the SoC has no low-power mode needing an always-on clock.
`0x8005_0000` stays unmapped, because `bus_test` relies on that address
being a DECERR on every core.

**Tests that cause bus errors use 32-bit probe instructions.** The trap
handler must resume after the faulting access, so it must know the length
of the instruction. The instruction RAM cannot be read by a load (it is a
separate memory), and with the C extension the compiler may emit a 16-bit
`c.sw`. Every access that may fault is therefore an inline `lw`/`sw` under
`.option norvc`, and the handler always adds 4. The read probe clears its
destination first: a faulting load does not write `rd`, so the value is 0,
exactly what v1 returns for an error read, and every existing check of
those tests holds unchanged on every core. *Alternative:* decode the
length from `mepc` through a debug read port. That needs new RTL for a
test-only purpose.

**End of run on a precise core: TEST signature, then `j .`.** ECALL traps
on a precise core instead of halting, so `crt0.S` writes the signature
(which is what both benches end on), disables interrupts and spins. This
is the same convention as RV32IMC_Zicsr's own firmware.

## 3. How to reproduce

```
source ../tools_env.sh
python3 scripts/run_unit.py                          # 206/206 (201 + 5 CLINT runs)
python3 scripts/mutation_check.py                    # 23/23 mutants (19 + 4 CLINT)
for s in cpu_bus soc soc_sizes soc_reset soc_neg; do python3 scripts/run_system.py --suite $s; done   # v1: 149/149
for c in v2 v2m v2mc; do
  for s in cpu_bus soc soc_sizes soc_reset soc_neg soc_irq; do SOC_CORE=$c python3 scripts/run_system.py --suite $s; done
  SOC_CORE=$c python3 scripts/bench_speedup.py
done
```

## 4. Results

**Regression.** v1: 201/201 unit and 149/149 system runs, unchanged.
v2, v2m, v2mc: 149/149 system runs each, plus `soc_irq` 7/7 each.
`tb_axil_clint`: 5/5 seeds, with 4 mutants (late compare, partial strobes
accepted, read-only MTIME_HI, MSIP set at reset), all detected
(`results/mutation.json`).

**Interrupts under load** (`soc_irq`, v2m, `dsp_faster`): 1,481 timer and
185 software interrupts during four back-to-back FFT frames, every result
word correct, and the exactly-once counters equal (AR / AW / W handshakes =
MMIO loads / stores) at all seven clock ratios. So no interrupt was ever
taken on an instruction whose MMIO access had started.

**Accelerator speedup over software on the same core** (`dsp_faster`
ratio; `results/bench/speedup.json` for v1, `results/core_<name>/bench/`
for the others):

| N | v1 (RV32I) | v2m (RV32IM) | v2mc (RV32IMC) |
| ---: | ---: | ---: | ---: |
| 64 | 234.5× | 32.2× | 26.4× |
| 256 | **370.1×** | **47.6×** | **36.9×** |
| 1024 | 495.1× | 59.4× | 49.0× |

| N = 256, clk_cpu cycles per frame | v1 | v2m | v2mc |
| --- | ---: | ---: | ---: |
| software FFT | 2,708,315 | 348,248 | 297,264 |
| accelerated (push + pop) | 7,318 | 7,316 | 8,065 |

What it means:

1. **The v1.0 headline compared against a core without a multiplier.**
   Every product of the software FFT went through libgcc's `__muldi3`. With
   the M extension the software is 7.8× faster, and the honest speedup at
   N = 256 is **48×**, not 370×. The plan predicted this (§5.3); this is the
   number to lead with from now on, with the RV32I figure as the
   like-for-like comparison with v1.0.
2. **The accelerated side is unchanged on v2m** (7,316 vs 7,318 cycles):
   it is bounded by MMIO round trips, not by the core. That is Project 5's
   target: a DMA engine removes the CPU from the data path.
3. **The C extension slows the accelerated loop by 10 %** (8,065 vs 7,316
   cycles), while it speeds up the software FFT by 15 %. With C, a 32-bit
   instruction that straddles two words costs the fetch unit a fill cycle,
   and the push / pop loop is short and MMIO-bound, so there are no I-cache
   misses for denser code to save. The RV32I I-cache study
   (`deps/rv32imc_zicsr/docs/icache_study.md` §4) found the same effect at large
   cache sizes.

## 5. Timing closure on the new cores (Project 4 Phase H)

`fpga/run_cores.sh` implements the SoC with each core at the published
d_125_200 point (clk_cpu 125 MHz, clk_dsp 200 MHz, `xc7k325tffg900-2`), with
that core's build of `fft_tone_n256` as the RAM image. `fpga_top` takes
the core parameters (`PRECISE`, `EN_M`, `EN_C`), and `run_vivado.tcl` reads
`axil_clint.sv`. With the defaults it builds the v1.0 SoC exactly as before.
Both v2m and v2mc meet timing in both domains. WNS, LUT cells, FF and DSP
per core are in the per-core table of `docs/results.md`, generated by
`scripts/parse_metrics.py` from `fpga/out/d_125_200_<core>/summary.txt`. The
4 extra DSPs are the core's multiplier. The CDC structure is unchanged:
the CLINT and the bus-error path are in clk_cpu.
