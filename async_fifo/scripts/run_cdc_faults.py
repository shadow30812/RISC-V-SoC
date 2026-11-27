#!/usr/bin/env python3
"""run_cdc_faults.py -- CDC fault experiments: detection rate versus skew.

Variants (fifo_types_pkg::dut_kind_e, built through tb_fault_injector):
  2  skewed_gray_cdc     control: the correct Gray design behind the skew model
  3  broken_binary_cdc   fault #1: binary pointers cross the boundary
  4  broken_sync_cdc     fault #2: combinational look-ahead pointers, 1 flop

For each variant, clock pair and skew point, SEEDS seeds are run with
+STOP_ON_FAIL. The skew model's maximum per-bit delay (+SKEW_PS) is swept
over SKEW_FRACTIONS x the slower clock period, i.e. from zero up to one
destination period of the slower domain (so both crossings see a sweep up to
at least their destination period). Recorded per point:
  fail_rate              fraction of seeds whose run FAILed
  by_layer               runs flagged by the scoreboard / assertions / watchdog
  cycles_to_first_fail   destination (read-clock) cycles from reset release to
                         the first failure of any layer (min / median / max)

Output: results/cdc_faults.json, docs/img/fault_detection_vs_skew.png
"""

from __future__ import annotations

import concurrent.futures as cf
import statistics

import afifo_lib as L

KINDS = {2: "skewed_gray_cdc (control)", 3: "broken_binary_cdc", 4: "broken_sync_cdc"}
CLOCKS = ("w5_r11", "w11_r7", "w10_r20", "w100M_r99M5", "w100M_r10M", "w10M_r100M")
SKEW_FRACTIONS = (0.0, 0.05, 0.1, 0.2, 0.35, 0.5, 0.75, 1.0)
SEEDS = 8
WRITES = 1500


