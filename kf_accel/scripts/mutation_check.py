#!/usr/bin/env python3
"""Mutation check of rtl/kf_core.sv (Phase 4) and rtl/kf_top.sv (Phase 5): can the block tests fail?

    python3 scripts/mutation_check.py [--only name,name] [--jobs 2]
    python3 scripts/mutation_check.py --runs core_random_l4,core_random_l4:+stall=0 --label random

--runs replaces the kf_core runs (vector[:plusargs], comma-separated) and checks only the kf_core
mutants: how many one bench detects on its own. The result goes to results/mutation_<label>.json.

Each mutant is one textual change to kf_core.sv (the pattern must occur exactly once; every
pattern is checked before anything is built). The mutant is built with Verilator and run on
three command files: the cart-pole and the n = 8 system at 4 lanes with random stream stalls,
and the directed file (failure paths, host port) without stalls, which also checks
CYCLES_LAST_STEP. A mutant is detected if any run fails or times out. The unmutated RTL goes through
the same build and runs first, and must pass (Verilator's object cache makes each build take seconds).
Writes results/mutation.json (or mutation_only.json with --only).
"""

import argparse
import concurrent.futures as cf
import json
import pathlib
import shutil
import subprocess
import sys
import time

ROOT = pathlib.Path(__file__).resolve().parents[1]
RTL = ROOT / "rtl" / "kf_core.sv"
BUILD = ROOT / "build" / "mut"

