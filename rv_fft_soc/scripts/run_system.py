#!/usr/bin/env python3
"""System-level runs: firmware and legacy programs on the CPU and SoC benches.

    python3 scripts/run_system.py --suite <suite> [--only substr,...] [--jobs 4]

Suites
  cpu_bus    Phase 4: tb_cpu_bus (core + bridge + interconnect + timer + SPI)
  soc        Phase 7: every FFT firmware test (N = 256) and the SPI program on
             tb_soc at six clock ratios
  soc_sizes  N = 64 and N = 1024 at three ratios (+ N = 1024 at clk_dsp 10x
             slower, the watchdog-margin case)
  soc_reset  both reset release orders
  soc_neg    deadlock negative tests (architecture.md 6)
  soc_irq    precise-mode cores only (SOC_CORE=v2*): the FFT test with CLINT
             timer and software interrupts every 150 cycles, at every ratio
  soc_dma    DMA cores only (SOC_CORE=v2m_dma*): every FFT test, N = 256, with
             the DMA moving the samples, polling and interrupt-driven, at every ratio
  soc_dma_sizes  the same at N = 64 and 1024, four ratios
  soc_dma_coh  the coherency check: N = 64 polling tests, expected to fail on
             SOC_CORE=v2m_dma_nocoh (no snoop, no fence) and pass otherwise
  soc_dma_pair the deadlock pair: RX depth 16, N = 1024, programmed I/O (must
             stall), DMA (must pass), DMA armed MM2S first (must recover)
  faults_dma the DMA faults (dropped WLAST, a re-issued burst) and the RX FIFO
             CDC faults with DMA firmware (scripts/fault_campaign.py tabulates)
  soc_dma_stream 16 frames back to back (double-buffered NEXT registers), with
             and without |X|^2 post-processing overlapped, N = 64 and 256
  soc_kf     kf_accel cores only (SOC_CORE=v2m_kf; docs/kf_integration.md): its
             registers, 200 open-loop steps bit-exact against kf_fixed.py (polled
             and interrupt-driven), and the closed cart-pole loop with the plant,
             each at three clock ratios; every loop's plant log is then checked by
             scripts/kf_check_loop.py (plant, every actuator word, control cost); the
             DMA batch mode at three ratios; the fixed-point C (bit-exact) and soft-float
             software baselines at the implemented clocks
  faults_kf  v2.1 defects (SOC_CORE=v2m_kf): one text change each in kf_subsys, soc_top, the
             DMA's TARGET bit or the plant; the kf test named with it (or its loop check)
             must fail
  soc_kf_metrics  Phase 10 (SOC_CORE=v2m_kf): the closed loop on five noise seeds (each
             checked by kf_check_loop.py) and paced by the CLINT timer at 625 / 800 /
             1000 / 1250 clk_cpu cycles per sample (missed deadlines, tick-to-actuator latency)
  soc_sdram  Project 7 (SOC_CORE=v2m_sdram; docs/sdram_integration.md): the SDRAM controller
             behind the crossbar, x16 / -6A and x32 / -7E, at 125 / 200 MHz: INIT_DONE, the
             registers, the window, an address walk and range errors; the FFT with samples
             and / or results in SDRAM through the DMA, with the controller's counters;
             CPU accesses while the DMA streams (watchdog margin >= 4x checked); DECERR and
             SLVERR DMA bursts and recovery
  soc_sdram_bench  Project 7 benchmarks and memory tests (plan section 6; scripts/sdram_bench.py),
             x16 and x32 at 125 / 200 MHz: 16 FFT frames streamed with every buffer in SDRAM and,
             as the baseline on the same build, Project 5's stream test from the data RAM; the
             policy sweep in firmware (scheduler x page x map); CPU path latency and interference
             per scheduler; March C- through the window; a 2,000-step Kalman batch from SDRAM and
             Project 6's 200-step batch from the data RAM; an ADDR_MAP write while busy (ignored,
             ERR_LOCKED)
  faults     fault injection: the double-issue bridge, and the RX FIFO core
             replaced by Project 1's broken_binary_cdc / broken_sync_cdc with
             the per-bit skew model (the correct skewed_gray_cdc is the
             control and must pass); scripts/fault_campaign.py tabulates which
             layer caught each fault
Each run writes an rtl-regression-v1 record to results/system/; "detect" rows
pass when the bench fails. Summary: results/system_<suite>_summary.json.
"""

