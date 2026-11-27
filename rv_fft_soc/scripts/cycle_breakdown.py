#!/usr/bin/env python3
"""Cycle breakdown of an accelerated frame and the DMA bound (Phase 9).

    python3 scripts/cycle_breakdown.py

Reads results/bench/raw.json (scripts/bench_speedup.py). The accelerated
benchmark brackets a frame with timer reads: push loop | first pop | other
pops. Per frame (frame 1, warm):
  push      the N TX writes
  wait      first pop minus one average pop: the time the CPU waited for the
            FFT's first result
  pop       the N RX reads without that wait
  overhead  total - push - pop - wait (timer reads, loop exits)
MMIO share = (push + pop) / total: the part of the frame spent moving samples
over MMIO, which a DMA engine would take over. Two bounds on what DMA can gain:
  amdahl      total / (total - push - pop): every MMIO cycle removed
  fft_limited total / T_fft, where T_fft is the FFT's own time for an isolated
              frame with continuous input (first input to last output:
              207 / 775 / 3055 clk_dsp cycles for N = 64 / 256 / 1024,
              deps/fft_amba/docs/interface.md section 7) in clk_cpu cycles.
              DMA cannot make a frame faster than the FFT itself.
The achievable gain is at most the smaller of the two.
Writes results/bench/cycle_breakdown.json, .md and docs/img/cycle_breakdown.png.
"""

import json
import sys

import soclib

T_FFT_DSP = {64: 207, 256: 775, 1024: 3055}  # fft_amba interface.md 7 (scripts/throughput_latency.py there)


def main():
    raw = json.loads((soclib.RESULTS / "bench" / "raw.json").read_text())
    rows = []
    for r in raw:
        if r["kind"] != "accel_fft" or r["result"] != "PASS":
            continue
        f = r["frames"][-1]
        n = r["n"]
        avg_pop = f["rest_pop"] / (n - 1)
        wait = max(0.0, f["first_pop"] - avg_pop)
        pop = f["pop"] - wait
        total = f["cycles"]
        overhead = total - f["push"] - pop - wait
        t_fft_cpu = T_FFT_DSP[n] * r["t_dsp_ps"] / r["t_cpu_ps"]
        mmio = f["push"] + pop
        rows.append({"n": n, "ratio": r["ratio"], "total": total, "push": f["push"], "wait": round(wait, 1),
                     "pop": round(pop, 1), "overhead": round(overhead, 1),
                     "mmio_share": round(mmio / total, 4),
                     "dma_bound_amdahl": round(total / max(1.0, total - mmio), 1),
                     "fft_frame_cpu_cycles": round(t_fft_cpu, 1),
                     "dma_bound_fft_limited": round(total / t_fft_cpu, 1),
                     "dma_bound": round(min(total / max(1.0, total - mmio), total / t_fft_cpu), 1)})
    (soclib.RESULTS / "bench" / "cycle_breakdown.json").write_text(json.dumps(rows, indent=1) + "\n")
    md = ["| N | Ratio | Total | Push | Wait | Pop | Overhead | MMIO share | DMA bound (Amdahl) | FFT frame (clk_cpu) | DMA bound (FFT-limited) |",
          "| ---: | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |"]
    for r in rows:
        md.append(f"| {r['n']} | {r['ratio']} | {r['total']} | {r['push']} | {r['wait']} | {r['pop']} | "
                  f"{r['overhead']} | {100 * r['mmio_share']:.1f}% | {r['dma_bound_amdahl']}x | "
                  f"{r['fft_frame_cpu_cycles']} | {r['dma_bound_fft_limited']}x |")
    (soclib.RESULTS / "bench" / "cycle_breakdown.md").write_text("\n".join(md) + "\n")
    print("\n".join(md))
    try:
        import matplotlib
        matplotlib.use("Agg")
        import matplotlib.pyplot as plt
        sel = [r for r in rows if r["ratio"] == "dsp_faster"]
        fig, ax = plt.subplots(figsize=(6, 3.5))
        labels = [str(r["n"]) for r in sel]
        bottom = [0.0] * len(sel)
        for key in ("push", "wait", "pop", "overhead"):
            vals = [r[key] for r in sel]
            ax.bar(labels, vals, bottom=bottom, label=key)
            bottom = [b + v for b, v in zip(bottom, vals)]
        ax.set_xlabel("FFT size N (clk_dsp = 2 x clk_cpu)")
        ax.set_ylabel("clk_cpu cycles per frame")
        ax.legend(fontsize=8)
        fig.tight_layout()
        (soclib.ROOT / "docs" / "img").mkdir(parents=True, exist_ok=True)
        fig.savefig(soclib.ROOT / "docs" / "img" / "cycle_breakdown.png", dpi=120)
    except ImportError:
        pass
    return 0


if __name__ == "__main__":
    sys.exit(main())