# (name, what it breaks, pattern, replacement)
MUTANTS = [
    ("bank_no_skew", "bank = i mod LANES instead of (i + k) mod LANES",
     "return (i + k) % LANES;", "return i % LANES;"),
    ("no_reflection", "upper-stored matrices read without reflection",
     "if (d[15] && i > k) begin r = k; c = i; end", "if (1'b0) begin r = k; c = i; end"),
    ("sym_mask_strict", "upper-triangle mask drops the diagonal",
     "(!sym_r || i0 + l <= cc)", "(!sym_r || i0 + l < cc)"),
    ("first_product_not_negated", "neg ignored on the first product of a dot product",
     "if (c3.first) p_r[l] <= neg_r ? -WACC'(m_r[l]) : WACC'(m_r[l]);", "if (c3.first) p_r[l] <= WACC'(m_r[l]);"),
    ("product_truncated", "the product sum is truncated, not rounded, when aligned",
     "rs_r[l] <= rsr(p_r[l], int'(sh_prod_r));", "rs_r[l] <= p_r[l] >>> int'(sh_prod_r);"),
    ("addend_shift_off_by_one", "the addend is aligned one bit short",
     "ad_r[l] <= WACC'(d4[l]) <<< int'(dsh_r);", "ad_r[l] <= WACC'(d4[l]) <<< (int'(dsh_r) - 1);"),
    ("addend_cap", "the addend alignment cap is W + 2 instead of W + 3",
     "ec = (w[5] && (eD - (W + 3) > ea)) ? eD - (W + 3) : ea;", "ec = (w[5] && (eD - (W + 2) > ea)) ? eD - (W + 2) : ea;"),
    ("bmax_unmasked", "masked lanes count in the block exponent",
     "if (c6.mask[l] && bl6[l] > mx) mx = bl6[l];", "if (bl6[l] > mx) mx = bl6[l];"),
    ("wb_shift_off_by_one", "the BFP exponent leaves one magnitude bit unused",
     "sh = (bmax > 0) ? int'(bmax) - (W - 1) : 0;", "sh = (bmax > 0) ? int'(bmax) - W : 0;"),
    ("exp_overflow_bound", "an exponent of 128 is not an overflow",
     "if (en > 127) begin sh = 127 - int'(e_c); over_r <= 1'b1; end",
     "if (en > 128) begin sh = 127 - int'(e_c); over_r <= 1'b1; end"),
    ("recip_no_sticky", "the divider's remainder is not used in rounding",
     "wb_sticky[l] = (l == 0) && wbr_sticky;", "wb_sticky[l] = 1'b0;"),
    ("recip_exponent", "the reciprocal's exponent is off by one",
     "e_c <= 12'(int'(rc_c) - int'(expr[id_a]) - (2 * W - 2 + G));",
     "e_c <= 12'(int'(rc_c) - int'(expr[id_a]) - (2 * W - 1 + G));"),
    ("recip_bad_not_saturated", "1/s for s <= 0 is not forced to the largest mantissa",
     "pw_d[b] <= (rc_bad_r && l == 0) ? VMAX : wbv[l];", "pw_d[b] <= wbv[l];"),
    ("no_diag_check", "a negative diagonal of P is not flagged",
     "if (wbr_mask[l] && dd[14] && ii + l == cl && wbv[l][W-1] && !(rc_bad_r && l == 0)) nd = 1'b1;",
     "if (1'b0) nd = 1'b1;"),
    ("early_tlast_not_starved", "after an early TLAST the core waits for more words",
     "if (s_tlast && !(lastel && last_in)) begin bad_input <= 1'b1; starved <= 1'b1; end",
     "if (s_tlast && !(lastel && last_in)) begin bad_input <= 1'b1; end"),
    ("desc_write_while_busy", "descriptor writes are accepted while busy",
     "if (h_we_r && !busy) begin desc[h_a[4:0]] <= h_wd; checked <= 1'b0; end",
     "if (h_we_r) begin desc[h_a[4:0]] <= h_wd; checked <= 1'b0; end"),
    ("ucode_write_keeps_checked", "a microcode write does not force a new program check",
     "if (h_we_r && !busy) begin ucode[h_a[5:0]] <= h_wd; checked <= 1'b0; end",
     "if (h_we_r && !busy) begin ucode[h_a[5:0]] <= h_wd; end"),
    ("check_inner_dim", "the program check ignores the inner dimension",
     "if (ca_ != rb_ || d_rows(xd) != ra_ || d_cols(xd) != cb_) return 1'b0;",
     "if (d_rows(xd) != ra_ || d_cols(xd) != cb_) return 1'b0;"),
    ("out_no_tlast", "the output stream never carries TLAST",
     "m_tlast <= (i0 + 1 == d_rows(da)) && (kk + 1 == d_cols(da));", "m_tlast <= 1'b0;"),
    ("sat_count_unmasked", "saturations of masked lanes are counted",
     "if (wbr_mask[l] && wbs[l]) ns++;", "if (wbs[l]) ns++;"),
    ("starved_input_not_zero", "missing inputs keep the stale stream data",
     "in_data = starved ? '0 : W'(s_tdata);", "in_data = W'(s_tdata);"),
    ("addend_rotation", "the addend is rotated by k instead of c",
     "d_l[l] = rd[2][(l + int'(c1.c)) % LANES];", "d_l[l] = rd[2][(l + int'(c1.k)) % LANES];"),
    ("broadcast_no_transpose", "tb is ignored for the broadcast operand",
     "rb_ = tb_r ? cc : kk;", "rb_ = tb_r ? kk : kk;"),
    ("exponent_not_updated", "the result keeps the pre-shift exponent",
     "expr[id_dst] <= 8'(e_new);", "expr[id_dst] <= 8'(e_c);"),
    ("div_cause_overwritten", "DIV_CAUSE records the last event, not the first",
     "if (!diverged) div_cause <= {step_count[15:0], 3'b0, id, cause};",
     "div_cause <= {step_count[15:0], 3'b0, id, cause};"),
    # Phase 7: every remaining condition of the program check (findings N22)
    ("chk_upper_needs_sym", "a non-sym GEMM may write an UPPER matrix (rule 6)",
     "if (xd[15] && !w[3]) return 1'b0;", ";"),
    ("chk_ta", "ta = 1 is accepted", "if (w[17]) return 1'b0;", ";"),
    ("chk_valid_a", "operand a's descriptor need not be valid",
     "if (!xd[12] || !xa[12] || !xb[12] || (w[5] && !xD[12])) return 1'b0;",
     "if (!xd[12] || !xb[12] || (w[5] && !xD[12])) return 1'b0;"),
    ("chk_addend_shape", "the addend's shape is not checked",
     "if (w[5] && (d_rows(xD) != ra_ || d_cols(xD) != cb_)) return 1'b0;", ";"),
    ("chk_dst_b", "dst may equal b", "if (w[27:23] == w[22:18] || w[27:23] == w[16:12]) return 1'b0;",
     "if (w[27:23] == w[22:18]) return 1'b0;"),
    ("chk_recip_src_scalar", "RECIP accepts a non-scalar source",
     "d_cols(xd) == 1 && d_rows(xa) == 1 && d_cols(xa) == 1;", "d_cols(xd) == 1;"),
    ("chk_in_upper", "IN may target an UPPER matrix", "OP_IN:    return xd[12] && xd[13] && !xd[15];",
     "OP_IN:    return xd[12] && xd[13];"),
    ("chk_out_valid", "OUT may name an unused id", "OP_OUT:   return xa[12];", "OP_OUT:   return 1'b1;"),
]

