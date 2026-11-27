#!/usr/bin/env python3
"""First-order model of a DMA FFT frame (Project 5, Phase 1), written down
before any DMA RTL exists, so that the measurement can confirm or refute it.

    python3 scripts/dma_model.py

Inputs (all measured on v1.0, nothing assumed about the DMA beyond the
constants below):
  results/bench/cycle_breakdown.json  PIO frame cycles, FFT frame time per N and clock ratio
  results/bench/mmio_latency.json     clock periods per ratio, local-slave MMIO latency

Model of one frame in DMA mode, in clk_cpu cycles (docs/dma_design.md section 6):

  setup    = REG_WRITES x local MMIO write latency       arm S2MM, then MM2S
  input    = N x max(Tcpu, Tdsp) / Tcpu                  MM2S streams 1 beat per clk_cpu cycle,
                                                         the FFT takes 1 sample per clk_dsp cycle
  pipeline = (L_frame - 2N) x Tdsp / Tcpu                FFT latency between its last input and first
                                                         output (L_frame: first input to last output
                                                         when both ends run at the FFT's rate)
  output   = N x max(Tcpu, Tdsp) / Tcpu                  S2MM drains 1 beat per clk_cpu cycle
  crossing = CROSS_EDGES x (Tdsp + Tcpu) / Tcpu          async FIFO latency, into and out of clk_dsp
  done     = POLL                                        detect completion and clear STATUS

Streaming bound: MM2S of frame k+1 and S2MM of frame k share the one free
data-RAM port, so a frame needs at least 2N port cycles: <= f_cpu / 2N frames/s.

Output: results/bench/dma_model.json and dma_model.md.
"""

import json
import pathlib

ROOT = pathlib.Path(__file__).resolve().parents[1]
BENCH = ROOT / "results" / "bench"

REG_WRITES = 6    # S2MM ADDR, LENGTH, CONTROL; MM2S ADDR, LENGTH, CONTROL
POLL = 24         # one STATUS read after done, half a poll loop on average, one STATUS clear (8 each)
CROSS_EDGES = 3   # async_fifo: SYNC_STAGES (2) + 1 destination edges per crossing
F_CPU_FPGA = 125e6


def main():
    pio = json.loads((BENCH / "cycle_breakdown.json").read_text())
    lat = json.loads((BENCH / "mmio_latency.json").read_text())
    periods, w_local = {}, None
    for r in lat:
        periods[r["ratio"]] = (r["t_cpu_ps"], r["t_dsp_ps"])
        if r["slave"] == "timer" and r["dir"] == "write" and r["ratio"] == "dsp_faster":
            w_local = r["mean"]
    rows = []
    for p in pio:
        n, ratio = p["n"], p["ratio"]
        tc, td = periods[ratio]
        k = td / tc                                   # clk_dsp period in clk_cpu cycles
        l_frame = p["fft_frame_cpu_cycles"] / k       # FFT frame latency in clk_dsp cycles
        setup = REG_WRITES * w_local
        beat = max(tc, td) / tc
        parts = {
            "setup": setup,
            "input": n * beat,
            "pipeline": (l_frame - 2 * n) * k,
            "output": n * beat,
            "crossing": CROSS_EDGES * (k + 1),
            "done": POLL,
        }
        dma = sum(parts.values())
        rows.append({
            "n": n, "ratio": ratio, "t_cpu_ps": tc, "t_dsp_ps": td,
            "pio_cycles": p["total"], "dma_cycles_pred": round(dma, 1),
            "parts": {k_: round(v, 1) for k_, v in parts.items()},
            "speedup_pred": round(p["total"] / dma, 2), "bound_fft_limited": p["dma_bound"],
            "fraction_of_bound": round(p["total"] / dma / p["dma_bound"], 3),
            "stream_frames_per_s_bound_125mhz": round(F_CPU_FPGA / max(2 * n, l_frame * k)),
        })
    out = {"schema": "dma-model-v1", "constants": {"reg_writes": REG_WRITES, "local_write_cycles": w_local,
                                                   "poll_cycles": POLL, "cross_edges": CROSS_EDGES},
           "rows": rows}
    (BENCH / "dma_model.json").write_text(json.dumps(out, indent=1) + "\n")
    md = ["# DMA frame model (prediction, before the DMA exists)", "",
          "scripts/dma_model.py; inputs results/bench/cycle_breakdown.json and mmio_latency.json "
          "(v1.0 measurements). Cycles are clk_cpu cycles per frame.", "",
          "| N | ratio | PIO (measured) | DMA (predicted) | speedup (pred.) | FFT-limited bound | fraction of bound "
          "| streaming bound at 125 MHz (frames/s) |",
          "| ---: | --- | ---: | ---: | ---: | ---: | ---: | ---: |"]
    for r in rows:
        md.append(f"| {r['n']} | {r['ratio']} | {r['pio_cycles']} | {r['dma_cycles_pred']} | {r['speedup_pred']}x "
                  f"| {r['bound_fft_limited']}x | {r['fraction_of_bound']} | {r['stream_frames_per_s_bound_125mhz']:,} |")
    md += ["", "Parts of the N = 256, dsp_faster frame: " +
           ", ".join(f"{k_} {v}" for k_, v in next(r for r in rows if r["n"] == 256 and r["ratio"] == "dsp_faster")
                     ["parts"].items())]
    (BENCH / "dma_model.md").write_text("\n".join(md) + "\n")
    print("\n".join(md))


if __name__ == "__main__":
    main()
