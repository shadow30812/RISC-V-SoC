#!/usr/bin/env python3
"""Model prediction for the configurations the RTL actually resets to (Phase 1 follow-up).

    python3 scripts/predict_defaults.py

The policy study (docs/policy_study.md) chose each parameter on its own axis: scheduler, page policy,
map and BL on a grid run with 16-entry queues and watermarks 12/4; queue depth on an axis where the
watermarks scale with the depth (3/4 and 1/4: 6/2 at 8 entries). Its published x32 prediction came
from the grid, i.e. with 16-entry queues, while x32 ships with 8 entries and watermarks 12/4 (a high
watermark the 8-entry queue cannot reach: writes go when no read can, or by the age cap). This script
runs mc_model on the exact reset configuration of each width (sdram_csr.sv / sdram_ctrl_top.sv) and on
the combinations that explain the difference, on the same traces and replay as the study, and writes
results/policy_defaults.json. The numbers in docs/policy_study.md 6.6 come from this file.
"""

import json
import sys
from dataclasses import asdict, replace
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts"))
import policy_sweep as P  # noqa: E402

M = P.M
BASE = M.Config()

CONFIGS = {
    # as shipped (reset values of CONTROL, MODE, POLICY, ADDR_MAP and the queue-depth parameters)
    "x16 shipped": replace(BASE, dq=16, sched="fcfs", page="open", amap="xor", bl=2, rq=16, wq=16, wm_hi=12, wm_lo=4),
    "x32 shipped (q8 wm12/4)": replace(BASE, dq=32, sched="frfcfs", page="open", amap="rbc", bl=2, rq=8, wq=8,
                                       wm_hi=12, wm_lo=4),
    # what the study published for x32 (its grid ran with 16-entry queues)
    "x32 as published (q16 wm12/4)": replace(BASE, dq=32, sched="frfcfs", page="open", amap="rbc", bl=2, rq=16, wq=16,
                                             wm_hi=12, wm_lo=4),
    # 8-entry queues with the watermarks the depth axis used (3/4 and 1/4 of the depth)
    "x32 q8 wm6/2 (depth-axis watermarks)": replace(BASE, dq=32, sched="frfcfs", page="open", amap="rbc", bl=2, rq=8,
                                                    wq=8, wm_hi=6, wm_lo=2),
}


def main():
    out = {}
    for name, cfg in CONFIGS.items():
        res = {}
        for tr in ("fft_stream", "mixed_t64"):
            r = P.run_job(P.job(tr, cfg))
            res[tr] = {"efficiency": r["efficiency"], "cycles": r["cycles"], "lat_p99": r["lat_p99"],
                       "cpu_lat_p99": r["cpu_lat_p99"], "row_hit": r["row_hit"], "violations": r["violations"]}
            if tr == "fft_stream":
                res[tr]["frames_per_s"] = round(P.frames_per_s(r))
        out[name] = {"cfg": asdict(cfg), "results": res}
        s, m = res["fft_stream"], res["mixed_t64"]
        print(f"{name:34s} fft_stream {s['frames_per_s']:>8,} frames/s eff {s['efficiency']:.3f}  "
              f"mixed_t64 p99 {m['lat_p99']} cpu p99 {m['cpu_lat_p99']}  violations {s['violations'] + m['violations']}")
    (ROOT / "results" / "policy_defaults.json").write_text(json.dumps(out, indent=1) + "\n")


if __name__ == "__main__":
    main()