import argparse
import concurrent.futures as cf
import pathlib
import subprocess
import sys
import time

import soclib

sys.path.insert(0, str(soclib.ROOT / "sw"))
import build_fw  # noqa: E402

ROOT = soclib.ROOT

RATIOS = {  # (t_cpu, t_dsp) in ps
    "dsp_faster": (10000, 5000),      # clk_dsp 2x clk_cpu
    "cpu_faster": (7000, 13000),      # clk_cpu 1.86x clk_dsp
    "near_equal": (10000, 10050),     # 100 MHz vs 99.5 MHz
    "dsp_10x_slower": (10000, 100000),
    "dsp_10x_faster": (100000, 10000),
    "prime": (7519, 27027),           # 133 MHz vs 37 MHz
    "fpga_125_200": (8000, 5000),     # the implemented clocks (Phase 10, fpga/out/d_125_200)
}
FFT_TESTS = ["impulse", "tone", "two_tone", "random", "near_overflow", "back_to_back", "early_tlast", "autoscale"]
FAULT_FILES = ["deps/async_fifo/fault_injection/broken_binary_cdc.sv",
               "deps/async_fifo/fault_injection/broken_sync_cdc.sv",
               "deps/async_fifo/fault_injection/skewed_gray_cdc.sv", "deps/async_fifo/tb/tb_fault_injector.sv",
               "fault_injection/axis_fault_fifo.sv"]
FIFO_FAULTS = {0: "broken_binary_cdc", 1: "broken_sync_cdc", 2: "skewed_gray_cdc"}

# Project 5 DMA faults: rtl/axi4_dma.sv with one defect, made by text substitution (each must apply once)
DMA_FAULTS = {
    # WLAST missing on one write burst in four (bursts whose address has bits [7:6] = 10)
    "dma_drop_wlast": [("  assign m_axi_wlast   = (ws_left == 9'd1);",
                        "  assign m_axi_wlast   = (ws_left == 9'd1) && (ws_baddr[7:6] != 2'b10);")],
    # MM2S issues the burst at word 32 of each transfer twice (the address does not advance once)
    "dma_reissue": [("  logic        ar_last_r;            // the AR on the bus is the last burst of its transfer",
                     "  logic        ar_last_r;            // the AR on the bus is the last burst of its transfer\n"
                     "  logic        fi_done;              // FAULT: the burst was re-issued once in this transfer"),
                    ("        mi_addr <= mi_addr + {21'b0, mi_beats, 2'b00};\n        mi_left <= mi_left - 32'(mi_beats);",
                     "        if ((len_r[0] - mi_left) == 32'd32 && !fi_done) fi_done <= 1'b1;\n"
                     "        else begin\n"
                     "        mi_addr <= mi_addr + {21'b0, mi_beats, 2'b00};\n        mi_left <= mi_left - 32'(mi_beats);\n"
                     "        end"),
                    ("        mi_active <= 1'b1; mi_addr <= m_ga; mi_left <= m_gl; mi_bl <= bl_eff[0];",
                     "        mi_active <= 1'b1; mi_addr <= m_ga; mi_left <= m_gl; mi_bl <= bl_eff[0]; fi_done <= 1'b0;")],
}


