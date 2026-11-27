#!/usr/bin/env python3
"""mutation_test.py -- injected validation defects: can the checks fail?

Each mutant is one textual edit of a copy of the RTL (the original files are
never touched). Every mutant is built into the standard harness and run on a
small matrix; the script records whether the defect was detected and by which
layer:

  scoreboard   data mismatch, overflow, underflow or missing words
  assertion    any SVA failure (async_fifo_sva, gray_chk_sva, cdc_sync_sva,
               rst_sync_sva, axis_protocol_sva)
  watchdog     no progress (deadlock)
  monitor      monitor counts disagree with the DUT's pointers

and the earliest detection time. A mutant that no layer detects is reported
as SURVIVED: that is a hole in the verification, not a pass.

Output: results/mutation_test.json
"""

from __future__ import annotations

import concurrent.futures as cf
import pathlib
import shutil

import afifo_lib as L

# name -> (file, original text, mutated text, description)
MUTANTS = {
    "M1_full_no_msb_invert": (
        "rtl/wptr_full.sv",
        "{~rptr_gray_sync[ADDR_WIDTH:ADDR_WIDTH-1],",
        "{rptr_gray_sync[ADDR_WIDTH:ADDR_WIDTH-1],",
        "wrong full detection: full compare without inverting the two Gray MSBs"),
    "M2_full_binary_style": (
        "rtl/wptr_full.sv",
        "{~rptr_gray_sync[ADDR_WIDTH:ADDR_WIDTH-1],\n      rptr_gray_sync[ADDR_WIDTH-2:0]}",
        "{~rptr_gray_sync[ADDR_WIDTH], rptr_gray_sync[ADDR_WIDTH-1:0]}",
        "wrong full detection: binary-style rule (invert only the MSB) applied to Gray"),
    "M3_empty_current_ptr": (
        "rtl/rptr_empty.sv",
        "assign rempty_val = (rptr_gray_next == wptr_gray_sync);",
        "assign rempty_val = (rptr_gray == wptr_gray_sync);",
        "wrong empty detection: compares the current instead of the next read pointer"),
    "M4_gray_shift_left": (
        "rtl/gray_pkg.sv",
        "return b ^ (b >> 1);",
        "return b ^ (b << 1);",
        "wrong Gray conversion: b ^ (b << 1)"),
    "M5_sync_width_n": (
        "rtl/async_fifo.sv",
        "  // wptr: wclk -> rclk\n  cdc_sync #(\n      .WIDTH (ADDR_WIDTH + 1),",
        "  // wptr: wclk -> rclk\n  cdc_sync #(\n      .WIDTH (ADDR_WIDTH),",
        "wrong pointer width: write-pointer synchronizer drops the wrap MSB"),
    "M6_no_synchronizer": (
        "rtl/cdc_sync.sv",
        "assign dout = sync_pipeline[STAGES-1];",
        "assign dout = din;",
        "bad synchronizer: the pointer crosses with no flops at all"),
    "M7_inc_ignores_full": (
        "rtl/wptr_full.sv",
        "assign wptr_bin_next = wptr_bin + (ADDR_WIDTH + 1)'(winc && !wfull);",
        "assign wptr_bin_next = wptr_bin + (ADDR_WIDTH + 1)'(winc);",
        "increment under the wrong condition: write pointer advances while full"),
    "M8_rempty_reset_0": (
        "rtl/rptr_empty.sv",
        "rempty    <= 1'b1;  // Start at empty obv",
        "rempty    <= 1'b0;  // Start at empty obv",
        "reset sequencing: empty flag resets to 0"),
    "M9_waddr_from_gray": (
        "rtl/wptr_full.sv",
        "assign waddr = wptr_bin[ADDR_WIDTH-1:0];",
        "assign waddr = wptr_gray[ADDR_WIDTH-1:0];",
        "address extraction: write address taken from the Gray pointer"),
    "M10_rd_level_plus1": (
        "rtl/async_fifo.sv",
        "(ADDR_WIDTH + 1)'(gray_pkg::gray2bin(gray_pkg::MAX_W'(wptr_gray_sync))) -\n                        rptr_bin;",
        "(ADDR_WIDTH + 1)'(gray_pkg::gray2bin(gray_pkg::MAX_W'(wptr_gray_sync))) -\n                        rptr_bin + 1'b1;",
        "off-by-one occupancy: rd_level overstates available data by one"),
    "M11_mem_write_ungated": (
        "rtl/fifo_mem.sv",
        "always_ff @(posedge wclk) if (winc && !wfull) mem[waddr] <= wdata;",
        "always_ff @(posedge wclk) if (winc) mem[waddr] <= wdata;",
        "memory write not gated by full: a rejected write overwrites the oldest word"),
}

