#!/usr/bin/env python3
"""Merge functional coverage over a UVM regression and report it (plan section 4.5).

    python3 scripts/coverage_report.py [--runs results/uvm_full_summary.json] [--write-doc]
    python3 scripts/coverage_report.py --cov <dir> --prefix xbar --json <file> --doc <file> [--write-doc]

The second form serves another bench built from the same VIP (rv_fft_soc's crossbar, scripts/run_xbar.py).

Every run of scripts/run_uvm.py leaves results/uvm/cov/<run_id>.txt with one line per named bin
("COVBIN <group> <bin> <count>[ EXCLUDED <reason>]", dv/common/cov_bins.svh). This script adds the
counts of every listed run (default: every ctrl* run present), and reports per group the bins hit,
the bins defined, and each bin never hit. Excluded bins are listed with their reason and do not count.
xsim's own coverage database cannot be merged here (xcrg needs a PRO licence: docs/uvm_qualification.md),
which is why the bins exist; each run also checks one cross against a real covergroup.

Writes results/coverage.json and, with --write-doc, the generated section of docs/coverage.md
(between the <!-- cov:begin --> and <!-- cov:end --> markers; the rest of the file is hand-written).
"""

import argparse
import json
import re
from collections import defaultdict
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
UNDEFINED = set()          # bins hit that no collector defined: a gap in the coverage model itself
COV = ROOT / "results" / "uvm" / "cov"


def load(run_ids, cov=COV):
    count = defaultdict(lambda: defaultdict(int))
    excluded = defaultdict(dict)
    runs_per_group = defaultdict(int)
    for rid in run_ids:
        f = cov / f"{rid}.txt"
        if not f.exists():
            continue
        seen = set()
        for ln in f.read_text().splitlines():
            u = re.match(r"COVBIN_UNDEFINED (\S+) (\S+)", ln)
            if u:
                UNDEFINED.add((u.group(1), u.group(2)))
            m = re.match(r"COVBIN (\S+) (\S+) (\d+)(?: EXCLUDED (.*))?$", ln)
            if not m:
                continue
            g, b, n, why = m.group(1), m.group(2), int(m.group(3)), m.group(4)
            count[g][b] += n
            if why:
                excluded[g][b] = why
            seen.add(g)
        for g in seen:
            runs_per_group[g] += 1
    return count, excluded, runs_per_group


def summarise(count, excluded, runs_per_group):
    out = {}
    for g in sorted(count):
        bins = count[g]
        live = [b for b in bins if b not in excluded[g]]
        hit = [b for b in live if bins[b] > 0]
        out[g] = {"runs": runs_per_group[g], "defined": len(live), "hit": len(hit),
                  "pct": round(100.0 * len(hit) / len(live), 1) if live else 100.0,
                  "holes": sorted(b for b in live if bins[b] == 0),
                  "excluded": dict(sorted(excluded[g].items())),
                  "min_hits": min((bins[b] for b in live), default=0),
                  "counts": dict(sorted(bins.items()))}
    return out


def markdown(summ, run_ids):
    tot_d = sum(v["defined"] for v in summ.values())
    tot_h = sum(v["hit"] for v in summ.values())
    lines = [f"Merged over {len(run_ids)} runs. Total: {tot_h} of {tot_d} bins hit "
             f"({100.0 * tot_h / max(tot_d, 1):.1f} %).", "",
             "| Group | Runs | Bins hit | Defined | % | Fewest hits on a bin | Holes |",
             "| --- | --- | --- | --- | --- | --- | --- |"]
    for g, v in summ.items():
        holes = ", ".join(f"`{h}`" for h in v["holes"]) if v["holes"] else "none"
        lines.append(f"| `{g}` | {v['runs']} | {v['hit']} | {v['defined']} | {v['pct']} | {v['min_hits']} | {holes} |")
    if UNDEFINED:
        lines += ["", "Bins hit without being defined (the coverage model is missing them): " +
                  ", ".join(f"`{g}:{b}`" for g, b in sorted(UNDEFINED))]
    exc = [(g, b, r) for g, v in summ.items() for b, r in v["excluded"].items()]
    if exc:
        lines += ["", "Excluded bins:", "", "| Group | Bin | Reason |", "| --- | --- | --- |"]
        lines += [f"| `{g}` | `{b}` | {r} |" for g, b, r in exc]
    return "\n".join(lines) + "\n"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--runs", help="suite summary JSON(s), comma separated (default: every ctrl* run present)")
    ap.add_argument("--write-doc", action="store_true")
    ap.add_argument("--cov", type=Path, default=COV, help="directory of <run_id>.txt bin dumps")
    ap.add_argument("--prefix", default="ctrl", help="runs whose id starts with this (when --runs is not given)")
    ap.add_argument("--json", type=Path, default=ROOT / "results" / "coverage.json")
    ap.add_argument("--doc", type=Path, default=ROOT / "docs" / "coverage.md")
    a = ap.parse_args()
    if a.runs:
        run_ids = []
        for p in a.runs.split(","):
            run_ids += json.loads(Path(p).read_text())["records"]
    else:
        run_ids = sorted(f.stem for f in a.cov.glob(f"{a.prefix}*.txt"))
    summ = summarise(*load(run_ids, a.cov))
    a.json.write_text(json.dumps({"runs": len(run_ids), "groups": summ,
                                                                 "undefined": sorted(f"{g}:{b}" for g, b in UNDEFINED)},
                                                                indent=1) + "\n")
    md = markdown(summ, run_ids)
    print(md)
    if a.write_doc:
        doc = a.doc
        text = doc.read_text()
        new = re.sub(r"(<!-- cov:begin -->\n).*?(<!-- cov:end -->)", lambda m: m.group(1) + md + m.group(2), text,
                     flags=re.S)
        doc.write_text(new)


if __name__ == "__main__":
    main()