# Project 6 (v2.1) defects: name -> (file, [(old, new)], program, extra plusargs); each must be detected
KF_FAULTS = {
    "kf_tlast_ungated": ("rtl/kf_subsys.sv", [("assign kin_tlast  = !tf_empty && tf_head[32];",
                                               "assign kin_tlast  = tf_head[32];")], "kf_open_loop", {}),
    "kf_irq_unrouted": ("rtl/soc_top.sv", [(".src({irq_kf, irq_dma_err, irq_s2mm, irq_mm2s})",
                                            ".src({1'b0, irq_dma_err, irq_s2mm, irq_mm2s})")], "kf_open_loop",
                        {"max_cycles": 400000}),
    # The level overrides under DMA are redundant with the router (the deselected port sees TREADY / TVALID 0, so
    # FREE / LEVEL read 0 anyway): removing them is an equivalent mutant (docs/kf_findings.md K5). Inverting the
    # select is observable: the PIO port then reports no space (TX) or no words (RX) in PIO mode.
    "kf_tx_level_inverted": ("rtl/kf_subsys.sv", [("wr_level(dma_sel ? (AW + 1)'(FIFO_DEPTH) : tf_count)",
                                                   "wr_level(dma_sel ? tf_count : (AW + 1)'(FIFO_DEPTH))")], "kf_regs", {}),
    "kf_rx_level_inverted": ("rtl/kf_subsys.sv", [("rd_level(dma_sel ? '0 : rf_count)",
                                                   "rd_level(dma_sel ? rf_count : '0)")], "kf_regs", {}),
    "dma_target_not_stored": ("rtl/axi4_dma.sv", [("if (EN_TARGET != 0) mode_target <= wr_data[2];", ";")],
                              "kf_batch", {"max_cycles": 400000}),
    "plant_rk4_weight": ("tb/plant_io.sv", [("(k1[i] + 2.0 * k2[i] + 2.0 * k3[i] + k4[i])",
                                             "(k1[i] + 2.0 * k2[i] + k3[i] + k4[i])")], "kf_loop", {}),
    "plant_sensor_trunc": ("tb/plant_io.sv", [("if (d > 0.5 || (d == 0.5 && (q % 2 != 0))) q = q + 1;", ";")],
                           "kf_loop", {}),
}


def entry(suite, bench, prog, ratio=None, params=None, plus=None, expect="pass", fault=None, defines=None,
          extra=None):
    p = dict(plus or {})
    if ratio:
        p.update(t_cpu=RATIOS[ratio][0], t_dsp=RATIOS[ratio][1])
    p.setdefault("seed", 1)
    return {"suite": suite, "bench": bench, "prog": prog, "params": params or {}, "plus": p, "expect": expect,
            "fault": fault, "defines": defines or {}, "extra": extra or [], "ratio": ratio}


TESTS = {
    "bus_test": entry("cpu_bus", "tb_cpu_bus", "fw:tests/bus_test"),
    "spi_loopback_legacy": entry("cpu_bus", "tb_cpu_bus", "asm:spi_loopback"),
    "bus_test_double_issue": entry("cpu_bus", "tb_cpu_bus", "fw:tests/bus_test", expect="detect",
                                   fault="double_issue", plus={"max_cycles": 300000}),
    "spi_loopback_double_issue": entry("cpu_bus", "tb_cpu_bus", "asm:spi_loopback", expect="detect",
                                       fault="double_issue", plus={"max_cycles": 300000}),
}
for r in RATIOS:
    for ft in FFT_TESTS:
        TESTS[f"fft_{ft}_n256@{r}"] = entry("soc", "tb_soc", f"fw:tests/gen/fft_{ft}_n256", r)
    TESTS[f"spi_legacy@{r}"] = entry("soc", "tb_soc", "fw:tests/bus_spi", r)
for log2n in (6, 10):
    n = 1 << log2n
    for r in ("dsp_faster", "cpu_faster", "near_equal", "dsp_10x_slower"):
        for ft in FFT_TESTS:
            TESTS[f"fft_{ft}_n{n}@{r}"] = entry("soc_sizes", "tb_soc", f"fw:tests/gen/fft_{ft}_n{n}", r,
                                                params={"LOG2_N": log2n})
for order in ("cpu_first", "dsp_first"):
    for r in ("dsp_faster", "cpu_faster"):
        TESTS[f"fft_impulse_n256_{order}@{r}"] = entry("soc_reset", "tb_soc", "fw:tests/gen/fft_impulse_n256", r,
                                                       plus={"rst_order": order})
        TESTS[f"spi_legacy_{order}@{r}"] = entry("soc_reset", "tb_soc", "fw:tests/bus_spi", r,
                                                 plus={"rst_order": order})
for r in ("dsp_faster", "cpu_faster", "dsp_10x_slower"):
    TESTS[f"neg_push_no_pop_n256@{r}"] = entry("soc_neg", "tb_soc", "fw:tests/neg_push_no_pop", r)
    TESTS[f"neg_incomplete_frame_n256@{r}"] = entry("soc_neg", "tb_soc", "fw:tests/neg_incomplete_frame", r)
    TESTS[f"neg_small_rx_n256_rx64@{r}"] = entry("soc_neg", "tb_soc", "fw:tests/neg_small_rx", r,
                                                 params={"RX_ADDR_W": 6, "ALLOW_SMALL_RX": 1})