RUNS = [("core_cartpole_l4", []), ("core_rand_n8_nominal_l4", []), ("core_directed", ["+stall=0"])]

# kf_top (Phase 5): run through tb_kf_top on the cart-pole, directed and BATCH files
TOP_RTL = ROOT / "rtl" / "kf_top.sv"
TOP_RUNS = [("core_cartpole_l4", []), ("core_directed", []), ("core_batch_cartpole_l4", [])]
TOP_FILES = ["../fft_amba/tb/assertions/sva_pkg.sv", "../fft_amba/rtl/axi_lite_slave.sv",
             "../fft_amba/tb/assertions/axil_protocol_sva.sv", "../fft_amba/tb/assertions/axis_protocol_sva.sv",
             "rtl/kf_arith.sv", "rtl/kf_core.sv"]
TOP_MUTANTS = [
    ("top_done_not_sticky", "DONE follows the one-cycle done pulse", "if (done) done_flag <= 1'b1;",
     "done_flag <= done;"),
    ("top_irq_ignores_en", "the interrupt ignores IRQ_EN", "assign irq = done_flag && irq_en;",
     "assign irq = done_flag;"),
    ("top_done_w1c_bit", "DONE is cleared by bit 2 instead of bit 1", "if (wr_data[1]) done_flag <= 1'b0;",
     "if (wr_data[2]) done_flag <= 1'b0;"),
    ("top_flags_swapped", "BAD_PROGRAM and BAD_INPUT clear each other",
     "flags_clear <= {wr_data[5], wr_data[4], wr_data[3]};", "flags_clear <= {wr_data[4], wr_data[5], wr_data[3]};"),
    ("top_sat_w1c_ignored", "STATUS.SAT does not clear SAT_COUNT", "if (wr_data[2]) sat_clear <= 1'b1;", ";"),
    ("top_version_writable", "a write to VERSION answers OKAY",
     "|| wr_addr[5:2] == 4'h3 ||", "||"),
    ("top_step_bit", "CONTROL.STEP is bit 1", "step_wr <= wr_data[0];", "step_wr <= wr_data[1];"),
    ("top_out_exp_unsigned", "OUT_EXP reads back without sign extension",
     "4'h7: local_rdata = {{24{out_exp[7]}}, out_exp};", "4'h7: local_rdata = {24'b0, out_exp};"),
    ("top_busy_bit", "STATUS.BUSY reads 0",
     "4'h1: local_rdata = {26'b0, bad_input, bad_program, diverged, sat_count != 0, done_flag, busy};",
     "4'h1: local_rdata = {26'b0, bad_input, bad_program, diverged, sat_count != 0, done_flag, 1'b0};"),
    ("top_read_addr", "a core read is sent with the write address",
     "arb <= A_CORE_RD; h_req <= 1'b1; h_we <= 1'b0; h_addr <= rd_addr[13:2];",
     "arb <= A_CORE_RD; h_req <= 1'b1; h_we <= 1'b0; h_addr <= wr_addr[13:2];"),
    ("top_core_err_dropped", "SLVERR from the core is lost",
     "if (arb == A_CORE_RD && h_ack) begin rd_ack = 1'b1; rd_err = h_err; rd_data = h_rdata; end",
     "if (arb == A_CORE_RD && h_ack) begin rd_ack = 1'b1; rd_err = 1'b0; rd_data = h_rdata; end"),
    ("top_batch_off", "BATCH never starts a step",
     "assign start = !busy && (step_wr || (batch && !bad_program && s_axis_tvalid && !done));",
     "assign start = !busy && step_wr;"),
]


def precheck(src, muts=MUTANTS, what="kf_core.sv"):
    bad = [m[0] for m in muts if src.count(m[2]) != 1]
    if bad:
        sys.exit(f"mutant patterns that do not occur exactly once in {what}: {', '.join(bad)}")


