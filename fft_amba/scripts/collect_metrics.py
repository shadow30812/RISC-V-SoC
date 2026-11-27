#!/usr/bin/env python3
"""Merge every script output under results/ into results/results.json.

Each section records the file it was read from (provenance), so every number
in docs/results.md and the README traces to a script output.
"""
from __future__ import annotations

import glob
import json
import pathlib
import sys

ROOT = pathlib.Path(__file__).resolve().parents[1]
R = ROOT / "results"


def load(name):
    p = R / name
    return json.loads(p.read_text()) if p.exists() else None


def regression_numerics():
    """Error statistics of the long random-stream runs ('throughput' label),
    one per N, from the full regression's per-run JSON files."""
    rows = []
    for f in sorted(glob.glob(str(R / "regression" / "full" / "*_throughput_*.json"))):
        d = json.loads(open(f).read())
        num = d.get("numerical", {})
        if not num:
            continue
        rows.append({"n": d["config"]["n"], "frames": d["counts"]["frames_out"],
                     "out_shift": d["stimulus"]["shifts"][0],
                     "port_snr_db": num["snr_db"], "port_max_abs_error": num["max_abs_error"],
                     "port_rms_error": num["rms_error"], "port_max_rel_error": num["max_rel_error"],
                     "core_snr_db": num["core_snr_db"], "core_max_abs_error": num["core_max_abs_error"],
                     "python_bitexact": num.get("python_bitexact"),
                     "source": str(pathlib.Path(f).relative_to(ROOT))})
    return sorted(rows, key=lambda r: r["n"])


def main() -> int:
    out = {"schema": "fft_amba-results-v1"}
    full = load("regression/full_summary.json")
    unit = load("regression/unit_summary.json")
    out["verification"] = {"full": full, "unit": unit, "mutation": load("mutation_test.json"),
                           "source": ["results/regression/full_summary.json",
                                      "results/regression/unit_summary.json",
                                      "results/mutation_test.json"]}
    ps = load("precision_sweep.json")
    if ps:
        pts = [p for p in ps["points"] if p["log2n"] == 8 and p["tw_width"] == 16]
        out["precision"] = {"chosen": ps["chosen"], "rule": ps["rule"],
                            "n256_tw16": pts, "no_guard_bit": ps["no_guard_bit"],
                            "tw_at_w22": [p for p in ps["points"] if p["log2n"] == 8 and p["w_int"] == 22
                                          and p["round_mode"] == "half_even" and p["schedule"] == "grow_first"],
                            "source": "results/precision_sweep.json"}
    out["theory_vs_measured"] = {"rows": load("theory_vs_measured.json"),
                                 "source": "results/theory_vs_measured.json"}
    out["spectral"] = {"rows": load("spectral_metrics.json"), "source": "results/spectral_metrics.json"}
    sc = load("scaler_study.json")
    if sc:
        out["scaler"] = {"config": sc["config"],
                         "summary": {k: v["summary"] for k, v in sc["classes"].items()},
                         "source": "results/scaler_study.json"}
    out["regression_numerics"] = regression_numerics()
    out["throughput_latency"] = dict(load("throughput_latency.json") or {},
                                     source="results/throughput_latency.json")
    out["synthesis"] = dict(load("synthesis.json") or {}, source="results/synthesis.json")
    out["energy"] = dict(load("energy.json") or {}, source="results/energy.json")
    out["vendor"] = dict(load("vendor_compare.json") or {}, source="results/vendor_compare.json")
    out["twiddles"] = dict(load("twiddle_report.json") or {}, source="results/twiddle_report.json")
    (R / "results.json").write_text(json.dumps(out, indent=1) + "\n")
    print("wrote results/results.json")
    return 0


if __name__ == "__main__":
    sys.exit(main())
