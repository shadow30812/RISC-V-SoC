#!/usr/bin/env python3
"""Project 7 SoC benchmarks: the SDRAM against the data RAM, the firmware policy sweep, interference.

    SOC_CORE=v2m_sdram python3 scripts/run_system.py --suite soc_sdram_bench
    python3 scripts/sdram_bench.py

Reads the soc_sdram_bench run records and console logs (results/core_v2m_sdram/system/) and writes
results/bench/sdram_results.json and results/bench/sdram_results.md (docs/sdram_integration.md §9 points
to them). Every run of the suite must have passed; a missing or failed run is reported, not skipped.

  stream      16 FFT frames (N = 256, the stream vector set) with every buffer in SDRAM (sdram_stream) and, on the
              same build, Project 5's stream test from the data RAM (base_dma_stream_n256): cycles, frames/s
              at 125 MHz (16 frames / cycles), and the controller's counters (row-hit share, data-cycle share)
  policy      the same stream under every scheduler x page policy x address map (sdram_policy)
  interf      per scheduler (FCFS; FR-FCFS with AGE_MAX 256 and 64): the stream alone and with the CPU making
              random SDRAM accesses (DMA throughput loss), and the CPU's access latency (sdram_interf); the
              longest MMIO stall against the interconnect watchdog
  cpu_path    one lw / sw through the window with the SDRAM idle, to an open row and to another row of the
              same bank: minimum and maximum of 16 (the two csrr instructions around it included)
  march       March C- through the window (sdram_march)
  kf_batch    the 2,000-step Kalman batch from SDRAM against Project 6's 200-step batch from the data RAM
  locked      the ADDR_MAP write while busy (sdram_locked)
"""

import json
import re

import soclib

SYS = soclib.ROOT / "results" / "core_v2m_sdram" / "system"
OUT = soclib.ROOT / "results" / "bench"
F = 125e6
WIDTHS = ("x16", "x32")
RUNS = ["sdram_stream", "sdram_policy", "sdram_interf", "sdram_march", "sdram_kf_batch", "sdram_locked",
        "base_dma_stream_n256", "base_kf_batch"]
CTR = ["reads", "writes", "row_hits", "row_empty", "row_confl", "acts", "pres", "refs", "ref_maxowed", "data_cyc",
       "en_cyc", "turns", "raw_holds", "age_esc", "rlat_sum", "rlat_max"]
SCHED = {0: "FCFS", 1: "FR-FCFS"}
PAGE = {0: "open", 1: "closed", 2: "adaptive"}
AMAP = {0: "row-bank-col", 1: "bank-row-col", 2: "bank XOR"}


def ctr(fields):
    c = dict(zip(CTR, map(int, fields)))
    col = c["row_hits"] + c["row_empty"] + c["row_confl"]
    c["row_hit_share"] = round(c["row_hits"] / col, 3) if col else None
    c["data_share"] = round(c["data_cyc"] / c["en_cyc"], 3) if c["en_cyc"] else None
    return c


def load(run):
    rec = json.loads((SYS / f"{run}.json").read_text()) if (SYS / f"{run}.json").exists() else None
    log = (SYS / "logs" / f"{run}.log").read_text() if (SYS / "logs" / f"{run}.log").exists() else ""
    return rec, log


def fps(cycles, frames=16):
    return round(F * frames / cycles)


