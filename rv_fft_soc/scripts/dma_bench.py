#!/usr/bin/env python3
"""Project 5 results: measured DMA frames against PIO, the bounds and the model.

    python3 scripts/dma_bench.py

Reads the DMA SoC's system runs (SOC_CORE=v2m_dma: suites soc_dma, soc_dma_sizes,
soc_dma_stream, soc_dma_pair, soc_dma_coh; and soc_dma_coh of v2m_dma_sw) from
results/core_<core>/system/logs/, the v1.0 PIO measurements
(results/bench/cycle_breakdown.json) and the prediction written before any DMA
RTL (results/bench/dma_model.json). Writes results/bench/dma_results.json and
dma_results.md:

  frames     clk_cpu cycles per frame for the "random" vector set (3 frames at
             N = 64 / 256, 1 at 1024; the mean over frames), polling and
             interrupt-driven, per N and clock ratio; speedup over the v1.0 PIO
             frame, the fraction of the FFT-limited bound, and the model's error
  cpu_free   interrupt mode: the share of the frame the CPU spent in WFI
  stream     16 frames back to back: cycles per frame, frames/s at the clock
             of each ratio's clk_cpu and at 125 MHz, against the shared-port bound
             f_cpu / 2N and PIO; with |X|^2 overlapped: the CPU's work and the total
  coherency  the same N = 64 tests with the snoop and with software fences
  pair       the deadlock pair (RX depth 16)
  timeline   one frame's phases from a +dma_trace run (results/bench/logs/logs/
             trace_<prog>@<ratio>.log; scripts/dma_bench.py --trace makes them):
             arming, input, FFT (last input to the bulk of the output), output,
             the S2MM write tail, and in interrupt mode the interrupt latency
"""

import json
import re
import statistics

import soclib

BENCH = soclib.ROOT / "results" / "bench"
F_FPGA = 125e6


def logs(core):
    d = soclib.ROOT / "results" / f"core_{core}" / "system" / "logs"
    return {p.stem: p.read_text() for p in d.glob("*.log")}


def frame_cycles(log):
    return [int(m) for m in re.findall(r"dma frame \d+ cycles (\d+)", log)]


def timeline(path):
    """phases of the first frame of a traced run, in clk_cpu (TIMER) cycles"""
    ev = {}
    for m in re.finditer(r"^TRACE (\d+) (\w+)", path.read_text(), re.M):
        ev.setdefault(m.group(2), []).append(int(m.group(1)))
    dbg = {}
    t = {k: v[0] for k, v in ev.items()}
    # the bulk of the FFT output: the FFT emits its first result, then pauses (natural-order
    # reordering), then streams the rest; the RX FIFO's empty cycles inside the frame are that pause
    empty = int(re.search(r"rx_last stalled \d+ empty (\d+)", path.read_text()).group(1))
    ph = {"arm_mm2s_after_s2mm": t["mm2s_start"] - t["s2mm_start"],
          "to_first_input": t["tx_first"] - t["mm2s_start"],
          "input": t["tx_last"] - t["tx_first"] + 1,
          "fft_to_bulk_output": t["rx_first"] - t["tx_last"] + empty,
          "output": t["rx_last"] - t["rx_first"] + 1 - empty,
          "s2mm_write_tail": t["s2mm_done"] - t["rx_last"],
          "dma_total": t["s2mm_done"] - t["s2mm_start"]}
    if "irq_rise" in ev and "trap" in ev:
        # the interrupt that ends the frame: the S2MM done rise and the trap after it
        rise = min(x for x in ev["irq_rise"] if x >= t["s2mm_done"])
        trap = min(x for x in ev["trap"] if x >= rise)
        ph["irq_latency"] = trap - rise
    fw = re.search(r"dma frame 0 cycles (\d+)", path.read_text())
    if fw:
        ph["firmware_frame"] = int(fw.group(1))
        ph["outside_dma"] = ph["firmware_frame"] - ph["dma_total"]
    return ph


def run_traces():
    import sys
    sys.path.insert(0, str(soclib.ROOT / "sw"))
    import run_system as rs
    for prog in ("dma_poll_random_n256", "dma_irq_random_n256"):
        for r in ("dsp_faster", "near_equal", "cpu_faster", "fpga_125_200"):
            t = rs.entry("x", "tb_soc", f"fw:tests/gen_dma/{prog}", r)
            plus = dict(t["plus"])
            plus.update(rs.program(t["prog"]))
            plus["dma_trace"] = True
            soclib.run(rs.bench_exe(t), f"trace_{prog}@{r}", "tb_soc", plus, {"profile": "trace"}, 1,
                       soclib.ROOT / "results" / "bench" / "logs")


