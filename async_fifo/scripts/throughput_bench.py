#!/usr/bin/env python3
"""throughput_bench.py -- sustained throughput and the minimum full-rate depth.

Continuous traffic (+PROFILE=21: winc = rinc = 1 every cycle) for every
CLOCK_MATRIX entry and every depth 2 .. 64 (ADDR_WIDTH 1 .. 6), DATA_WIDTH 8,
SYNC_STAGES 2 and 3.

Definitions
  throughput   accepted writes per second in a steady-state window of
               WINDOW slower-clock cycles, after a warm-up of 8 x depth + 50
               slower-clock cycles (the harness's throughput bench)
  efficiency   accepted writes in the window / slower-clock edges in the
               window  (= throughput / min(f_wr, f_rd) with the jittered
               clocks counted, not assumed)
  full rate    efficiency >= FULL_RATE (0.999)
  min depth    the smallest depth that reaches full rate for that ratio

The sizing rule reported for Project 3 is the measured minimum depth per
ratio, compared with the round-trip model: a flag released on one side is
seen by the other after SYNC_STAGES + 1 of its edges, so a FIFO sustains the
slow side's rate once it can hold the words written during one pointer round
trip.

Output: results/throughput.json, docs/img/throughput_depth.png
"""

from __future__ import annotations

import concurrent.futures as cf

import afifo_lib as L

ADDRS = (1, 2, 3, 4, 5, 6)
WINDOW = 4000
FULL_RATE = 0.999


def main() -> int:
    out = L.RESULTS / "throughput"
    out.mkdir(parents=True, exist_ok=True)
    exes = {(a, s): L.build("tb_async_fifo", {"DATA_WIDTH": 8, "ADDR_WIDTH": a, "SYNC_STAGES": s,
                                              "EN_LEVEL": 1, "DUT_KIND": 0})
            for a in ADDRS for s in (2, 3)}
    jobs = [(a, s, clk, 80000 + 1000 * s + 100 * a + i)
            for s in (2, 3) for a in ADDRS for i, clk in enumerate(L.CLOCK_MATRIX)]

    def one(job):
        a, s, clk, seed = job
        wper, rper, _ = L.CLOCK_MATRIX[clk]
        rid = f"a{a}_sync{s}_{clk}_s{seed}"
        d = L.run(exes[(a, s)], {"SEED": seed, "PROFILE": 21, "WRITES": WINDOW, "WPER_PS": wper,
                                 "RPER_PS": rper}, out / f"{rid}.json", out / f"{rid}.log")
        return job, d

    rows = []
    with cf.ThreadPoolExecutor(max_workers=8) as ex:
        for (a, s, clk, seed), d in ex.map(one, jobs):
            wper, rper, _ = L.CLOCK_MATRIX[clk]
            t = d["timing"]
            rows.append({"addr_width": a, "depth": 1 << a, "sync_stages": s, "clock": clk,
                         "wper_ps": wper, "rper_ps": rper, "seed": seed, "result": d["result"],
                         "words": t["thr_words"], "slow_edges": t["thr_slow_edges"],
                         "words_per_s": t["thr_words_per_s"], "efficiency": t["thr_efficiency"]})
    min_depth = {}
    for s in (2, 3):
        for clk in L.CLOCK_MATRIX:
            ok = sorted(r["depth"] for r in rows if r["sync_stages"] == s and r["clock"] == clk
                        and r["efficiency"] >= FULL_RATE)
            min_depth[f"sync{s}_{clk}"] = ok[0] if ok else None
    allpass = all(r["result"] == "PASS" for r in rows)
    L.write_json(L.RESULTS / "throughput.json",
                 {"schema": "rtl-throughput-v1", "project": "async_fifo", "window_slow_cycles": WINDOW,
                  "full_rate_threshold": FULL_RATE, "all_runs_pass": allpass,
                  "min_full_rate_depth": min_depth, "rows": rows})
    try:
        import matplotlib
        matplotlib.use("Agg")
        import matplotlib.pyplot as plt
        fig, axs = plt.subplots(1, 2, figsize=(13, 4.2), sharey=True)
        for ax, s in zip(axs, (2, 3)):
            for clk in L.CLOCK_MATRIX:
                r = sorted((x for x in rows if x["sync_stages"] == s and x["clock"] == clk),
                           key=lambda x: x["depth"])
                ax.plot([x["depth"] for x in r], [x["efficiency"] for x in r], "o-", ms=3, label=clk)
            ax.set_xscale("log", base=2)
            ax.set_xlabel("FIFO depth")
            ax.set_title(f"SYNC_STAGES = {s}")
            ax.grid(alpha=0.3)
        axs[0].set_ylabel("efficiency = accepted words /\nslower-clock edges")
        axs[1].legend(fontsize=7)
        fig.tight_layout()
        fig.savefig(L.ROOT / "docs" / "img" / "throughput_depth.png", dpi=120)
    except ImportError:
        pass
    for k, v in min_depth.items():
        print(f"{k:22s} min full-rate depth {v}")
    print(f"all pass {allpass}")
    return 0 if allpass else 1


if __name__ == "__main__":
    raise SystemExit(main())