def main():
    out = {"schema": "sdram-bench-v1", "runs": {}, "widths": {}}
    problems = []
    for w in WIDTHS:
        r = out["widths"][w] = {}
        logs = {}
        for name in RUNS:
            run = f"{name}_{w}@fpga_125_200"
            rec, log = load(run)
            out["runs"][run] = rec["result"] if rec else "missing"
            if not rec or rec["result"] != "PASS":
                problems.append(f"{run}: {rec['result'] if rec else 'missing'}")
            logs[name] = (rec, log)
        # stream: SDRAM against the data RAM
        m = re.search(r"stream frames (\d+) cycles (\d+)", logs["sdram_stream"][1])
        b = re.search(r"stream frames (\d+) cycles (\d+)", logs["base_dma_stream_n256"][1])
        c = re.search(r"^SDCTR stream (.*)$", logs["sdram_stream"][1], re.M)
        if m and b:
            r["stream"] = {"frames": int(m[1]), "sdram_cycles": int(m[2]), "sdram_fps": fps(int(m[2]), int(m[1])),
                           "bram_cycles": int(b[2]), "bram_fps": fps(int(b[2]), int(b[1])),
                           "sdram_over_bram": round(int(b[2]) / int(m[2]), 3),
                           "counters": ctr(c[1].split()) if c else None}
        # policy sweep
        lg = logs["sdram_policy"][1]
        pol = re.findall(r"^POLICY (\d) (\d) (\d) (\d+)\nSDCTR policy (.*)$", lg, re.M)
        r["policy"] = [{"sched": SCHED[int(s)], "page": PAGE[int(p)], "map": AMAP[int(a)], "cycles": int(cy),
                        "fps": fps(int(cy)), "counters": ctr(cc.split())} for s, p, a, cy, cc in pol]
        # interference
        lg = logs["sdram_interf"][1]
        r["interf"] = []
        for s, age, alone, loaded, *lat in re.findall(r"^INTERF (\d) (\d+) (\d+) (\d+) " + " ".join([r"(\d+)"] * 8) + "$",
                                                       lg, re.M):
            lat = list(map(int, lat))
            r["interf"].append({"sched": SCHED[int(s)], "age_max": int(age), "alone": int(alone), "loaded": int(loaded),
                                "dma_loss": round(int(loaded) / int(alone) - 1, 4),
                                "rd": dict(zip(("n", "mean", "p99", "max"), lat[:4])),
                                "wr": dict(zip(("n", "mean", "p99", "max"), lat[4:]))})
        r["cpu_path"] = {k: {"min": int(a), "max": int(bb)} for k, a, bb in re.findall(r"^CPUPATH (\w+) (\d+) (\d+)$", lg, re.M)}
        rec = logs["sdram_interf"][0]
        if rec:
            st = rec.get("counts", {}).get("max_mmio_stall")
            r["max_mmio_stall_interf"] = st
            r["wdt_margin_interf"] = rec.get("wdt_margin")
        # March C-
        m = re.search(r"sdram_march: words (\d+) accesses (\d+) cycles (\d+)", logs["sdram_march"][1])
        if m:
            r["march"] = {"words": int(m[1]), "accesses": int(m[2]), "cycles": int(m[3]),
                          "cycles_per_access": round(int(m[3]) / int(m[2]), 1)}
        # Kalman batch
        m = re.search(r"sdram_kf_batch: PASS, steps (\d+) cycles (\d+) per step (\d+)", logs["sdram_kf_batch"][1])
        b = re.search(r"kf_batch: PASS, steps (\d+) cycles (\d+) per step (\d+)", logs["base_kf_batch"][1])
        if m and b:
            r["kf_batch"] = {"sdram_steps": int(m[1]), "sdram_cycles_per_step": round(int(m[2]) / int(m[1]), 1),
                             "bram_steps": int(b[1]), "bram_cycles_per_step": round(int(b[2]) / int(b[1]), 1),
                             "bytes_in_sdram": int(m[1]) * (3 + 4) * 4}
        r["locked"] = "busy write ignored" in logs["sdram_locked"][1]
    out["problems"] = problems
    OUT.mkdir(parents=True, exist_ok=True)
    (OUT / "sdram_results.json").write_text(json.dumps(out, indent=1) + "\n")
    md = ["# SDRAM in the SoC: benchmarks and memory tests (Project 7)", "",
          "Generated by `scripts/sdram_bench.py` from the `soc_sdram_bench` suite (SOC_CORE=v2m_sdram, clk_cpu 125 MHz, "
          "clk_dsp 200 MHz; x16 with a -6A part, x32 with -7E parts, each controller in its reset configuration unless a "
          "row says otherwise). Do not edit by hand.", ""]
    if problems:
        md += ["**Runs missing or failed:** " + "; ".join(problems), ""]
    md += ["## FFT streaming: SDRAM against the data RAM", "",
           "16 frames of N = 256 back to back (Project 5's stream, double-buffered through the DMA's NEXT registers). "
           "Frames/s at 125 MHz = 16 / cycles x 125e6.", "",
           "| Width | SDRAM: cycles | frames/s | Data RAM: cycles | frames/s | SDRAM / data RAM | Row hits | Data cycles / enabled |",
           "| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |"]
    for w in WIDTHS:
        s = out["widths"][w].get("stream")
        if s:
            c = s["counters"] or {}
            md.append(f"| {w} | {s['sdram_cycles']:,} | {s['sdram_fps']:,} | {s['bram_cycles']:,} | {s['bram_fps']:,} | "
                      f"{s['sdram_over_bram']:.1%} | {c.get('row_hit_share', 0):.1%} | {c.get('data_share', 0):.1%} |")
    md += ["", "## The policy sweep in firmware", "",
           "The same stream under every scheduler x page policy x address map, set through CONTROL and ADDR_MAP between "
           "runs; every run checked as above.", "",
           "| Width | Scheduler | Page | Map | Cycles | frames/s | Row hits | Conflicts | Data cycles / enabled |",
           "| --- | --- | --- | --- | ---: | ---: | ---: | ---: | ---: |"]
    for w in WIDTHS:
        for p in out["widths"][w].get("policy", []):
            c = p["counters"]
            md.append(f"| {w} | {p['sched']} | {p['page']} | {p['map']} | {p['cycles']:,} | {p['fps']:,} | "
                      f"{c['row_hit_share']:.1%} | {c['row_confl']:,} | {c['data_share']:.1%} |")
    md += ["", "## Interference: the CPU and the DMA in the same SDRAM", "",
           "The stream alone, then with the CPU making one random SDRAM access (64 KB region) per poll of the DMA. "
           "Latencies in clk_cpu cycles, two csrr instructions included; p99 is the upper edge of a 16-cycle bin.", "",
           "| Width | Scheduler | AGE_MAX | Stream alone | With the CPU | DMA loss | CPU reads: n / mean / p99 / max | CPU writes: n / mean / p99 / max |",
           "| --- | --- | ---: | ---: | ---: | ---: | --- | --- |"]
    for w in WIDTHS:
        for i in out["widths"][w].get("interf", []):
            rd, wr = i["rd"], i["wr"]
            md.append(f"| {w} | {i['sched']} | {i['age_max']} | {i['alone']:,} | {i['loaded']:,} | {i['dma_loss']:+.1%} | "
                      f"{rd['n']} / {rd['mean']} / {rd['p99']} / {rd['max']} | {wr['n']} / {wr['mean']} / {wr['p99']} / {wr['max']} |")
    md += ["", "Longest MMIO stall in the interference runs (the bench's monitor), against the interconnect watchdog "
           "(16,384 cycles; the rule is at least 4 times): " + ", ".join(
               f"{w} {out['widths'][w].get('max_mmio_stall_interf')} cycles" for w in WIDTHS) + ".", "",
           "## The CPU path, SDRAM idle", "",
           "| Width | lw, open row | lw, other row of the bank | sw, open row | sw, other row |", "| --- | --- | --- | --- | --- |"]
    for w in WIDTHS:
        cp = out["widths"][w].get("cpu_path", {})
        cell = lambda k: f"{cp[k]['min']}–{cp[k]['max']}" if k in cp else "n/a"
        md.append(f"| {w} | {cell('lw_hit')} | {cell('lw_miss')} | {cell('sw_hit')} | {cell('sw_miss')} |")
    md += ["", "A store costs the same to an open or a closed row: the controller answers B once the write is queued "
           "(posted), before the device sees it.", "", "## Memory test and the Kalman batch", "",
           "| Width | March C-: words / accesses / cycles per access | Kalman batch from SDRAM: steps / cycles per step | "
           "From the data RAM: steps / cycles per step | ADDR_MAP write while busy |", "| --- | --- | --- | --- | --- |"]
    for w in WIDTHS:
        r = out["widths"][w]
        mc, kb = r.get("march"), r.get("kf_batch")
        md.append(f"| {w} | " + (f"{mc['words']:,} / {mc['accesses']:,} / {mc['cycles_per_access']}" if mc else "n/a") + " | "
                  + (f"{kb['sdram_steps']:,} / {kb['sdram_cycles_per_step']}" if kb else "n/a") + " | "
                  + (f"{kb['bram_steps']} / {kb['bram_cycles_per_step']}" if kb else "n/a") + " | "
                  + ("ignored, ERR_LOCKED set" if r.get("locked") else "FAILED") + " |")
    kb = out["widths"]["x16"].get("kf_batch")
    if kb:
        md += ["", f"The SDRAM batch keeps {kb['bytes_in_sdram']:,} bytes of inputs and estimates in SDRAM, more than the "
               "16 KB data RAM; its estimates are checked word for word for the first 200 steps, by the last step, and by a "
               "hash of all of them against the bit-exact model (`sw/gen_kf_long.py`)."]
    (OUT / "sdram_results.md").write_text("\n".join(md) + "\n")
    print("\n".join(md))
    return 1 if problems else 0


if __name__ == "__main__":
    raise SystemExit(main())