MATRIX = [(clk, prof) for clk in ("w5_r11", "w11_r7", "w100M_r99M5") for prof in (10, 7, 8)]


def make_flist(name: str, file: str, old: str, new: str) -> pathlib.Path:
    d = L.BUILD / "mut" / name
    if d.exists():
        shutil.rmtree(d)
    (d / "rtl").mkdir(parents=True)
    for p in (L.ROOT / "rtl").glob("*.sv"):
        shutil.copy(p, d / "rtl" / p.name)
    tgt = d / "rtl" / pathlib.Path(file).name
    txt = tgt.read_text()
    if txt.count(old) != 1:
        raise RuntimeError(f"{name}: pattern found {txt.count(old)} times in {file}")
    tgt.write_text(txt.replace(old, new))
    lines = []
    for ln in L.file_list(L.TB_FILES):
        if ln.startswith("../rtl/"):
            ln = str((d / "rtl" / pathlib.Path(ln).name).relative_to(L.SIM))
        lines.append(ln)
    fl = d / "files.f"
    fl.write_text("\n".join(lines) + "\n")
    return fl


def main() -> int:
    out = L.RESULTS / "mutation"
    out.mkdir(parents=True, exist_ok=True)
    params = {"DATA_WIDTH": 32, "ADDR_WIDTH": 4, "SYNC_STAGES": 2, "EN_LEVEL": 1, "DUT_KIND": 0}
    exes = {}
    for name, (file, old, new, _) in MUTANTS.items():
        fl = make_flist(name, file, old, new)
        exes[name] = L.build("tb_async_fifo", params, flist=fl, tag_prefix=f"mut_{name}_",
                             quiet=False)

    jobs = [(m, clk, prof, 50000 + 100 * i + j)
            for i, m in enumerate(MUTANTS) for j, (clk, prof) in enumerate(MATRIX)]

    def one(job):
        m, clk, prof, seed = job
        wper, rper, _ = L.CLOCK_MATRIX[clk]
        rid = f"{m}_{clk}_{L.PROFILES[prof]}_s{seed}"
        d = L.run(exes[m], {"SEED": seed, "PROFILE": prof, "WRITES": 1500, "WPER_PS": wper,
                            "RPER_PS": rper, "TIMEOUT_CYC": 4000},
                  out / f"{rid}.json", out / f"{rid}.log")
        return m, clk, prof, seed, d

    res = {m: {"description": MUTANTS[m][3], "file": MUTANTS[m][0], "runs": 0, "detected_runs": 0,
               "by_layer": {"scoreboard": 0, "assertion": 0, "watchdog": 0, "monitor": 0},
               "first_detect_ns": None} for m in MUTANTS}
    with cf.ThreadPoolExecutor(max_workers=8) as ex:
        for m, clk, prof, seed, d in ex.map(one, jobs):
            r = res[m]
            r["runs"] += 1
            c = d.get("counts", {})
            t = d.get("timing", {})
            layers = {
                "scoreboard": c.get("check_failures", 0) > 0,
                "assertion": c.get("assert_failures", 0) > 0,
                "watchdog": c.get("deadlock", 0) > 0,
                "monitor": c.get("monitor_inconsistent", 0) > 0,
            }
            if d.get("result") != "PASS":
                r["detected_runs"] += 1
            for k, v in layers.items():
                r["by_layer"][k] += int(v)
            times = [x for x in (t.get("first_fail_ns", -1), t.get("first_sva_fail_ns", -1))
                     if x is not None and x >= 0]
            if times:
                tt = min(times)
                r["first_detect_ns"] = tt if r["first_detect_ns"] is None else min(r["first_detect_ns"], tt)

    detected = sum(1 for r in res.values() if r["detected_runs"] > 0)
    for r in res.values():
        r["status"] = "DETECTED" if r["detected_runs"] > 0 else "SURVIVED"
    summary = {"schema": "rtl-mutation-v1", "project": "async_fifo", "config": params,
               "matrix": [{"clock": c, "profile": L.PROFILES[p]} for c, p in MATRIX],
               "mutants": len(MUTANTS), "detected": detected, "results": res}
    L.write_json(L.RESULTS / "mutation_test.json", summary)
    for m, r in res.items():
        print(f"{m:26s} {r['status']:9s} {r['detected_runs']}/{r['runs']} runs  layers {r['by_layer']}")
    print(f"mutants detected: {detected}/{len(MUTANTS)}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
