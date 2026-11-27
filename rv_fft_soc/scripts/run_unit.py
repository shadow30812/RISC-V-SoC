#!/usr/bin/env python3
"""Unit-bench regression for the rv_fft_soc blocks.

    python3 scripts/run_unit.py [--suite smoke|full] [--only tb_mmio2axil] [--jobs 4]

Each row of RUNS is (bench, parameters, profile, seeds, instructions, expect).
expect "detect" rows are fault-injection or checker self-tests: they pass
when the bench FAILS. Per-run records: results/unit/<run_id>.json; summary:
results/unit_summary.json (smoke: results/unit_smoke_summary.json).
"""

import argparse
import concurrent.futures as cf
import sys
import time

import soclib

# bench, params, profile, plusargs, seeds (full), seeds (smoke), expect
RUNS = [
    ("tb_mmio2axil", {}, "rand", {"n": 5000}, range(1, 11), range(1, 2), "pass"),
    ("tb_mmio2axil", {}, "b2b", {"n": 5000}, range(1, 11), range(1, 2), "pass"),
    ("tb_mmio2axil", {}, "stall", {"n": 2000}, range(1, 6), range(1, 2), "pass"),
    ("tb_mmio2axil", {}, "err", {"n": 5000}, range(1, 11), range(1, 2), "pass"),
    ("tb_mmio2axil", {}, "fast", {"n": 5000}, range(1, 4), range(1, 2), "pass"),
    # fault injection: the double-issue bridge must be caught
    ("tb_mmio2axil", {"DUT_KIND": 1}, "rand", {"n": 500}, range(1, 4), range(1, 2), "detect"),
    ("tb_mmio2axil", {"DUT_KIND": 1}, "fast", {"n": 500}, range(1, 4), range(1, 2), "detect"),
    # checker self-test: a C1 violation by the requester must be flagged
    ("tb_mmio2axil", {}, "rand", {"n": 200, "break_c1": True}, range(1, 2), range(1, 2), "detect"),
    # interconnect: decode, DECERR, SLVERR, watchdog, orphans, AW/W skew, dual issue
    ("tb_axil_interconnect", {}, "rand", {"n": 4000}, range(1, 11), range(1, 2), "pass"),
    ("tb_axil_interconnect", {}, "dual", {"n": 4000}, range(1, 11), range(1, 2), "pass"),
    ("tb_axil_interconnect", {}, "slow", {"n": 2000}, range(1, 6), range(1, 2), "pass"),
    ("tb_axil_interconnect", {}, "late", {"n": 4000}, range(1, 11), range(1, 2), "pass"),
    ("tb_axil_interconnect", {}, "fast", {"n": 4000}, range(1, 4), range(1, 2), "pass"),
    # CLINT (precise-mode SoC): registers, SLVERR, mtime counting, irq_timer / irq_software
    ("tb_axil_clint", {}, "rand", {"n": 3000}, range(1, 6), range(1, 2), "pass"),
    # Project 5 Phase 0/2: the core's DMA port (axi4_ram_port + ram port C + D-cache snoop)
    ("tb_dma_ram_port", {}, "rand", {"n": 300}, range(1, 11), range(1, 2), "pass"),
    ("tb_dma_ram_port", {}, "mix", {"n": 300}, range(1, 11), range(1, 2), "pass"),
    ("tb_dma_ram_port", {}, "snoop", {"n": 40}, range(1, 6), range(1, 2), "pass"),
    ("tb_dma_ram_port", {}, "race", {"n": 20, "allow_collisions": True}, range(1, 6), range(1, 2), "pass"),
    ("tb_dma_ram_port", {}, "burst", {}, range(1, 2), range(1, 2), "pass"),
    # negative tests: no snoop -> stale reads; same-cycle CPU/DMA access -> ram.v assertion
    ("tb_dma_ram_port", {"SNOOP": 0}, "snoop", {"n": 5}, range(1, 3), range(1, 2), "detect"),
    ("tb_dma_ram_port", {"SNOOP": 0}, "race", {"n": 5, "allow_collisions": True}, range(1, 3), range(1, 2), "detect"),
    ("tb_dma_ram_port", {}, "collide", {}, range(1, 2), range(1, 2), "detect"),
    # Project 5 Phase 3: the DMA engine against a random-latency AXI4 slave and random stream ends
    ("tb_axi4_dma", {}, "mm2s", {"n": 100}, range(1, 11), range(1, 2), "pass"),
    ("tb_axi4_dma", {}, "s2mm", {"n": 100}, range(1, 11), range(1, 2), "pass"),
    ("tb_axi4_dma", {}, "both", {"n": 60}, range(1, 6), range(1, 2), "pass"),
    ("tb_axi4_dma", {}, "err", {"n": 20}, range(1, 6), range(1, 2), "pass"),
    ("tb_axi4_dma", {}, "abort", {"n": 20}, range(1, 6), range(1, 2), "pass"),
    ("tb_axi4_dma", {}, "badcfg", {}, range(1, 2), range(1, 2), "pass"),
    ("tb_axi4_dma", {}, "regs", {}, range(1, 2), range(1, 2), "pass"),
    ("tb_axi4_dma", {}, "mode", {}, range(1, 2), range(1, 2), "pass"),
    ("tb_axi4_dma", {}, "perf", {}, range(1, 2), range(1, 2), "pass"),
    # Project 5 Phase 5: interrupt controller and stream routers
    ("tb_intc_route", {}, "intc", {"n": 3000}, range(1, 6), range(1, 2), "pass"),
    ("tb_intc_route", {}, "route", {"n": 1500}, range(1, 6), range(1, 2), "pass"),
    ("tb_intc_route", {}, "route_break", {"n": 20}, range(1, 2), range(1, 2), "detect"),
]
# axi4_protocol_sva self-tests (Phase 2): each injected violation must be flagged by the checker alone
for _b, _what in enumerate(("wlast_early", "cross_4k", "aw_unstable", "rlast_flip", "b_spurious",
                            "rdata_unstable", "wrap_len3"), start=1):
    RUNS.append(("tb_dma_ram_port", {}, f"break{_b}_{_what}", {"break": _b}, range(1, 2), range(1, 2), "detect"))

