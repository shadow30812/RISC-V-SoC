#!/usr/bin/env python3
"""Mutation test of the verification environment.

Each mutant is a copy of rtl/ with one deliberate, plausible bug.  The
full-accelerator bench must FAIL on every mutant (a surviving mutant means
a verification hole).  Mutants run against an error-injection vector set
(premature/missing TLAST, extra samples) with random valid/ready and
mid-frame SCALE writes, N = 64.  Writes results/mutation_test.json.
"""
from __future__ import annotations

import json
import pathlib
import shutil
import subprocess
import sys

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import fftlib  # noqa: E402
from fftlib import ROOT  # noqa: E402

sys.path.insert(0, str(ROOT / "python"))
import run_reference  # noqa: E402

MUTANTS = {
    "reorder_wrong_map": ("reorder_buffer.sv", "assign raddr    = rd_mode ? rd_cnt : bitrev(rd_cnt);",
                          "assign raddr    = rd_mode ? bitrev(rd_cnt) : rd_cnt;"),
    "reorder_ready_off_by_one": ("reorder_buffer.sv", "assign in_ready = ahead ? (rd_cnt > wr_cnt) : 1'b1;",
                                 "assign in_ready = ahead ? (rd_cnt >= wr_cnt) : 1'b1;"),
    "no_twiddle": ("fft_stage.sv", "tok_mul   = (addr_out != '0);", "tok_mul   = 1'b0;"),
    "pending_after_reset": ("fft_stage.sv", "      out_pos_n = POS_NONE;\n    end else if (adv) begin",
                            "      out_pos_n = '0;\n    end else if (adv) begin"),
    "scaler_ignores_ready": ("output_scaler.sv", "assign in_ready = en;", "assign in_ready = 1'b1;"),
    "framer_no_padding": ("fft_framer.sv", "          padding   <= 1'b1;", "          padding   <= 1'b0;"),
    "rounding_bias": ("fixed_point_utils.sv",
                      "assign bias = HALF - (IN_W+1)'(1) + {{IN_W{1'b0}}, xe[SHIFT]};", "assign bias = HALF;"),
    "w1c_wrong_bit": ("fft_control.sv", "        if (wr_data[4]) st_early   <= 1'b0;",
                      "        if (wr_data[3]) st_early   <= 1'b0;"),
    "shift_latched_late": ("fft_top.sv", "    .wr_data (in_shift),", "    .wr_data (cfg_out_shift),"),
    # (threshold CF_DEPTH-1 instead of -2 is an EQUIVALENT mutant: adv lags the
    #  FIFO count by exactly one cycle, so it still cannot overflow; see
    #  docs/verification.md.  The mutant below removes the credit check.)
    "core_fifo_no_credit": ("fft_top.sv", "adv_r <= (cf_count_n <= 3'(CF_DEPTH - 2));",
                            "adv_r <= 1'b1;"),
}


def main() -> int:
    params = {"LOG2_N": 6, "W_INT": 22, "TW_W": 16, "ROUND_MODE": 2, "SCHEDULE": 0, "NATURAL_ORDER": 1}
    work = ROOT / "sim" / "work_mut"
    if work.exists():
        shutil.rmtree(work)
    work.mkdir(parents=True)
    cfg = fftlib.cfg_from_params(params)
    v = run_reference.build(cfg, "random", 40, 4, "random", None, "mixed")
    meta = run_reference.write_set(work / "vec", v)
    plus = ["+vec=vec", f"+n_stim={meta['n_stim']}", f"+n_exp={meta['n_exp']}",
            f"+n_frames={meta['n_frames']}", f"+exp_early={meta['exp_early_tlast']}",
            f"+exp_missing={meta['exp_missing_tlast']}", f"+exp_sat={meta['exp_sat_total']}",
            "+seed=4", "+p_in=80", "+p_out=50", "+json=r.json"]
    files = fftlib.RTL_FILES + fftlib.BENCHES["tb_fft"]
    rows = []
    for name, mut in [("original", None)] + list(MUTANTS.items()):
        d = work / name
        shutil.copytree(ROOT / "rtl", d / "rtl")
        if mut:
            f, a, b = mut
            t = (d / "rtl" / f).read_text()
            assert a in t, name
            (d / "rtl" / f).write_text(t.replace(a, b, 1))
        src = [str((d / f).relative_to(ROOT)) if f.startswith("rtl/") else f for f in files]
        cmd = ["verilator", "--binary", "--timing", "--assert", "--timescale", "1ns/1ps", "-Wno-fatal",
               "-Wno-lint", "-Wno-style", "--top-module", "tb_fft", "--Mdir",
               str((d / "obj").relative_to(ROOT)), "-o", "sim_tb", "-j", "8", "-MAKEFLAGS", "CURDIR=obj",
               *[f"-G{k}={v_}" for k, v_ in params.items()], *src]
        b = subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True)
        if b.returncode != 0:
            rows.append({"mutant": name, "build": "failed"}); continue
        shutil.copytree(work / "vec", d / "vec")
        try:
            subprocess.run([str(d / "obj" / "sim_tb"), *plus], cwd=d, capture_output=True, text=True,
                           timeout=600)
            r = json.loads((d / "r.json").read_text())
            c = r["counts"]
            rows.append({"mutant": name, "result": r["result"], "mismatches": c["mismatches"],
                         "missing": c["missing"], "unexpected": c["unexpected"],
                         "stat_mismatches": c["stat_mismatches"], "assert_failures": c["assert_failures"],
                         "check_failures": c["check_failures"]})
        except (subprocess.TimeoutExpired, FileNotFoundError):
            rows.append({"mutant": name, "result": "FAIL", "note": "hang/timeout (no summary)"})
        print(rows[-1], flush=True)
        shutil.rmtree(d / "obj", ignore_errors=True)
    killed = sum(1 for r in rows[1:] if r.get("result") == "FAIL")
    out = {"original_passes": rows[0].get("result") == "PASS", "mutants": len(rows) - 1,
           "killed": killed, "rows": rows}
    (ROOT / "results" / "mutation_test.json").write_text(json.dumps(out, indent=1) + "\n")
    print(f"killed {killed}/{len(rows) - 1}; original {rows[0].get('result')}")
    shutil.rmtree(work, ignore_errors=True)
    return 0 if out["original_passes"] and killed == len(rows) - 1 else 1


if __name__ == "__main__":
    sys.exit(main())
