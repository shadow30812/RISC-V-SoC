#!/usr/bin/env python3
"""Phase 11: the policy model's prediction against the RTL, on the same recorded trace.

    python3 scripts/rtl_vs_model.py        # needs the ctrl_trace records (run_uvm.py --suite ctrl_trace)

For each width in its shipped configuration: the model as the policy study ran it (the published
prediction, results/policy_defaults.json), the model with the RTL's two write-path rules found in Phase 11
(model/mc_model.py Config.b_after_queued and Config.split_after_wlast), the same with the RTL's fixed read
pipeline (Config.cap_lat raised by the difference between the RTL's and the model's latency for the trace's
first read, which meets an idle controller: TRACESTATS rd_first_lat), and the RTL replaying the same trace
with the same elastic rule (dv/ctrl_env/ctrl_pkg.sv ctrl_trace_test, TRACESTATS in its run record).
Writes results/rtl_vs_model.json and docs/rtl_vs_model.md (every number in it comes from this script).
"""

import json
import sys
from dataclasses import replace
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts"))
import policy_sweep as P  # noqa: E402

M = P.M
B = M.Config()
SHIPPED = {
    "x16": replace(B, dq=16, sched="fcfs", page="open", amap="xor", bl=2, rq=16, wq=16, wm_hi=12, wm_lo=4),
    "x32": replace(B, dq=32, sched="frfcfs", page="open", amap="rbc", bl=2, rq=8, wq=8, wm_hi=12, wm_lo=4),
}
RTL_REC = {"x16": "ctrl16__ctrl_trace_test__s1__fft_stream", "x32": "ctrl32__ctrl_trace_test__s1__fft_stream"}
TRACES = ["fft_stream", "fft_overlap", "fft_single", "kf_batch"]


def model(cfg, trace="fft_stream"):
    r = P.run_job(P.job(trace, cfg))
    return {"cycles": r["cycles"], "frames_per_s": round(P.frames_per_s(r)), "rd_lat_p99": r["lat_p99"],
            "row_hit": round(r["row_hit"], 3), "violations": r["violations"]}


def first_lat(cfg, trace="fft_stream"):
    """The model's latency (acceptance to first data / B) for the trace's first read and first write."""
    j = P.job(trace, cfg)
    c = M.Config(**j["cfg"])
    reqs, cpu = P.build_reqs(j, c)
    mod = M.Model(c, reqs, cpu=cpu, replay=j["replay"], time_scale=j["scale"])
    mod.run()
    order = sorted(mod.reqs, key=lambda q: q.t)
    return {d: next(r.first - r.acc for r in order if r.dir == d) for d in "RW"}