TESTS["neg_push_no_pop_n64@dsp_faster"] = entry("soc_neg", "tb_soc", "fw:tests/neg_push_no_pop", "dsp_faster",
                                                params={"LOG2_N": 6})
# Project 4 Phase G: interrupts during FFT streaming (precise-mode cores only: they have the CLINT)
if soclib.CORES[soclib.CORE]["traps"]:
    for r in RATIOS:
        TESTS[f"fft_irq_n256@{r}"] = entry("soc_irq", "tb_soc", "fw:tests/fft_irq_n256", r)
# Project 5: the FFT tests with the DMA moving the samples (DMA cores only: SOC_CORE=v2m_dma*)
if soclib.CORES[soclib.CORE].get("dma"):
    for mode in ("poll", "irq"):
        for r in RATIOS:
            for ft in FFT_TESTS:
                TESTS[f"dma_{mode}_{ft}_n256@{r}"] = entry("soc_dma", "tb_soc", f"fw:tests/gen_dma/dma_{mode}_{ft}_n256", r)
        for log2n in (6, 10):
            n = 1 << log2n
            for r in ("dsp_faster", "cpu_faster", "near_equal", "dsp_10x_slower"):
                for ft in FFT_TESTS:
                    TESTS[f"dma_{mode}_{ft}_n{n}@{r}"] = entry("soc_dma_sizes", "tb_soc",
                                                               f"fw:tests/gen_dma/dma_{mode}_{ft}_n{n}", r,
                                                               params={"LOG2_N": log2n})
    # coherency: the buffer must be re-read with lines still cached for a stale read to show: N = 64
    # (the 64-word result buffer fits the 64-line D-cache). With the snoop or the software fence
    # this must pass; on the build with neither (v2m_dma_nocoh) it must fail.
    for ft in ("random", "back_to_back"):
        for r in ("dsp_faster", "cpu_faster"):
            TESTS[f"dma_coherency_{ft}_n64@{r}"] = entry(
                "soc_dma_coh", "tb_soc", f"fw:tests/gen_dma/dma_poll_{ft}_n64", r, params={"LOG2_N": 6},
                expect="detect" if soclib.CORE == "v2m_dma_nocoh" else "pass")
    # Phase 7 deadlock pair (dma_design.md section 6, docs/v2_findings.md P10). The plan's pair (one
    # PIO frame with RX depth 16 at N = 1024 must stall) cannot hold for this FFT: it holds about 2N
    # beats with its output blocked (v1.0 finding upstream_notes N6), so one frame always fits. The
    # pair that separates the two: with RX depth 16, programmed I/O pushing frames without popping
    # stalls on the watchdog after about TX + 2N + RX beats, while the DMA streams 16 frames through
    # the same 16-deep FIFO. The single-frame runs at N = 1024 stay, PIO's outcome recorded.
    small = {"RX_ADDR_W": 4, "ALLOW_SMALL_RX": 1}
    for r in ("dsp_faster", "cpu_faster", "dsp_10x_slower"):
        TESTS[f"pair_pio_push_no_pop_rx16_n256@{r}"] = entry("soc_dma_pair", "tb_soc", "fw:tests/neg_push_no_pop", r,
                                                             params=small)
        TESTS[f"pair_dma_stream_rx16_n256@{r}"] = entry("soc_dma_pair", "tb_soc",
                                                        "fw:tests/gen_dma/dma_stream_stream_n256", r, params=small)
        TESTS[f"pair_pio_rx16_n1024@{r}"] = entry("soc_dma_pair", "tb_soc", "fw:tests/neg_small_rx", r,
                                                  params={"LOG2_N": 10, **small})
        TESTS[f"pair_dma_rx16_n1024@{r}"] = entry("soc_dma_pair", "tb_soc", "fw:tests/gen_dma/dma_poll_random_n1024", r,
                                                  params={"LOG2_N": 10, **small})
        TESTS[f"pair_dma_wrong_order_rx16_n1024@{r}"] = entry("soc_dma_pair", "tb_soc",
                                                              "fw:tests/gen_dma/dma_order_random_n1024", r,
                                                              params={"LOG2_N": 10, **small})
    # Phase 7 fault campaign in DMA mode: the two DMA faults, and v1.0's RX FIFO CDC faults re-run
    # (the correct skewed_gray_cdc is the control and must pass)
    for fault in DMA_FAULTS:
        for r in ("dsp_faster", "cpu_faster"):
            for ft in ("random", "back_to_back"):
                TESTS[f"fault_{fault}_{ft}@{r}"] = entry("faults_dma", "tb_soc", f"fw:tests/gen_dma/dma_poll_{ft}_n256",
                                                         r, expect="detect", fault=fault, plus={"max_cycles": 400000})
    for kind, kname in FIFO_FAULTS.items():
        for r in ("dsp_faster", "cpu_faster", "dsp_10x_slower"):
            for seed in (1, 2, 3):
                TESTS[f"fault_dma_{kname}_random_skew3000_s{seed}@{r}"] = entry(
                    "faults_dma", "tb_soc", "fw:tests/gen_dma/dma_poll_random_n256", r,
                    plus={"SKEW_PS": 3000, "seed": seed, "max_cycles": 400000},
                    expect="pass" if kind == 2 else "detect", defines={"SOC_RX_FIFO_FAULT": kind}, extra=FAULT_FILES)
    # Phase 6: 16 frames back to back, with and without |X|^2 work overlapped (N = 64 and 256)
    for mode in ("stream", "overlap"):
        for r in RATIOS:
            TESTS[f"dma_{mode}_n256@{r}"] = entry("soc_dma_stream", "tb_soc", f"fw:tests/gen_dma/dma_{mode}_stream_n256", r)
        for r in ("dsp_faster", "cpu_faster", "near_equal", "dsp_10x_slower"):
            TESTS[f"dma_{mode}_n64@{r}"] = entry("soc_dma_stream", "tb_soc", f"fw:tests/gen_dma/dma_{mode}_stream_n64", r,
                                                 params={"LOG2_N": 6})