def build(name, src, top=False):
    d = BUILD / name
    if d.exists():
        shutil.rmtree(d)
    d.mkdir(parents=True)
    rel = d.relative_to(ROOT)
    if top:
        (d / "kf_top.sv").write_text(src)
        files = [*TOP_FILES, str(rel / "kf_top.sv"), "tb/unit/tb_kf_top.sv"]
    else:
        (d / "kf_core.sv").write_text(src)
        files = ["rtl/kf_arith.sv", str(rel / "kf_core.sv"), "tb/unit/tb_kf_core.sv"]
    cmd = ["verilator", "--binary", "--timing", "--assert", "--x-assign", "unique", "--x-initial", "unique", "-Wno-fatal",
           "-Wno-lint", "-Wno-style", "--top-module", "tb_kf_top" if top else "tb_kf_core", "--Mdir", str(rel / "obj"),
           "-o", "sim_tb", "-j", "1", "-MAKEFLAGS", "CURDIR=obj", "-GLANES=4", "-GDEPTH=256", *files]
    r = subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True)
    exe = d / "obj" / "sim_tb"
    return exe if r.returncode == 0 and exe.exists() else None


def check(m, top=False):
    name, what, pat, rep = m
    t0 = time.time()
    rtl = TOP_RTL if top else RTL
    exe = build(name, rtl.read_text().replace(pat, rep) if pat else rtl.read_text(), top)
    if exe is None:
        return {"mutant": name, "what": what, "detected": True, "by": "does not build"}
    by = []
    for vec, args in (TOP_RUNS if top else RUNS):
        try:
            r = subprocess.run([str(exe), "+verilator+rand+reset+2", f"+vec=build/vectors/{vec}.txt", *args], cwd=ROOT,
                               capture_output=True,
                               text=True, timeout=300)
            ok = "RESULT: PASS" in r.stdout and r.returncode == 0
        except subprocess.TimeoutExpired:
            ok = False
        if not ok:
            by.append(vec)
    shutil.rmtree(BUILD / name, ignore_errors=True)
    return {"mutant": name, "what": what, "detected": bool(by), "by": by, "seconds": round(time.time() - t0, 1)}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--only", default="")
    ap.add_argument("--jobs", type=int, default=2)
    ap.add_argument("--runs", default="", help="kf_core runs instead of RUNS: vec[:plusarg],...")
    ap.add_argument("--label", default="only")
    a = ap.parse_args()
    global RUNS
    if a.runs:
        RUNS = [(r.split(":")[0], r.split(":")[1:]) for r in a.runs.split(",")]
    precheck(RTL.read_text())
    precheck(TOP_RTL.read_text(), TOP_MUTANTS, "kf_top.sv")
    # control: the unmutated RTL through the same build and runs must pass, or "detected" means nothing
    for top in ((False,) if a.runs else (False, True)):
        ctl = check(("control_top" if top else "control", "no change", "", ""), top)
        if ctl["detected"]:
            sys.exit(f"the unmutated {'kf_top' if top else 'kf_core'} fails the mutation runs ({ctl['by']}): fix the bench first")
    print(f"control   unmutated kf_core{'' if a.runs else ' and kf_top'} pass every run", flush=True)
    todo = [(m, False) for m in MUTANTS] + ([] if a.runs else [(m, True) for m in TOP_MUTANTS])
    todo = [t for t in todo if not a.only or t[0][0] in a.only.split(",")]
    res = []
    with cf.ThreadPoolExecutor(max_workers=a.jobs) as ex:
        for r in ex.map(lambda t: check(*t), todo):
            res.append(r)
            print(f"{'detected' if r['detected'] else 'ALIVE   '}  {r['mutant']:28s} {r['by']}", flush=True)
    det = sum(r["detected"] for r in res)
    out = {"schema": "kf-mutation-v1", "files": ["rtl/kf_core.sv", "rtl/kf_top.sv"],
           "runs": {"kf_core": [v for v, _ in RUNS], "kf_top": [v for v, _ in TOP_RUNS]}, "control": "pass",
           "mutants": len(res),
           "detected": det, "results": res}
    (ROOT / "results" / (f"mutation_{a.label}.json" if a.only or a.runs else "mutation.json")).write_text(json.dumps(out, indent=1) + "\n")
    print(f"kf_accel mutants: {det}/{len(res)} detected")
    return 0 if det == len(res) or a.runs else 1


if __name__ == "__main__":
    sys.exit(main())