def main():
    out = {}
    for w, cfg in SHIPPED.items():
        f = ROOT / "results" / "uvm" / f"{RTL_REC[w]}.json"
        rec = json.loads(f.read_text()) if f.exists() else None
        ts = (rec or {}).get("extra", {}) or {}
        ts = ts.get("TRACESTATS")
        rtl = None
        if rec and ts:
            rtl = {"cycles": ts["cycles"], "frames_per_s": round(125e6 * 16 / ts["cycles"]),
                   "rd_lat_p50": ts.get("rd_lat_p50"), "rd_lat_p99": ts.get("rd_lat_p99"),
                   "wr_lat_p50": ts.get("wr_lat_p50"), "wr_lat_max": ts.get("wr_lat_max"),
                   "result": rec["result"], "timing_violations": rec["counts"].get("timing_violations"),
                   "mismatches": rec["counts"].get("mismatches")}
        wp = replace(cfg, b_after_queued=True, split_after_wlast=True)
        out[w] = {"model_published": model(cfg), "model_rtl_write_path": model(wp),
                  "model_b_rule_only": model(replace(cfg, b_after_queued=True)), "rtl": rtl}
        if rtl and isinstance(ts.get("rd_first_lat"), int):
            fl = first_lat(wp)
            extra = ts["rd_first_lat"] - fl["R"]
            rtl.update({"rd_first_lat": ts["rd_first_lat"], "wr_first_lat": ts.get("wr_first_lat")})
            out[w]["model_first_lat"] = fl
            out[w]["rd_pipeline_extra"] = extra
            out[w]["model_rtl_write_path_and_read_pipeline"] = model(replace(wp, cap_lat=wp.cap_lat + extra))
    # every recorded trace: cycles of the replayed span, the model at each step against the RTL
    per = {}
    for w, cfg in SHIPPED.items():
        wp = replace(cfg, b_after_queued=True, split_after_wlast=True)
        for tr in TRACES:
            f = ROOT / "results" / "uvm" / f"ctrl{w[1:]}__ctrl_trace_test__s1__{tr}.json"
            rec = json.loads(f.read_text()) if f.exists() else None
            ts = ((rec or {}).get("extra") or {}).get("TRACESTATS") or {}
            row = {"model_published": model(cfg, tr)["cycles"], "model_rtl_write_path": model(wp, tr)["cycles"]}
            if rec and ts.get("cycles"):
                extra = ts["rd_first_lat"] - first_lat(wp, tr)["R"] if "rd_first_lat" in ts else None
                row["rd_pipeline_extra"] = extra
                if extra is not None:
                    row["model_rtl_write_path_and_read_pipeline"] = model(replace(wp, cap_lat=wp.cap_lat + extra), tr)["cycles"]
                row["rtl"] = ts["cycles"]
                row["rtl_result"] = rec["result"]
                row["requests"] = ts.get("requests")
            per.setdefault(w, {})[tr] = row
    out["traces"] = per
    # does the policy ranking survive the corrections? fft_stream efficiency of every scheduler x page x map
    # around each shipped configuration, model as published against the model with all three corrections
    # (the read-pipeline extra measured on that width)
    import itertools
    from concurrent.futures import ProcessPoolExecutor
    rank = {}
    for w, cfg in SHIPPED.items():
        if "rd_pipeline_extra" not in out[w]:
            continue
        grid = list(itertools.product(("fcfs", "frfcfs"), ("open", "closed", "adaptive"), ("rbc", "brc", "xor")))
        fix = dict(b_after_queued=True, split_after_wlast=True, cap_lat=cfg.cap_lat + out[w]["rd_pipeline_extra"])
        cfgs = [replace(cfg, sched=a, page=b, amap=c) for a, b, c in grid]
        with ProcessPoolExecutor(min(12, len(cfgs))) as ex:
            pub = list(ex.map(model, cfgs))
            cor = list(ex.map(model, [replace(c, **fix) for c in cfgs]))
        names = ["/".join(g) for g in grid]
        order_p = sorted(range(len(grid)), key=lambda i: pub[i]["cycles"])
        order_c = sorted(range(len(grid)), key=lambda i: cor[i]["cycles"])
        rp = {i: k for k, i in enumerate(order_p)}
        rc = {i: k for k, i in enumerate(order_c)}
        nn = len(grid)
        rho = 1 - 6 * sum((rp[i] - rc[i]) ** 2 for i in range(nn)) / (nn * (nn * nn - 1))
        shipped = "/".join((cfg.sched, cfg.page, cfg.amap))
        rank[w] = {"configs": nn, "best_published": names[order_p[0]], "best_corrected": names[order_c[0]],
                   "spearman": round(rho, 3), "shipped": shipped,
                   "shipped_rank_published": rp[names.index(shipped)] + 1,
                   "shipped_rank_corrected": rc[names.index(shipped)] + 1,
                   "cycles": {n: [pub[i]["cycles"], cor[i]["cycles"]] for i, n in enumerate(names)}}
    out["ranking"] = rank
    (ROOT / "results" / "rtl_vs_model.json").write_text(json.dumps(out, indent=1) + "\n")
    md = ["# RTL against the policy model (Phase 11)", "",
          "Generated by `scripts/rtl_vs_model.py` from `results/rtl_vs_model.json`; do not edit by hand.", "",
          "The policy study (`docs/policy_study.md`) predicted the shipped configurations' FFT streaming rate with a",
          "cycle-level model of the controller (`model/mc_model.py`) replaying a trace recorded from the SoC",
          "(`model/traces/fft_stream.trace`: 16 FFT frames, 516 DMA bursts). Phase 11 replays the same trace,",
          "moved to SDRAM by the same placement code, into the RTL (`ctrl_trace_test`, `scripts/trace_stim.py`)",
          "with the model's elastic rule, and counts the same span: first recorded issue to last completion.", "",
          "| | Model as published | + the RTL's write path | + the RTL's read pipeline | RTL | RTL / published |",
          "| --- | --- | --- | --- | --- | --- |"]
    for w, r in out.items():
        if w not in SHIPPED:
            continue
        a, b, c = r["model_published"], r["model_rtl_write_path"], r["rtl"]
        e = r.get("model_rtl_write_path_and_read_pipeline")
        fe = f"{e['frames_per_s']:,} ({e['cycles']:,})" if e else "n/a"
        if c:
            md.append(f"| {w} frames/s (cycles) | {a['frames_per_s']:,} ({a['cycles']:,}) | {b['frames_per_s']:,} "
                      f"({b['cycles']:,}) | {fe} | {c['frames_per_s']:,} ({c['cycles']:,}) | "
                      f"{c['frames_per_s'] / a['frames_per_s']:.1%} |")
            md.append(f"| {w} read latency p99 (cycles) | {a['rd_lat_p99']} | {b['rd_lat_p99']} | "
                      f"{e['rd_lat_p99'] if e else 'n/a'} | {c['rd_lat_p99']} | |")
        else:
            md.append(f"| {w} | {a['frames_per_s']:,} | {b['frames_per_s']:,} | | not run | |")
    md += ["", "Every recorded trace, replayed the same way (cycles of the replayed span; error = model / RTL - 1):", "",
           "| Width | Trace | Requests | Model as published | + write path | + read pipeline | RTL | Error as published | Error with both |",
           "| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |"]
    for w, rows in per.items():
        for tr, x in rows.items():
            if "rtl" not in x:
                md.append(f"| {w} | {tr} | | {x['model_published']:,} | {x['model_rtl_write_path']:,} | | not run | | |")
                continue
            e = x.get("model_rtl_write_path_and_read_pipeline")
            md.append(f"| {w} | {tr} | {x['requests']} | {x['model_published']:,} | {x['model_rtl_write_path']:,} | "
                      f"{e:,} | {x['rtl']:,} | {x['model_published'] / x['rtl'] - 1:+.1%} | "
                      f"{(e / x['rtl'] - 1) if e else float('nan'):+.1%} |")
    if rank:
        md += ["", "Does the policy study's ranking survive the corrections? `fft_stream` cycles of every scheduler × page ×",
               "map around each shipped configuration (the rest as shipped), model as published against the corrected",
               "model:", "",
               "| Width | Configurations | Best as published | Best corrected | Shipped (rank published → corrected) | Rank correlation (Spearman) |",
               "| --- | ---: | --- | --- | --- | ---: |"]
        for w, k in rank.items():
            md.append(f"| {w} | {k['configs']} | {k['best_published']} | {k['best_corrected']} | {k['shipped']} "
                      f"({k['shipped_rank_published']} → {k['shipped_rank_corrected']}) | {k['spearman']} |")
        md += ["", "This checks the streaming axis only; the study's choice rule also weighed CPU latency on synthetic",
               "traffic, which the replay cannot reproduce (`docs/policy_study.md` §4)."]
    md += ["", "## What the difference is", "",
           "The model was written before the RTL (plan Phase 1). The comparison found three differences, each a",
           "fixed cost per request that accumulates along the trace (a request-by-request comparison of the",
           "replay's `TREQ` lines with the model shows the RTL falling behind steadily, not at one event).", "",
           "### The write path", "",
           "Two rules:", "",
           "1. **The RTL splits a write only after its last W beat is in the buffer** (`sdram_front.sv`, `ws_go`);",
           "   the model starts splitting at AW acceptance and lets each column burst wait for its own data. With",
           "   one column burst per cycle, a 16-beat write on ×16 (16 column bursts at BL 2) is buffered in 16",
           "   cycles and split in 16 more, so its B comes about 33 cycles after its AW instead of about 18.",
           "2. **The RTL sends B only when every column burst of the write is in the write queue** (`design.md`",
           "   §3.3, the condition that makes the read-after-write check complete); the model sent it two cycles",
           "   after the last W beat.", "",
           "The DMA keeps one write in flight, so the write latency is on the frame's critical path. Both rules are",
           "in the model as options (`Config.split_after_wlast`, `Config.b_after_queued`; both off reproduces the",
           "published study exactly). The B rule alone changes almost nothing",
           f"(×16: {out['x16']['model_b_rule_only']['frames_per_s']:,} frames/s): the write queue is rarely full on",
           "this traffic; the cost is the serial split.", "",
           "### The read pipeline", ""]
    for w, r in out.items():
        if w not in SHIPPED:
            continue
        if "rd_pipeline_extra" in r:
            md.append(f"- {w}: the trace's first read, which meets an idle controller, takes {r['rtl']['rd_first_lat']} "
                      f"cycles from AR handshake to first data in the RTL and {r['model_first_lat']['R']} in the model "
                      f"(first write: {r['rtl']['wr_first_lat']} against {r['model_first_lat']['W']}).")
    md += ["",
           "The model's fixed read pipeline was two guessed constants (`cmd_lat` 1, `cap_lat` 2). The RTL registers",
           "AR, splits it and queues it before the scheduler sees it, and returns data through the reorder buffer",
           "and an output register; the device itself registers a command one clock after the PHY does (the",
           "6.5 ns clock shift). The third column raises `cap_lat` by the measured difference.", "",
           "### What is left", ""]
    for w, r in out.items():
        if w not in SHIPPED:
            continue
        e, c = r.get("model_rtl_write_path_and_read_pipeline"), r["rtl"]
        if e and c:
            md.append(f"- {w}: {c['cycles'] - e['cycles']:,} cycles ({(c['cycles'] - e['cycles']) / c['cycles']:.1%} "
                      f"of the RTL's span) not attributed.")
    md += ["",
           "On the other recorded traces, which leave the memory idle part of the time, the corrected model is within "
           + f"{max(abs(x['model_rtl_write_path_and_read_pipeline'] / x['rtl'] - 1) for rows in per.values() for tr, x in rows.items() if tr != 'fft_stream' and 'rtl' in x and x.get('model_rtl_write_path_and_read_pipeline')):.1%}"
           + " of the RTL (table above), as a small fixed cost per request would be: it counts most where requests"
           " follow each other with no idle time.", "",
           "Two per-request differences remain that the model does not represent: the replay's master puts each",
           "request on the bus one cycle after it becomes issuable (the model accepts it in that cycle), and a",
           "write's B comes one cycle later than in the model with both write rules (the first write above). They",
           "are of the right size to account for it but were not modelled, so the remainder is reported, not",
           "explained.", "",
           "**Costed improvement (not built):** overlapping the write splitter with W arrival (each column burst",
           "issuable once its own data is in, as the model assumed). The model prices it as the difference between",
           "its first two columns: " + ", ".join(
               f"{w} {r['model_published']['frames_per_s'] - r['model_rtl_write_path']['frames_per_s']:,} frames/s"
               for w, r in out.items() if w in SHIPPED) + ". It needs a per-column-burst data-present check in the scheduler's",
           "write path.", ""]
    (ROOT / "docs" / "rtl_vs_model.md").write_text("\n".join(md) + "\n")
    for w, r in out.items():
        if w not in SHIPPED:
            continue
        print(w, {k: (v["frames_per_s"] if v else None) for k, v in r.items()
                  if k.startswith(("model_published", "model_rtl", "model_b", "rtl"))})


if __name__ == "__main__":
    main()
