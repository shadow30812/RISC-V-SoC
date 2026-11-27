#!/usr/bin/env python3
"""MMIO latency per slave and clock ratio, local versus CDC'd (Phase 9).

    python3 scripts/mmio_latency.py

Reads the MMIOLAT histograms that tb_soc prints (the clk_cpu cycles each MMIO
instruction spent in MEM, i.e. the CPU-visible latency of one lw / sw) from
results/bench/raw.json, for the accelerated-benchmark runs. Slaves: 0 SPI,
1 FFT control (through axil_cdc, clk_dsp), 2 TX port, 3 RX port, 4 timer.
The RX DATA distribution includes the reads that waited for the FFT, so its
maximum is the frame's wait, not a bus latency; its mode is the bus latency.
Writes results/bench/mmio_latency.json, .md and docs/img/mmio_latency.png.
"""

import json
import sys

import soclib

NAMES = {"0": "spi", "1": "fft_ctrl (CDC)", "2": "tx", "3": "rx", "4": "timer", "5": "unmapped",
         "6": "kf_top", "7": "kf_tx", "8": "kf_rx", "9": "plant_io"}


def main():
    raw = json.loads((soclib.RESULTS / "bench" / "raw.json").read_text())
    rows = []
    for r in raw:
        if r["kind"] != "accel_fft" or r["n"] != 256:
            continue
        for key, hist in sorted(r["mmio_latency"].items()):
            h = {int(k): v for k, v in hist.items()}
            cnt = sum(h.values())
            mode = max(h, key=lambda k: h[k])
            rows.append({"ratio": r["ratio"], "t_cpu_ps": r["t_cpu_ps"], "t_dsp_ps": r["t_dsp_ps"],
                         "slave": NAMES[key[0]], "dir": "read" if key[1] == "r" else "write", "count": cnt,
                         "min": min(h), "mode": mode, "max": max(h),
                         "mean": round(sum(k * v for k, v in h.items()) / cnt, 2), "histogram": h})
    (soclib.RESULTS / "bench" / "mmio_latency.json").write_text(json.dumps(rows, indent=1) + "\n")
    md = ["| Ratio (t_cpu / t_dsp ps) | Slave | Dir | Count | Min | Mode | Mean | Max |",
          "| --- | --- | --- | ---: | ---: | ---: | ---: | ---: |"]
    for r in rows:
        md.append(f"| {r['ratio']} ({r['t_cpu_ps']} / {r['t_dsp_ps']}) | {r['slave']} | {r['dir']} | {r['count']} | "
                  f"{r['min']} | {r['mode']} | {r['mean']} | {r['max']} |")
    (soclib.RESULTS / "bench" / "mmio_latency.md").write_text("\n".join(md) + "\n")
    print("\n".join(md))
    try:
        import matplotlib
        matplotlib.use("Agg")
        import matplotlib.pyplot as plt
        fig, ax = plt.subplots(figsize=(6.5, 3.8))
        for r in rows:
            if r["slave"] in ("fft_ctrl (CDC)", "tx") and r["dir"] == ("read" if r["slave"] != "tx" else "write"):
                ks = sorted(r["histogram"])
                ax.plot(ks, [r["histogram"][k] for k in ks], marker="o", ms=3,
                        label=f"{r['slave']} {r['dir']}, {r['ratio']}")
        ax.set_xlabel("MMIO latency (clk_cpu cycles in MEM)")
        ax.set_ylabel("accesses")
        ax.set_yscale("log")
        ax.legend(fontsize=7)
        fig.tight_layout()
        (soclib.ROOT / "docs" / "img").mkdir(parents=True, exist_ok=True)
        fig.savefig(soclib.ROOT / "docs" / "img" / "mmio_latency.png", dpi=120)
    except ImportError:
        pass
    return 0


if __name__ == "__main__":
    sys.exit(main())
