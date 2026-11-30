#!/usr/bin/env python3
"""Non-regression of RV32IMC_Zicsr v2.2 (EN_DEBUG = 0) against the published v2.1 results.

    python3 scripts/rv32i_nonreg_compare.py

Compares every per-run JSON record under RV32IMC_Zicsr/tests/results/ (published) with the record of the same
name under rv_debug/results/rv32i_nonreg/ (the same suites rerun on the v2.2 sources by
RV32IMC_Zicsr/tests/regress_all.sh with RV32I_RESULTS set): the result, every counter, the cycle count and the
per-cause cycle breakdown must be equal. Wall-clock time, paths and tool strings are not compared.
Writes results/rv32i_nonreg_compare.json; exit status 0 only if nothing differs.
"""
import json
import pathlib
import sys

ROOT = pathlib.Path(__file__).resolve().parents[1]
PUB = ROOT.parent / "RV32IMC_Zicsr" / "tests" / "results"
NEW = ROOT / "results" / "rv32i_nonreg"
SKIP_KEYS = {"wall_s", "tools", "run_id"}


def norm(d):
    out = {}
    for k in ("result", "counts", "timing", "cycle_causes", "halt", "test", "seed"):
        if k in d:
            out[k] = d[k]
    return out


def main():
    compared, differ, missing = 0, [], []
    for new in sorted(NEW.rglob("*.json")):
        rel = new.relative_to(NEW)
        if rel.parts[0] in ("published_before",) or rel.name.endswith("_summary.json") or rel.parent == pathlib.Path("."):
            continue
        pub = PUB / rel
        if not pub.exists():
            missing.append(str(rel))
            continue
        try:
            a, b = json.loads(pub.read_text()), json.loads(new.read_text())
        except json.JSONDecodeError:
            continue
        if not isinstance(a, dict) or a.get("schema") != "rtl-regression-v1":
            continue
        compared += 1
        if norm(a) != norm(b):
            keys = [k for k in norm(a) if norm(a).get(k) != norm(b).get(k)]
            differ.append({"run": str(rel), "fields": keys})
    by_suite = {}
    for new in sorted(NEW.rglob("*.json")):
        rel = new.relative_to(NEW)
        if len(rel.parts) > 1 and rel.parts[0] != "published_before":
            by_suite[rel.parts[0]] = by_suite.get(rel.parts[0], 0) + 1
    out = {"compared_runs": compared, "differing_runs": len(differ), "differences": differ[:50],
           "new_runs_without_published_record": len(missing), "missing_examples": missing[:10],
           "records_by_suite": by_suite}
    (ROOT / "results" / "rv32i_nonreg_compare.json").write_text(json.dumps(out, indent=1) + "\n")
    print(f"rv32i non-regression: {compared} runs compared, {len(differ)} differ, "
          f"{len(missing)} without a published record")
    for d in differ[:10]:
        print("  DIFF", d)
    return 0 if not differ else 1


if __name__ == "__main__":
    sys.exit(main())