# Project 6: kf_accel in the SoC (SOC_CORE=v2m_kf only). The loops' plant logs go next to the records.
if soclib.CORES[soclib.CORE].get("kf"):
    KF_NOISE = str(ROOT / "sw" / "vectors" / "kf_plant_noise.txt")
    for r in ("fpga_125_200", "dsp_faster", "cpu_faster"):
        TESTS[f"kf_regs@{r}"] = entry("soc_kf", "tb_soc", "fw:tests/kf/kf_regs", r)
        TESTS[f"kf_open_loop@{r}"] = entry("soc_kf", "tb_soc", "fw:tests/kf/kf_open_loop", r)
        TESTS[f"kf_loop@{r}"] = entry("soc_kf", "tb_soc", "fw:tests/kf/kf_loop", r, plus={
            "plant_noise": KF_NOISE, "plant_log": str(soclib.RESULTS / "system" / f"kf_loop@{r}.plant.log")})
        TESTS[f"kf_loop@{r}"]["post"] = "kf_check_loop"
        TESTS[f"kf_batch@{r}"] = entry("soc_kf", "tb_soc", "fw:tests/kf/kf_batch", r)
    for fname, (_, _, prog, extra) in KF_FAULTS.items():
        n = f"fault_{fname}@fpga_125_200"
        plus = {"plant_noise": KF_NOISE, **extra}
        if prog == "kf_loop":
            plus["plant_log"] = str(soclib.RESULTS / "system" / f"{n}.plant.log")
        TESTS[n] = entry("faults_kf", "tb_soc", f"fw:tests/kf/{prog}", "fpga_125_200", plus=plus, expect="detect",
                         fault=fname)
        if prog == "kf_loop":
            TESTS[n]["post"] = "kf_check_loop"
    # Phase 10 metrics: the closed loop on five noise seeds, and paced by the CLINT timer at four periods
    for ns in (7, 11, 13, 17, 19):
        n = f"kf_loop_s{ns}@fpga_125_200"
        TESTS[n] = entry("soc_kf_metrics", "tb_soc", "fw:tests/kf/kf_loop", "fpga_125_200", plus={
            "plant_noise": str(ROOT / "sw" / "vectors" / f"kf_plant_noise_s{ns}.txt"),
            "plant_log": str(soclib.RESULTS / "system" / f"{n}.plant.log")})
        TESTS[n]["post"] = "kf_check_loop"
    for per in (625, 800, 1000, 1250):
        TESTS[f"kf_paced_p{per}@fpga_125_200"] = entry("soc_kf_metrics", "tb_soc", f"fw:tests/kf/kf_paced_p{per}",
                                                       "fpga_125_200", plus={"plant_noise": KF_NOISE})
    n = "kf_loop_sw@fpga_125_200"           # the same loop with the filter in software (a long run)
    TESTS[n] = entry("soc_kf_metrics", "tb_soc", "fw:tests/kf/kf_loop_sw", "fpga_125_200", plus={
        "plant_noise": KF_NOISE, "plant_log": str(soclib.RESULTS / "system" / f"{n}.plant.log"),
        "max_cycles": 60000000})
    TESTS[n]["post"] = "kf_check_loop"
    # the software baselines (Phase 9): long runs, at the implemented clocks only
    for t in ("kf_sw_fixed", "kf_sw_double"):
        TESTS[f"{t}@fpga_125_200"] = entry("soc_kf", "tb_soc", f"fw:tests/kf/{t}", "fpga_125_200",
                                           plus={"max_cycles": 40000000})
