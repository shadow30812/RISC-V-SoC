#!/usr/bin/env python3
"""repro_check.py -- same seed -> identical transaction log (CI).

Runs the baseline harness twice with the same seed and once with another
seed, for three profiles. Passes when, for every profile:
  - the two same-seed runs agree on txn_hash (FNV-1a over every accepted
    write and read: kind, time in ps, data) and on every count, and
  - the different-seed run produces a different hash (the hash actually
    depends on the stimulus).

Output: results/repro.json. Exit status 1 on any mismatch.
"""

from __future__ import annotations

import afifo_lib as L

CASES = ((10, "w7_r13", 4242), (8, "w100M_r99M5", 4343), (7, "w5_r11", 4444))


def main() -> int:
    exe = L.build("tb_async_fifo", {"DATA_WIDTH": 32, "ADDR_WIDTH": 4, "SYNC_STAGES": 2,
                                    "EN_LEVEL": 1, "DUT_KIND": 0})
    out = L.RESULTS / "repro"
    out.mkdir(parents=True, exist_ok=True)
    rows = []
    ok = True
    for prof, clk, seed in CASES:
        wper, rper, _ = L.CLOCK_MATRIX[clk]
        runs = []
        for tag, sd in (("a", seed), ("b", seed), ("c", seed + 1)):
            d = L.run(exe, {"SEED": sd, "PROFILE": prof, "WRITES": 3000, "WPER_PS": wper,
                            "RPER_PS": rper}, out / f"{prof}_{tag}.json", out / f"{prof}_{tag}.log")
            runs.append(d)
        same = runs[0]["txn_hash"] == runs[1]["txn_hash"] and runs[0]["counts"] == runs[1]["counts"]
        differs = runs[0]["txn_hash"] != runs[2]["txn_hash"]
        ok &= same and differs and all(r["result"] == "PASS" for r in runs)
        rows.append({"profile": L.PROFILES[prof], "clock": clk, "seed": seed,
                     "hash_a": runs[0]["txn_hash"], "hash_b": runs[1]["txn_hash"],
                     "hash_other_seed": runs[2]["txn_hash"], "same_seed_identical": same,
                     "other_seed_differs": differs})
        print(f"{L.PROFILES[prof]:12s} seed {seed}: {runs[0]['txn_hash']} / {runs[1]['txn_hash']} "
              f"(other seed {runs[2]['txn_hash']}) -> {'OK' if same and differs else 'MISMATCH'}")
    L.write_json(L.RESULTS / "repro.json", {"schema": "rtl-repro-v1", "project": "async_fifo",
                                            "pass": ok, "cases": rows})
    return 0 if ok else 1


if __name__ == "__main__":
    raise SystemExit(main())
