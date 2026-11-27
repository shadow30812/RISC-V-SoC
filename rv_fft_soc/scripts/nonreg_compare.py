#!/usr/bin/env python3
"""Non-regression check: compare system run records with a saved reference, counter by counter.

    python3 scripts/nonreg_compare.py <reference dir> <new dir> [--json out.json] [--allow key,...]

Every record (*.json with a run_id) of the reference must exist in the new directory with the same result,
the same first-failure text, and every counter in "counts" equal (cycles, both clock domains' times, MMIO
loads and stores, the longest MMIO stall, FFT samples and frames, each detection layer's first cycle, ...).
A new record that is not newer than its reference copy counts as missing: it was not produced by a new
run (a suite that failed to build leaves the old records in place, and would otherwise compare as
identical to themselves). Wall-clock time is not compared. --allow names counters whose differences are
reported but accepted
(each must be explained where the result is published). Exit status 1 on any unaccepted difference.
Used for Project 7 (rv_fft_soc v2.2: docs/sdram_integration.md section 6); Project 5 made the same
comparison against results/pre_p5_system/ (docs/dma_results.md).
"""

import argparse
import json
import pathlib
import sys


def load(d):
    out = {}
    for f in sorted(pathlib.Path(d).glob("*.json")):
        rec = json.loads(f.read_text())
        if isinstance(rec, dict) and "run_id" in rec and "counts" in rec:
            rec["_mtime"] = f.stat().st_mtime
            out[rec["run_id"]] = rec
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("ref")
    ap.add_argument("new")
    ap.add_argument("--json")
    ap.add_argument("--allow", default="")
    ap.add_argument("--only", default="", help="compare only run_ids containing one of these (comma list)")
    a = ap.parse_args()
    allow = {k for k in a.allow.split(",") if k}
    ref, new = load(a.ref), load(a.new)
    if a.only:
        keep = [s for s in a.only.split(",") if s]
        ref = {k: v for k, v in ref.items() if any(s in k for s in keep)}
    rows, missing, bad, accepted = [], [], 0, 0
    for rid, r in ref.items():
        n = new.get(rid)
        if n is None or n["_mtime"] <= r["_mtime"]:
            missing.append(rid)
            continue
        diffs = {}
        for k in ("result", "first_failure"):
            if r.get(k) != n.get(k):
                diffs[k] = [r.get(k), n.get(k)]
        for k in sorted(set(r["counts"]) | set(n["counts"])):
            if r["counts"].get(k) != n["counts"].get(k):
                diffs[k] = [r["counts"].get(k), n["counts"].get(k)]
        hard = {k: v for k, v in diffs.items() if k not in allow}
        bad += bool(hard)
        accepted += bool(diffs) and not hard
        if diffs:
            rows.append({"run_id": rid, "differences": diffs, "accepted": not hard})
    summary = {"reference": a.ref, "new": a.new, "compared": len(ref) - len(missing), "missing": missing,
               "identical": len(ref) - len(missing) - len(rows), "accepted_differences": accepted,
               "unaccepted_differences": bad, "allowed_keys": sorted(allow), "rows": rows}
    for row in rows:
        print(("accepted " if row["accepted"] else "DIFF     ") + row["run_id"] + "  " +
              ", ".join(f"{k}: {v[0]} -> {v[1]}" for k, v in row["differences"].items())[:300])
    for m in missing:
        print("MISSING  " + m + "  (no record newer than the reference)")
    print(f"{summary['compared']} compared: {summary['identical']} identical, {accepted} with accepted differences, "
          f"{bad} with other differences, {len(missing)} missing")
    if a.json:
        pathlib.Path(a.json).write_text(json.dumps(summary, indent=1) + "\n")
    sys.exit(1 if bad or missing else 0)


if __name__ == "__main__":
    main()