# Project 1 clock matrix (deps/async_fifo/docs/interface.md section 8): (write, read) periods in ps.
# For the stream path, write = clk_cpu and read = clk_dsp on the TX FIFO (and the reverse on RX).
CLOCK_MATRIX = [(5000, 11000), (7000, 11000), (7000, 13000), (10000, 20000), (11000, 7000), (13000, 7000),
                (20000, 10000), (10000, 100000), (100000, 10000), (10000, 10050), (7519, 27027)]
STREAM_PROFILES = [("rand", 1500), ("stall", 800), ("frames", 300)]
for t_cpu, t_dsp in CLOCK_MATRIX:
    slow = max(t_cpu, t_dsp) >= 100000
    for prof, n in STREAM_PROFILES:
        RUNS.append(("tb_stream_ports", {}, prof, {"n": n // 3 if slow else n, "t_cpu": t_cpu, "t_dsp": t_dsp},
                     range(1, 3), range(1, 2) if (t_cpu, t_dsp) == (7000, 11000) else range(0), "pass"))
# AXI4-Lite CDC: master side = clk_cpu (t_s), slave side = clk_dsp (t_m)
for t_s, t_m in CLOCK_MATRIX:
    slow = max(t_s, t_m) >= 100000
    for prof in ("single", "pipe"):
        RUNS.append(("tb_axil_cdc", {}, prof, {"n": 1000 if slow else 3000, "t_s": t_s, "t_m": t_m},
                     range(1, 3), range(1, 2) if (t_s, t_m) == (7000, 11000) else range(0), "pass"))
# single-clock loopback: one clock drives both FIFO sides
for prof, n in STREAM_PROFILES + [("fast", 1500)]:
    RUNS.append(("tb_stream_ports", {}, prof, {"n": n, "t_cpu": 10000, "t_dsp": 10000, "same_clock": True},
                 range(1, 3), range(1, 2), "pass"))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--suite", default="full", choices=["smoke", "full"])
    ap.add_argument("--only", default="")
    ap.add_argument("--jobs", type=int, default=4)
    a = ap.parse_args()
    t0 = time.time()
    outdir = soclib.RESULTS / "unit"
    outdir.mkdir(parents=True, exist_ok=True)
    jobs = []
    for bench, params, profile, plus, seeds_full, seeds_smoke, expect in RUNS:
        if a.only and bench not in a.only.split(","):
            continue
        exe = soclib.build(bench, params)
        for seed in (seeds_smoke if a.suite == "smoke" else seeds_full):
            tag = "".join(f"_{k}{v}" for k, v in sorted(params.items()))
            extra = "".join(f"_{k}" for k, v in plus.items() if v is True)
            if "t_cpu" in plus:
                extra += f"_c{plus['t_cpu']}_d{plus['t_dsp']}"
            if "t_s" in plus:
                extra += f"_s{plus['t_s']}_m{plus['t_m']}"
            run_id = f"{bench}{tag}_{profile}{extra}_s{seed}"
            config = {"profile": profile, **params, **plus}
            jobs.append((exe, run_id, bench, {"seed": seed, "profile": profile, **plus}, config, seed, expect))
    recs = []
    with cf.ThreadPoolExecutor(max_workers=a.jobs) as ex:
        for rec in ex.map(lambda j: soclib.run(j[0], j[1], j[2], j[3], j[4], j[5], outdir, expect=j[6]), jobs):
            recs.append(rec)
            c = rec["counts"]
            note = (f"detected: {rec['first_failure']}" if rec["expect"] == "detect" and rec["detected"]
                    else (rec["first_failure"] or ""))
            keys = ("claims", "beats", "switches", "transfers_m", "transfers_s", "beats_m", "beats_s", "perf_m_cycles", "perf_s_cycles",
                    "beats_w", "beats_r", "stale", "collisions", "write_cycles", "read_cycles",
                    "instructions", "back_to_back", "error_responses", "latency_max", "transactions", "decerr",
                    "slverr", "watchdog", "orphan", "dual", "pushed", "blocked_writes", "blocked_reads",
                    "status_checks", "frames", "writes", "reads", "max_outstanding")
            detail = ", ".join(f"{k} {c[k]}" for k in keys if k in c)
            print(f"{rec['result']}  {rec['run_id']:44s} {rec['expect']:6s} {detail}  {note[:100]}", flush=True)
    name = "unit" if a.suite == "full" else "unit_smoke"
    if a.only:  # a filtered run must not overwrite the full suite's summary
        name += "_only"
    s = soclib.summarize(f"unit_{a.suite}", recs, t0, name)
    t = s["totals"]
    print(f"unit ({a.suite}): {t['pass']}/{t['runs']} runs as expected; "
          f"{t.get('instructions', 0)} bridge instructions, {t.get('transactions', 0)} interconnect "
          f"transactions, {t.get('pushed', 0)} stream beats checked; faults detected "
          f"{t['faults_detected']}/{t['faults_injected']}")
    return 0 if t["fail"] == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
