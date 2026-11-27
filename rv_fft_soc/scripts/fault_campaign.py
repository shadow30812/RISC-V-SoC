#!/usr/bin/env python3
"""System-level fault campaign: which layer catches each injected fault.

    python3 scripts/fault_campaign.py [--run] [--jobs 4]

--run executes scripts/run_system.py --suite faults first; otherwise the
existing records in results/system/fault_*.json are tabulated. With
SOC_CORE=v2m_dma the DMA SoC's records (suite faults_dma) are tabulated into
results/core_v2m_dma/. Layers:
  firmware    the firmware's own checks failed (TIMER.TEST FAIL signature or no
              signature)
  scoreboard  the bench's end-to-end stream scoreboard (every beat written into
              a stream FIFO comes out once, in order) saw a mismatch
  assertions  a bound checker failed (Project 1's FIFO checkers, which include
              the pointer-continuity checks of the fault variants, Project 2's
              FFT checkers, the SoC's protocol and bridge checkers)
For each configuration: runs, runs where any layer flagged the fault, per-layer
counts and the earliest clk_cpu cycle at which each layer flagged it. The
correct skewed_gray_cdc is the control: it must never be flagged.
Writes results/fault_campaign.json and results/fault_campaign.md.
"""

import argparse
import collections
import json
import re
import sys

import soclib


def classify(run_id):
    """-> (fault, ratio, skew)"""
    ratio = run_id.split("@")[1]
    if run_id.startswith("fault_double_issue"):
        return "mmio2axil_double_issue", ratio, None
    # Project 5 (SOC_CORE=v2m_dma, suite faults_dma): the DMA faults, and the RX FIFO faults with DMA firmware
    m = re.match(r"fault_(dma_drop_wlast|dma_reissue)_", run_id)
    if m:
        return m.group(1), ratio, None
    m = re.match(r"fault_dma_(broken_binary_cdc|broken_sync_cdc|skewed_gray_cdc)_.*_skew(\d+)_s\d+$", run_id.split("@")[0])
    if m:
        return m.group(1) + " (DMA)", ratio, int(m.group(2))
    m = re.match(r"fault_(broken_binary_cdc|broken_sync_cdc|skewed_gray_cdc)_.*_skew(\d+)_s\d+$", run_id.split("@")[0])
    return m.group(1), ratio, int(m.group(2))


def tabulate():
    groups = collections.OrderedDict()
    for f in sorted((soclib.RESULTS / "system").glob("fault_*.json")):
        r = json.loads(f.read_text())
        fault, ratio, skew = classify(r["run_id"])
        c = r["counts"]
        g = groups.setdefault((fault, ratio, skew), {"fault": fault, "ratio": ratio, "skew_ps": skew, "runs": 0,
                                                    "flagged": 0, "firmware": 0, "scoreboard": 0, "assertions": 0,
                                                    "first_cycle": {}, "control": fault.startswith("skewed_gray_cdc"),
                                                    "as_expected": 0})
        fw = bool(c.get("fw_detect"))
        sb = c.get("sb_mismatches", 0) > 0
        sva = c.get("assert_failures", 0) > 0
        g["runs"] += 1
        g["flagged"] += int(fw or sb or sva)
        g["firmware"] += int(fw)
        g["scoreboard"] += int(sb)
        g["assertions"] += int(sva)
        g["as_expected"] += int(r["result"] == "PASS")
        for layer, key, on in (("firmware", "fw_cycle", fw), ("scoreboard", "sb_cycle", sb),
                               ("assertions", "sva_cycle", sva)):
            cyc = c.get(key, -1)
            if on and cyc is not None and cyc >= 0:
                g["first_cycle"][layer] = min(g["first_cycle"].get(layer, cyc), cyc)
    rows = list(groups.values())
    faults = [g for g in rows if not g["control"]]
    summary = {
        "schema": "rv_fft_soc-fault-campaign-v1", "rows": rows,
        "injected_runs": sum(g["runs"] for g in faults),
        "detected_runs": sum(g["flagged"] for g in faults),
        "control_runs": sum(g["runs"] for g in rows if g["control"]),
        "control_flagged": sum(g["flagged"] for g in rows if g["control"]),
        "by_fault": {f: {"runs": sum(g["runs"] for g in faults if g["fault"] == f),
                         "detected": sum(g["flagged"] for g in faults if g["fault"] == f),
                         "firmware": sum(g["firmware"] for g in faults if g["fault"] == f),
                         "scoreboard": sum(g["scoreboard"] for g in faults if g["fault"] == f),
                         "assertions": sum(g["assertions"] for g in faults if g["fault"] == f)}
                     for f in sorted({g["fault"] for g in faults})},
    }
    (soclib.RESULTS / "fault_campaign.json").write_text(json.dumps(summary, indent=1) + "\n")
    md = ["| Fault | Clock ratio | Skew (ps) | Runs | Flagged | Firmware | Scoreboard | Assertions | First flag (clk_cpu cycle) |",
          "| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |"]
    for g in rows:
        first = ", ".join(f"{k} {v}" for k, v in sorted(g["first_cycle"].items())) or "-"
        md.append(f"| {g['fault']}{' (control)' if g['control'] else ''} | {g['ratio']} | "
                  f"{g['skew_ps'] if g['skew_ps'] is not None else '-'} | {g['runs']} | {g['flagged']} | "
                  f"{g['firmware']} | {g['scoreboard']} | {g['assertions']} | {first} |")
    md.append("")
    md.append(f"Injected-fault runs flagged: {summary['detected_runs']} / {summary['injected_runs']}; "
              f"control runs flagged: {summary['control_flagged']} / {summary['control_runs']}.")
    (soclib.RESULTS / "fault_campaign.md").write_text("\n".join(md) + "\n")
    return summary, "\n".join(md)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--run", action="store_true")
    ap.add_argument("--jobs", type=int, default=4)
    a = ap.parse_args()
    if a.run:
        import run_system
        run_system.run_suite("faults", jobs=a.jobs, quiet=True)
    s, md = tabulate()
    print(md)
    return 0 if s["control_flagged"] == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