def main() -> int:
    out = L.RESULTS / "cdc_faults"
    out.mkdir(parents=True, exist_ok=True)
    exes = {k: L.build("tb_fault_injector", {"DATA_WIDTH": 32, "ADDR_WIDTH": 4, "SYNC_STAGES": 2,
                                             "DUT_KIND": k}, quiet=False) for k in KINDS}
    jobs = []
    for k in KINDS:
        for ci, clk in enumerate(CLOCKS):
            wper, rper, _ = L.CLOCK_MATRIX[clk]
            for fi, f in enumerate(SKEW_FRACTIONS):
                skew = int(round(f * max(wper, rper)))
                for s in range(SEEDS):
                    seed = 70000 + 10000 * (k - 2) + 1000 * ci + 100 * fi + s
                    jobs.append((k, clk, f, skew, seed))

    def one(job):
        k, clk, f, skew, seed = job
        wper, rper, _ = L.CLOCK_MATRIX[clk]
        rid = f"k{k}_{clk}_f{f:.2f}_s{seed}"
        d = L.run(exes[k], {"SEED": seed, "PROFILE": 10, "WRITES": WRITES, "WPER_PS": wper,
                            "RPER_PS": rper, "SKEW_PS": skew, "STOP_ON_FAIL": True,
                            "TIMEOUT_CYC": 4000},
                  out / f"{rid}.json", out / f"{rid}.log")
        return job, d

    points = {}
    examples = {}
    with cf.ThreadPoolExecutor(max_workers=8) as ex:
        for (k, clk, f, skew, seed), d in ex.map(one, jobs):
            wper, rper, _ = L.CLOCK_MATRIX[clk]
            key = (k, clk, f)
            p = points.setdefault(key, {"variant": L.DUT_KINDS[k], "clock": clk, "skew_fraction": f,
                                        "skew_ps": skew, "wper_ps": wper, "rper_ps": rper,
                                        "runs": 0, "fails": 0,
                                        "by_layer": {"scoreboard": 0, "assertion": 0, "watchdog": 0},
                                        "_cyc": []})
            p["runs"] += 1
            c = d.get("counts", {})
            t = d.get("timing", {})
            failed = d.get("result") != "PASS"
            p["fails"] += int(failed)
            p["by_layer"]["scoreboard"] += int(c.get("check_failures", 0) > 0)
            p["by_layer"]["assertion"] += int(c.get("assert_failures", 0) > 0)
            p["by_layer"]["watchdog"] += int(c.get("deadlock", 0) > 0)
            ts = [x for x in (t.get("first_fail_ns", -1), t.get("first_sva_fail_ns", -1)) if x >= 0]
            if failed and ts:
                p["_cyc"].append((min(ts) - t.get("release_ns", 0.0)) / (rper / 1000.0))
            if failed and (k, clk) not in examples:
                examples[(k, clk)] = {"run_id": f"k{k}_{clk}_f{f:.2f}_s{seed}", "seed": seed,
                                      "skew_ps": skew, "first_failure": d.get("first_failure"),
                                      "first_fail_ns": t.get("first_fail_ns"),
                                      "first_sva_fail_ns": t.get("first_sva_fail_ns")}

    rows = []
    for key in sorted(points, key=lambda x: (x[0], CLOCKS.index(x[1]), x[2])):
        p = points[key]
        cyc = p.pop("_cyc")
        p["fail_rate"] = p["fails"] / p["runs"]
        p["cycles_to_first_fail"] = ({"min": round(min(cyc), 1), "median": round(statistics.median(cyc), 1),
                                      "max": round(max(cyc), 1)} if cyc else None)
        rows.append(p)

    summary = {"schema": "rtl-cdc-faults-v1", "project": "async_fifo",
               "config": {"data_width": 32, "addr_width": 4, "sync_stages": 2, "writes": WRITES,
                          "seeds_per_point": SEEDS, "profile": "mix",
                          "skew_definition": "max per-bit delay = fraction x max(wper, rper)"},
               "variants": {L.DUT_KINDS[k]: v for k, v in KINDS.items()},
               "points": rows,
               "first_failure_examples": [{"variant": L.DUT_KINDS[k], "clock": c, **v}
                                          for (k, c), v in sorted(examples.items())]}
    # Detected / built: a broken design counts as detected if any point failed
    built = [3, 4]
    summary["broken_designs_built"] = len(built)
    summary["broken_designs_detected"] = sum(
        1 for k in built if any(r["fails"] for r in rows if r["variant"] == L.DUT_KINDS[k]))
    summary["control_failures"] = sum(r["fails"] for r in rows if r["variant"] == L.DUT_KINDS[2])
    L.write_json(L.RESULTS / "cdc_faults.json", summary)

    try:
        import matplotlib
        matplotlib.use("Agg")
        import matplotlib.pyplot as plt
        fig, axs = plt.subplots(1, 3, figsize=(15, 4.2), sharey=True)
        for ax, k in zip(axs, KINDS):
            for clk in CLOCKS:
                xs = [r["skew_fraction"] for r in rows if r["variant"] == L.DUT_KINDS[k] and r["clock"] == clk]
                ys = [r["fail_rate"] for r in rows if r["variant"] == L.DUT_KINDS[k] and r["clock"] == clk]
                ax.plot(xs, ys, "o-", label=clk, ms=4)
            ax.set_title(KINDS[k])
            ax.set_xlabel("max per-bit skew / slower clock period")
            ax.grid(alpha=0.3)
        axs[0].set_ylabel(f"fraction of {SEEDS} seeds failing")
        axs[-1].legend(fontsize=8)
        fig.tight_layout()
        img = L.ROOT / "docs" / "img"
        img.mkdir(parents=True, exist_ok=True)
        fig.savefig(img / "fault_detection_vs_skew.png", dpi=120)
    except ImportError:
        print("matplotlib unavailable: plot skipped")

    for r in rows:
        print(f"{r['variant']:18s} {r['clock']:12s} skew {r['skew_fraction']:.2f} "
              f"({r['skew_ps']:6d} ps): {r['fails']}/{r['runs']} fail  {r['by_layer']}")
    print(f"broken designs detected {summary['broken_designs_detected']}/{summary['broken_designs_built']}, "
          f"control failures {summary['control_failures']}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
