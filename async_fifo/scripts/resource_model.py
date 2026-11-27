#!/usr/bin/env python3
"""resource_model.py -- closed-form register count versus synthesized count.

Model (N = ADDR_WIDTH, S = SYNC_STAGES, W = DATA_WIDTH):
  pointers      2 domains x (binary N+1 + Gray N+1)      = 4 (N + 1)
  flags         wfull, rempty                             = 2
  synchronizers 2 x S x (N + 1)
  FF_model      = (4 + 2S)(N + 1) + 2
  Gray MSB merge: G[N] == B[N], so a synthesis tool that merges equivalent
  flops keeps one of the two in each domain:  FF_merged = FF_model - 2
  memory        2^N x W bits: LUTRAM on Kintex-7 (no flops); flip-flops in the
                Sky130 flow (no RAM macro), so FF_sky130 = FF_merged + 2^N x W
  CDC overhead  = 2 S (N + 1) / FF_vivado (share of all flops spent on
                synchronizers, FPGA view)

EN_LEVEL adds no flops (the levels are combinational).
Input: results/param_sweep.json. Output: results/resource_model.json.
"""

from __future__ import annotations

import json

import afifo_lib as L


def main() -> int:
    sweep = json.loads((L.RESULTS / "param_sweep.json").read_text())
    rows = []
    for p in sweep["points"]:
        g = p["generics"]
        n, s, w = g["ADDR_WIDTH"], g.get("SYNC_STAGES", 2), g["DATA_WIDTH"]
        if p["top"] == "axis_async_fifo":
            w += 1  # TLAST bit stored with the word
        model = (4 + 2 * s) * (n + 1) + 2
        merged = model - 2
        sync = 2 * s * (n + 1)
        ff_v = int(p["vivado"]["ff"])
        # synthesis fanout replicas (*_rep cells) are not RTL flops
        rep = int(p["vivado"].get("ff_replicated") or 0)
        ff_s = int(p["sky130"]["ff"])
        rows.append({
            "name": p["name"], "top": p["top"], "data_width": w, "addr_width": n, "sync_stages": s,
            "ff_model": model, "ff_model_merged": merged, "ff_vivado": ff_v,
            "ff_vivado_replicated": rep, "ff_vivado_rtl": ff_v - rep,
            "vivado_minus_model": ff_v - merged, "vivado_rtl_minus_model": ff_v - rep - merged,
            "ff_sky130_model": merged + (1 << n) * w, "ff_sky130": ff_s,
            "sky130_minus_model": ff_s - (merged + (1 << n) * w),
            "sync_flops": sync, "cdc_share_of_ff_vivado": round(sync / ff_v, 4) if ff_v else None,
            "memory_bits": (1 << n) * w,
            "lut_as_memory": p["vivado"]["lut_mem"],
        })
    exact_v = sum(1 for r in rows if r["vivado_minus_model"] == 0)
    exact_v_rtl = sum(1 for r in rows if r["vivado_rtl_minus_model"] == 0)
    exact_s = sum(1 for r in rows if r["sky130_minus_model"] == 0)
    L.write_json(L.RESULTS / "resource_model.json",
                 {"schema": "rtl-resource-model-v1", "project": "async_fifo",
                  "model": "FF = (4 + 2S)(N + 1) + 2, minus 2 merged Gray MSB flops; Sky130 adds 2^N x W memory flops",
                  "points": len(rows), "vivado_exact": exact_v, "vivado_exact_excl_replicas": exact_v_rtl, "sky130_exact": exact_s, "rows": rows})
    for r in rows:
        print(f"{r['name']:14s} model {r['ff_model_merged']:4d} vivado {r['ff_vivado']:4d} "
              f"({r['vivado_minus_model']:+d}, {r['ff_vivado_replicated']} replicas)  sky130 model {r['ff_sky130_model']:6d} got {r['ff_sky130']:6d} "
              f"({r['sky130_minus_model']:+d})  cdc share {r['cdc_share_of_ff_vivado']}")
    print(f"exact: vivado {exact_v}/{len(rows)} ({exact_v_rtl} excluding replicas), sky130 {exact_s}/{len(rows)}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
