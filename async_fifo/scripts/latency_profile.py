#!/usr/bin/env python3
"""latency_profile.py -- write-to-visible and flag-release latency per clock ratio.

Runs the harness's latency bench (+PROFILE=20) for every CLOCK_MATRIX entry
at SYNC_STAGES = 2 and 3 (DATA_WIDTH 32, ADDR_WIDTH 4).

Definitions (measured at clock edges, never inferred):
  write-to-visible  rclk edges strictly after the accepting wclk edge up to and
                    including the edge after which rempty is low, for a word
                    written into an empty FIFO. Also in time, as a multiple of
                    the read period.
  flag release      wclk edges after the accepting rclk edge of one read from a
                    full FIFO, up to and including the edge after which wfull
                    is low.
Prediction from the architecture: SYNC_STAGES edges through the synchronizer
plus one edge for the registered flag = SYNC_STAGES + 1 destination edges;
in time between SYNC_STAGES and SYNC_STAGES + 1 destination periods, set by
where the source edge falls inside the destination period (plus jitter).

Output: results/latency_profile.json, docs/img/latency_profile.png
"""

from __future__ import annotations

import concurrent.futures as cf
import statistics

import afifo_lib as L

WORDS = 200


def stats(v):
    return {"min": min(v), "mean": round(statistics.mean(v), 4), "max": max(v), "n": len(v)}


def main() -> int:
    out = L.RESULTS / "latency"
    out.mkdir(parents=True, exist_ok=True)
    exes = {s: L.build("tb_async_fifo", {"DATA_WIDTH": 32, "ADDR_WIDTH": 4, "SYNC_STAGES": s,
                                         "EN_LEVEL": 1, "DUT_KIND": 0}) for s in (2, 3)}
    jobs = [(s, clk, 60000 + 100 * s + i) for s in (2, 3) for i, clk in enumerate(L.CLOCK_MATRIX)]

    def one(job):
        s, clk, seed = job
        wper, rper, _ = L.CLOCK_MATRIX[clk]
        rid = f"sync{s}_{clk}_s{seed}"
        d = L.run(exes[s], {"SEED": seed, "PROFILE": 20, "LAT_WORDS": WORDS, "WPER_PS": wper,
                            "RPER_PS": rper}, out / f"{rid}.json", out / f"{rid}.log")
        return job, d

    rows = []
    with cf.ThreadPoolExecutor(max_workers=8) as ex:
        for (s, clk, seed), d in ex.map(one, jobs):
            wper, rper, _ = L.CLOCK_MATRIX[clk]
            t = d["timing"]
            rows.append({
                "sync_stages": s, "clock": clk, "wper_ps": wper, "rper_ps": rper, "seed": seed,
                "result": d["result"],
                "w2r_edges": stats(t["lat_w2r_edges"]),
                "w2r_rd_periods": stats([x / (rper / 1000) for x in t["lat_w2r_ns"]]),
                "full_release_edges": stats(t["lat_full_edges"]),
                "full_release_wr_periods": stats([x / (wper / 1000) for x in t["lat_full_ns"]]),
                "predicted_edges": s + 1,
                "predicted_periods": [s, s + 1],
            })
    ok = all(r["result"] == "PASS" for r in rows)
    match = all(r["w2r_edges"]["min"] == r["w2r_edges"]["max"] == r["predicted_edges"] and
                r["full_release_edges"]["min"] == r["full_release_edges"]["max"] == r["predicted_edges"]
                for r in rows)
    L.write_json(L.RESULTS / "latency_profile.json",
                 {"schema": "rtl-latency-v1", "project": "async_fifo", "words_per_run": WORDS,
                  "all_runs_pass": ok, "edges_match_prediction": match, "rows": rows})

    try:
        import matplotlib
        matplotlib.use("Agg")
        import matplotlib.pyplot as plt
        fig, ax = plt.subplots(figsize=(11, 4))
        clks = list(L.CLOCK_MATRIX)
        for s, mk in ((2, "o"), (3, "s")):
            r = [x for x in rows if x["sync_stages"] == s]
            r.sort(key=lambda x: clks.index(x["clock"]))
            xs = range(len(r))
            ax.errorbar([x + (0.12 if s == 3 else -0.12) for x in xs],
                        [x["w2r_rd_periods"]["mean"] for x in r],
                        yerr=[[x["w2r_rd_periods"]["mean"] - x["w2r_rd_periods"]["min"] for x in r],
                              [x["w2r_rd_periods"]["max"] - x["w2r_rd_periods"]["mean"] for x in r]],
                        fmt=mk, capsize=3, label=f"SYNC_STAGES = {s} (min / mean / max)")
            ax.axhspan(s, s + 1, alpha=0.08)
        ax.set_xticks(range(len(clks)))
        ax.set_xticklabels(clks, rotation=30, ha="right", fontsize=8)
        ax.set_ylabel("write -> visible latency\n(read-clock periods)")
        ax.grid(alpha=0.3)
        ax.legend(fontsize=8)
        fig.tight_layout()
        fig.savefig(L.ROOT / "docs" / "img" / "latency_profile.png", dpi=120)
    except ImportError:
        pass
    for r in rows:
        print(f"sync {r['sync_stages']} {r['clock']:12s} w2r edges {r['w2r_edges']['min']}-{r['w2r_edges']['max']} "
              f"periods {r['w2r_rd_periods']['min']:.3f}-{r['w2r_rd_periods']['max']:.3f}  "
              f"full release edges {r['full_release_edges']['min']}-{r['full_release_edges']['max']}")
    print(f"all pass {ok}, edges match prediction {match}")
    return 0 if ok else 1


if __name__ == "__main__":
    raise SystemExit(main())