# Project 7: the SDRAM controller behind the crossbar (SOC_CORE=v2m_sdram only; docs/sdram_integration.md 5).
# x16 with a -6A part and x32 with -7E parts; clk_cpu at 125 MHz, the frequency the controller's timing and
# refresh interval are counted in (at 100 MHz its refresh would come 25 % late in time).
SDRAM_BUILDS = {"x16": {}, "x32": {"SDRAM_DQ": 32, "SDRAM_GRADE": '"7E"'}}
SDRAM_TESTS = ["sdram_basic", "sdram_fft_s2r", "sdram_fft_r2s", "sdram_fft_s2s", "sdram_contend", "sdram_err"]
SDRAM_BENCH = ["sdram_stream", "sdram_policy", "sdram_interf", "sdram_march", "sdram_kf_batch", "sdram_locked"]
if soclib.CORES[soclib.CORE].get("sdram"):
    for w, prm in SDRAM_BUILDS.items():
        for t in SDRAM_TESTS:
            TESTS[f"{t}_{w}@fpga_125_200"] = entry("soc_sdram", "tb_soc", f"fw:tests/sdram/{t}", "fpga_125_200",
                                                  params=prm)
        # the interconnect watchdog must stay >= 4x the longest CPU access measured under DMA load (sec. 3)
        TESTS[f"sdram_contend_{w}@fpga_125_200"]["post"] = "wdt_margin"
        for t in SDRAM_BENCH:
            TESTS[f"{t}_{w}@fpga_125_200"] = entry("soc_sdram_bench", "tb_soc", f"fw:tests/sdram/{t}", "fpga_125_200",
                                                  params=prm, plus={"max_cycles": 20000000})
        # CPU accesses under DMA load again: the same watchdog margin rule
        TESTS[f"sdram_interf_{w}@fpga_125_200"]["post"] = "wdt_margin"
        # the data-RAM baselines, on the same build (crossbar in the path, SDRAM idle)
        for name, prog in (("base_dma_stream_n256", "tests/gen_dma/dma_stream_stream_n256"),
                           ("base_kf_batch", "tests/kf/kf_batch")):
            TESTS[f"{name}_{w}@fpga_125_200"] = entry("soc_sdram_bench", "tb_soc", f"fw:{prog}", "fpga_125_200",
                                                      params=prm)
for r in ("dsp_faster", "cpu_faster"):
    TESTS[f"fault_double_issue@{r}"] = entry("faults", "tb_soc", "fw:tests/gen/fft_random_n256", r,
                                             expect="detect", fault="double_issue", plus={"max_cycles": 400000})
for kind, kname in FIFO_FAULTS.items():
    for r in ("dsp_faster", "cpu_faster", "dsp_10x_slower"):
        for skew in (1000, 3000):
            for seed in (1, 2, 3):
                for ft in ("random", "back_to_back"):
                    TESTS[f"fault_{kname}_{ft}_skew{skew}_s{seed}@{r}"] = entry(
                        "faults", "tb_soc", f"fw:tests/gen/fft_{ft}_n256", r,
                        plus={"SKEW_PS": skew, "seed": seed, "max_cycles": 400000},
                        expect="pass" if kind == 2 else "detect", defines={"SOC_RX_FIFO_FAULT": kind},
                        extra=FAULT_FILES)