def main():
    import sys
    if "--trace" in sys.argv:
        run_traces()
    L = logs("v2m_dma")
    model = {(r["n"], r["ratio"]): r for r in json.loads((BENCH / "dma_model.json").read_text())["rows"]}
    pio = {(r["n"], r["ratio"]): r for r in json.loads((BENCH / "cycle_breakdown.json").read_text())}
    rows = []
    for key, log in sorted(L.items()):
        m = re.match(r"dma_(poll|irq)_random_n(\d+)@(\w+)$", key)
        if not m or "RESULT: PASS" not in log:
            continue
        mode, n, ratio = m.group(1), int(m.group(2)), m.group(3)
        fc = frame_cycles(log)
        mean = statistics.mean(fc)
        row = {"mode": mode, "n": n, "ratio": ratio, "frames": fc, "cycles": round(mean, 1)}
        if (n, ratio) in pio:
            p = pio[(n, ratio)]
            row.update(pio_cycles=p["total"], speedup=round(p["total"] / mean, 2), bound=p["dma_bound"],
                       fraction_of_bound=round(p["total"] / mean / p["dma_bound"], 3))
        if (n, ratio) in model and mode == "poll":
            pred = model[(n, ratio)]["dma_cycles_pred"]
            row.update(model_cycles=pred, model_error=round((mean - pred) / pred, 3))
        w = re.search(r"dma total (\d+) wfi (\d+)", log)
        if w:
            row.update(total=int(w.group(1)), wfi=int(w.group(2)), cpu_free=round(int(w.group(2)) / int(w.group(1)), 3))
        rows.append(row)

    stream = []
    for key, log in sorted(L.items()):
        m = re.match(r"dma_(stream|overlap)_n(\d+)@(\w+)$", key)
        if not m or "RESULT: PASS" not in log:
            continue
        mode, n, ratio = m.group(1), int(m.group(2)), m.group(3)
        c = re.search(r"stream frames (\d+) cycles (\d+)(?: power_cycles (\d+))?", log)
        frames, cyc = int(c.group(1)), int(c.group(2))
        per = cyc / frames
        r = {"mode": mode, "n": n, "ratio": ratio, "frames": frames, "cycles": cyc, "cycles_per_frame": round(per, 1),
             "frames_per_s_125mhz": round(F_FPGA / per), "port_bound_cycles": 2 * n,
             "fraction_of_port_bound": round(2 * n / per, 3)}
        if (n, ratio) in pio:
            r["pio_frames_per_s_125mhz"] = round(F_FPGA / pio[(n, ratio)]["total"])
            r["throughput_vs_pio"] = round(pio[(n, ratio)]["total"] / per, 2)
        if c.group(3):
            r["power_cycles"] = int(c.group(3))
        stream.append(r)

    coh = {}
    for core in ("v2m_dma", "v2m_dma_sw"):
        for key, log in logs(core).items():
            if key.startswith("dma_coherency_") and "RESULT: PASS" in log:
                coh.setdefault(key, {})[core] = int(re.search(r"STATS cycles=(\d+)", log).group(1))

    pair = {}
    for key, log in sorted(L.items()):
        if not key.startswith("pair_"):
            continue
        cap = re.search(r"capacity (\d+) beats", log)
        st = re.search(r"stream frames \d+ cycles (\d+)", log)
        fr = frame_cycles(log)
        pair[key] = {"pass": "RESULT: PASS" in log, "capacity": int(cap.group(1)) if cap else None,
                     "stream_cycles": int(st.group(1)) if st else None, "frame_cycles": fr or None,
                     "completed_pio": "frame completed" in log}

    tl = {}
    for p in sorted((BENCH / "logs" / "logs").glob("trace_*.log")):
        try:
            tl[p.stem.replace("trace_", "")] = timeline(p)
        except (KeyError, ValueError, AttributeError):
            pass
    # energy per N = 256 frame at the implemented clocks (125 / 200 MHz): Vivado's vectorless total
    # on-chip power x frame time, as scripts/energy_per_frame.py does for v1.0 (PIO)
    energy = {}
    try:
        ptxt = (soclib.ROOT / "fpga" / "out" / "d_125_200_v2m_dma" / "power.txt").read_text()
        p_dma = float(re.search(r"Total On-Chip Power \(W\)\s*\|\s*([\d.]+)", ptxt).group(1))
        v1 = json.loads((BENCH / "energy.json").read_text())
        pio = next(r for r in v1["rows"] if r["n"] == 256)
        f = next(r for r in rows if r["n"] == 256 and r["ratio"] == "fpga_125_200" and r["mode"] == "poll")
        s_ = next(r for r in stream if r["n"] == 256 and r["ratio"] == "fpga_125_200" and r["mode"] == "stream")
        t_dma = f["cycles"] * 8e-3
        t_str = s_["cycles_per_frame"] * 8e-3
        energy = {"p_dma_w": p_dma, "p_pio_w": v1["p_accel_w"], "t_pio_us": pio["t_accel_us"],
                  "e_pio_uj": pio["e_accel_uj"], "t_dma_poll_us": round(t_dma, 3),
                  "e_dma_poll_uj": round(p_dma * t_dma, 3), "t_dma_stream_us": round(t_str, 3),
                  "e_dma_stream_uj": round(p_dma * t_str, 3),
                  "ratio_poll": round(pio["e_accel_uj"] / (p_dma * t_dma), 2),
                  "ratio_stream": round(pio["e_accel_uj"] / (p_dma * t_str), 2)}
    except (OSError, StopIteration, AttributeError, KeyError):
        pass
    out = {"schema": "dma-results-v1", "frames": rows, "stream": stream, "coherency": coh, "pair": pair,
           "timeline": tl, "energy": energy}
    (BENCH / "dma_results.json").write_text(json.dumps(out, indent=1) + "\n")

    md = ["# DMA results (Project 5, rv_fft_soc v2.0)", "",
          "Generated by `scripts/dma_bench.py` from the DMA SoC's system runs (`SOC_CORE=v2m_dma`), "
          "the v1.0 PIO measurements and the Phase 1 model. clk_cpu cycles; \"random\" vector set.", "",
          "## Frames: DMA against PIO, the bound and the model", "",
          "| N | ratio | PIO | DMA poll | speedup | FFT-limited bound | fraction | model | model error | DMA irq | CPU free (irq) |",
          "| ---: | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |"]
    by = {(r["n"], r["ratio"], r["mode"]): r for r in rows}
    for (n, ratio, mode) in sorted(by, key=lambda k: (k[0], k[1])):
        if mode != "poll":
            continue
        p = by[(n, ratio, "poll")]
        q = by.get((n, ratio, "irq"), {})

        def f(v, fmt="{}"):
            return fmt.format(v) if v is not None else "-"
        md.append(f"| {n} | {ratio} | {f(p.get('pio_cycles'))} | {p['cycles']} | {f(p.get('speedup'), '{}x')} | "
                  f"{f(p.get('bound'), '{}x')} | {f(p.get('fraction_of_bound'))} | {f(p.get('model_cycles'))} | "
                  f"{f(p.get('model_error'), '{:+.1%}')} | {f(q.get('cycles'))} | {f(q.get('cpu_free'), '{:.1%}')} |")
    md += ["", "## Streaming: 16 frames back to back", "",
           "| mode | N | ratio | cycles / frame | frames/s at 125 MHz | port bound (2N) | fraction | PIO frames/s | vs PIO | CPU work (overlap) |",
           "| --- | ---: | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |"]
    for r in stream:
        md.append(f"| {r['mode']} | {r['n']} | {r['ratio']} | {r['cycles_per_frame']} | {r['frames_per_s_125mhz']:,} | "
                  f"{r['port_bound_cycles']} | {r['fraction_of_port_bound']} | {r.get('pio_frames_per_s_125mhz', '-')} | "
                  f"{r.get('throughput_vs_pio', '-')} | {r.get('power_cycles', '-')} |")
    md += ["", "## Coherency: snoop against software fences (total run cycles)", "",
           "| run | snoop | software (fence i,r) | difference |", "| --- | ---: | ---: | ---: |"]
    for k, v in sorted(coh.items()):
        if len(v) == 2:
            md.append(f"| {k} | {v['v2m_dma']} | {v['v2m_dma_sw']} | {v['v2m_dma_sw'] - v['v2m_dma']:+d} |")
    md += ["", "## Deadlock pair (RX FIFO depth 16)", "", "| run | result | measured |", "| --- | --- | --- |"]
    for k, v in pair.items():
        meas = (f"PIO stalled after {v['capacity']} beats" if v["capacity"] else
                f"16 frames in {v['stream_cycles']} cycles" if v["stream_cycles"] else
                "PIO frame completed (C_fft ~ 2N)" if v["completed_pio"] else
                f"frame {v['frame_cycles']} cycles" if v["frame_cycles"] else "-")
        md.append(f"| {k} | {'pass' if v['pass'] else 'FAIL'} | {meas} |")
    if tl:
        keys = ["arm_mm2s_after_s2mm", "to_first_input", "input", "fft_to_bulk_output", "output", "s2mm_write_tail",
                "dma_total", "outside_dma", "firmware_frame", "irq_latency"]
        md += ["", "## One frame, phase by phase (N = 256, frame 0, +dma_trace)", "",
               "| run | " + " | ".join(keys) + " |", "| --- |" + " ---: |" * len(keys)]
        for k, v in tl.items():
            md.append(f"| {k} | " + " | ".join(str(v.get(x, "-")) for x in keys) + " |")
    if energy:
        md += ["", "## Energy per N = 256 frame at 125 / 200 MHz (Vivado vectorless power x frame time)", "",
               "| path | power (W) | frame (us) | energy (uJ) | vs PIO |", "| --- | ---: | ---: | ---: | ---: |",
               f"| PIO (v1.0 SoC) | {energy['p_pio_w']} | {energy['t_pio_us']} | {energy['e_pio_uj']} | 1x |",
               f"| DMA, polling (v2.0) | {energy['p_dma_w']} | {energy['t_dma_poll_us']} | {energy['e_dma_poll_uj']} | "
               f"{energy['ratio_poll']}x less |",
               f"| DMA, streaming (v2.0) | {energy['p_dma_w']} | {energy['t_dma_stream_us']} | "
               f"{energy['e_dma_stream_uj']} | {energy['ratio_stream']}x less |"]
    (BENCH / "dma_results.md").write_text("\n".join(md) + "\n")
    print("\n".join(md))


if __name__ == "__main__":
    main()