def program(spec):
    """-> plusargs dict for the program"""
    kind, name = spec.split(":", 1)
    if kind == "fw":
        s = build_fw.build(name)
        return {"hex": s["hex"], "dhex": s["data_hex"]}
    out = ROOT / "sw" / "build" / "legacy"
    out.mkdir(parents=True, exist_ok=True)
    src = ROOT / "deps" / "rv32imc_zicsr" / "tests" / "programs" / f"{name}.s"
    hexf, chk = out / f"{name}.hex", out / f"{name}.chk"
    subprocess.run([sys.executable, str(ROOT / "deps" / "rv32imc_zicsr" / "asm.py"), str(src), str(hexf)],
                   check=True, capture_output=True, stdin=subprocess.DEVNULL)
    lines = []
    for ln in src.with_suffix(".exp").read_text().splitlines():
        f = ln.split("#")[0].split()
        if f and f[0][0] in "xX":
            lines.append(f"0 {int(f[0][1:])} {int(f[1], 0) & 0xFFFFFFFF:08x}")
    chk.write_text("\n".join(lines) + "\n")
    return {"hex": str(hexf), "chk": str(chk)}


_built = {}


def dma_fault_src(name):
    src = (ROOT / "rtl" / "axi4_dma.sv").read_text()
    for old, new in DMA_FAULTS[name]:
        assert src.count(old) == 1, f"{name}: substitution does not apply once: {old[:60]}"
        src = src.replace(old, new)
    d = soclib.BUILD / "mut" / f"sys_{name}"
    d.mkdir(parents=True, exist_ok=True)
    (d / "axi4_dma.sv").write_text(src)
    return d / "axi4_dma.sv"


def bench_exe(t):
    key = (t["bench"], tuple(sorted(t["params"].items())), t["fault"], tuple(sorted(t["defines"].items())))
    if key in _built:
        return _built[key]
    # (a string parameter's quotes are left out of the directory name: make cannot handle them)
    tag = t["bench"] + "".join(f"_{k}{str(v).strip(chr(34))}" for k, v in sorted(t["params"].items()))
    overrides = {}
    if t["fault"] == "double_issue":
        src = (ROOT / "fault_injection" / "mmio2axil_double_issue.sv").read_text()
        d = soclib.BUILD / "mut" / "sys_double_issue"
        d.mkdir(parents=True, exist_ok=True)
        (d / "mmio2axil.sv").write_text(src.replace("module mmio2axil_double_issue", "module mmio2axil"))
        overrides = {"rtl/mmio2axil.sv": d / "mmio2axil.sv"}
        tag += "_double_issue"
    elif t["fault"] in DMA_FAULTS:
        overrides = {"rtl/axi4_dma.sv": dma_fault_src(t["fault"])}
        tag += "_" + t["fault"]
    elif t["fault"] in KF_FAULTS:
        f, subs, _, _ = KF_FAULTS[t["fault"]]
        src = (ROOT / f).read_text()
        for old, new in subs:
            assert src.count(old) == 1, f"{t['fault']}: substitution does not apply once: {old[:60]}"
            src = src.replace(old, new)
        d = soclib.BUILD / "mut" / f"sys_{t['fault']}"
        d.mkdir(parents=True, exist_ok=True)
        (d / pathlib.Path(f).name).write_text(src)
        overrides = {f: d / pathlib.Path(f).name}
        tag += "_" + t["fault"]
    for k, v in sorted(t["defines"].items()):
        tag += f"_{k}{v}"
    exe = soclib.build(t["bench"], t["params"], tag=tag, overrides=overrides, defines=t["defines"],
                       extra_files=t["extra"])
    _built[key] = exe
    return exe


def kf_post_check(rec, outdir):
    """scripts/kf_check_loop.py on a closed loop's plant log; a failed check fails the record"""
    import json
    plus = TESTS[rec["run_id"]]["plus"]
    out = outdir / f"{rec['run_id']}.loop.json"
    r = subprocess.run([sys.executable, str(ROOT / "scripts" / "kf_check_loop.py"), plus["plant_log"],
                        "--noise", plus["plant_noise"], "--json", str(out)],
                       capture_output=True, text=True)
    rec["loop_check"] = json.loads(out.read_text()) if out.exists() else {"error": r.stderr[-500:]}
    if r.returncode != 0:
        rec["first_failure"] = "kf_check_loop: " + ((r.stdout.strip().splitlines() or ["no output"]) + [""])[-2]
        if rec["expect"] == "detect":    # the defect got past the bench, but the loop check caught it
            rec["detected"] = True
            rec["result"] = "PASS"
        else:
            rec["result"] = "FAIL"
    (outdir / f"{rec['run_id']}.json").write_text(json.dumps(rec, indent=1) + "\n")
    return rec


def wdt_margin_check(rec, outdir):
    """docs/sdram_integration.md section 3: the longest MMIO stall of a run with the DMA streaming to SDRAM
    (a CPU access waiting at the crossbar and in the controller) times 4 must stay within WDT_CYCLES, the
    rule architecture.md 8 applies to the stream ports; a smaller margin fails the record"""
    import json
    wdt = TESTS[rec["run_id"]]["params"].get("WDT_CYCLES", 64 << 8)
    stall = rec["counts"].get("max_mmio_stall", 0)
    rec["wdt_margin"] = {"wdt_cycles": wdt, "max_mmio_stall": stall, "ratio": round(wdt / max(stall, 1), 1)}
    if 4 * stall > wdt:
        rec["first_failure"] = f"wdt margin: longest MMIO stall {stall} cycles, WDT_CYCLES {wdt} < 4 x"
        rec["result"] = "FAIL"
    (outdir / f"{rec['run_id']}.json").write_text(json.dumps(rec, indent=1) + "\n")
    return rec


def run_suite(suite, only="", jobs=6, quiet=False):
    t0 = time.time()
    outdir = soclib.RESULTS / "system"
    outdir.mkdir(parents=True, exist_ok=True)
    jobs_l = []
    for name, t in TESTS.items():
        if t["suite"] != suite or (only and not any(o in name for o in only.split(","))):
            continue
        plus = program(t["prog"])
        plus.update(t["plus"])
        cfg = {"program": t["prog"], "fault": t["fault"], "profile": name, "ratio": t["ratio"], **t["params"],
               **t["defines"], **{k: v for k, v in t["plus"].items()}}
        jobs_l.append((bench_exe(t), name, t["bench"], plus, cfg, t["plus"].get("seed", 0), t["expect"]))
    recs = []
    with cf.ThreadPoolExecutor(max_workers=jobs) as ex:
        futs = [ex.submit(soclib.run, e, n, b, p, c, s, outdir, expect=x, timeout=3600)
                for e, n, b, p, c, s, x in jobs_l]
        for f in futs:
            rec = f.result()
            bench_passed = (rec["result"] == "PASS") == (rec["expect"] == "pass")
            if TESTS[rec["run_id"]].get("post") == "kf_check_loop" and bench_passed:
                rec = kf_post_check(rec, outdir)
            if TESTS[rec["run_id"]].get("post") == "wdt_margin" and bench_passed:
                rec = wdt_margin_check(rec, outdir)
            recs.append(rec)
            if quiet:
                continue
            c = rec["counts"]
            print(f"{rec['result']}  {rec['run_id']:48s} {rec['expect']:6s} cycles {c.get('cycles', '-')}, "
                  f"mmio {c.get('mmio_loads', '-')}r/{c.get('mmio_stores', '-')}w, errors "
                  f"{c.get('error_responses', '-')}, wdt {c.get('watchdog', '-')}, max stall "
                  f"{c.get('max_mmio_stall', '-')}, frames {c.get('fft_frames_out', '-')}"
                  + (f"\n      {rec['first_failure'][:120]}" if rec["first_failure"] else ""), flush=True)
    s = soclib.summarize(f"system_{suite}", recs, t0, f"system_{suite}" + ("_only" if only else ""))
    return s, recs


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--suite", default="cpu_bus")
    ap.add_argument("--only", default="")
    ap.add_argument("--jobs", type=int, default=4)
    a = ap.parse_args()
    s, _ = run_suite(a.suite, a.only, a.jobs)
    t = s["totals"]
    print(f"system {a.suite}: {t['pass']}/{t['runs']} runs as expected; faults detected "
          f"{t['faults_detected']}/{t['faults_injected']}")
    return 0 if t["fail"] == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
