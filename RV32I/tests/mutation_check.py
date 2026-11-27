#!/usr/bin/env python3
"""Harness sanity check: each mutant is one deliberate RTL defect; the test
suites of the core configuration it belongs to must between them detect every
functional mutant. Each suite's own hit count is recorded.

    python3 tests/mutation_check.py [--random 20] [--no-riscv-tests] [--only m1,m2] [--jobs 4]

Mutants of the v1.1 logic run in the rv32i configuration (directed programs,
random_test.py, rv32ui); mutants of the v2.0 logic (traps, CSRs, interrupts,
M extension) run in zicsr_m (its directed programs, random_v2.py, and rv32ui +
rv32um + rv32mi), and those of the C extension in zicsr_mc (the same plus
rv32uc). All runs use wait0 MMIO timing. A run with --only merges its rows
into an existing results/mutation.json (same mutant: replaced).

Controls change timing only and must NOT be detected functionally:
* uses_rs1_auipc: AUIPC reports a false rs1 dependency (extra stall cycles);
* wfi_as_nop: WFI never waits (the privileged spec allows WFI to be a NOP);
* div_no_skip: the divider no longer skips the dividend's leading zeros;
(bp_word_index was listed here as a timing-only control; the run showed it is
functional: docs/v2_findings.md F5.)
Result: tests/results/mutation.json.
"""

import argparse
import concurrent.futures as cf
import json
import os
import pathlib
import shutil
import subprocess
import sys
import time

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import random_test  # noqa: E402
import random_v2  # noqa: E402
import run_tests as rt  # noqa: E402

V1 = "rv32i"
V2 = "zicsr_m"
V3 = "zicsr_mc"

# name: (file, original text, mutated text, defect, configuration)
MUTANTS = {
    # ---- v1.1 logic
    "sra_as_srl": ("execute.v", "ALU_SRA:  alu_out = s_alu_in1 >>> shamt;", "ALU_SRA:  alu_out = alu_in1 >> shamt;",
                   "SRA/SRAI shift in zeros", V1),
    "sltu_signed": ("execute.v", "ALU_SLTU: alu_out = (alu_in1 < alu_in2) ? 32'd1 : 32'd0;",
                    "ALU_SLTU: alu_out = (s_alu_in1 < s_alu_in2) ? 32'd1 : 32'd0;", "SLTU/SLTIU compare signed", V1),
    "auipc_no_pc": ("execute.v", "wire [31:0] alu_in1 = id_alu_pc ? id_ex_pc : fwd_rs1;",
                    "wire [31:0] alu_in1 = fwd_rs1;", "AUIPC adds to rs1 instead of PC", V1),
    "bgeu_signed": ("decode.v", "(funct3 == 3'b111) ? geu :", "(funct3 == 3'b111) ? ge :", "BGEU compares signed", V1),
    "jalr_no_clear": ("decode.v", "{jalr_sum[31:1], 1'b0}", "jalr_sum", "JALR target keeps bit 0", V1),
    "jalr_no_target_check": ("decode.v", "(is_jalr && (if_id_pred_target != actual_target))", "1'b0",
                             "predicted-taken JALR never checks its target", V1),
    "lbu_sign": ("memory.v", "wire        load_sext = !ex_mem_funct3[2];", "wire        load_sext = 1'b1;",
                 "LBU/LHU sign-extend", V1),
    "sb_no_merge": ("dcache.v", "data_array[index] <= merge(data_array[index], wdata, be);",
                    "data_array[index] <= wdata;", "D-cache write hit ignores byte enables", V1),
    "ram_be_ignored": ("ram.v", "wire [NUM_BYTES-1:0] wen = {NUM_BYTES{web}} & beb;",
                       "wire [NUM_BYTES-1:0] wen = {NUM_BYTES{web}};", "RAM port B writes every byte", V1),
    "uses_rs1_auipc": ("decode.v", "(opcode == OP_STORE) || (opcode == OP_BRANCH) || (opcode == OP_JALR) ||\n",
                       "(opcode == OP_STORE) || (opcode == OP_BRANCH) || (opcode == OP_JALR) || (opcode == OP_AUIPC) ||\n",
                       "control: false rs1 dependency for AUIPC (timing only)", V1),
    # ---- v2.0 logic: traps and CSRs
    "mepc_next_pc": ("csr.v", "mepc_r       <= t_pc;", "mepc_r       <= t_pc + 32'd4;",
                     "trap entry saves the next PC in mepc", V2),
    "mret_no_mie_restore": ("csr.v", "mstatus_mie  <= mstatus_mpie;", "mstatus_mie  <= 1'b0;",
                            "MRET leaves interrupts disabled", V2),
    "mcause_no_int_bit": ("csr.v", "mcause_int   <= t_intr;", "mcause_int   <= 1'b0;",
                          "interrupts recorded as exceptions in mcause", V2),
    "mtvec_vector_all": ("csr.v", "(mtvec_r[0] && t_intr)", "(mtvec_r[0])",
                         "vectored mtvec also vectors exceptions", V2),
    "csr_ro_writable": ("decode.v", "!(csr_ro && csr_writes);", "1'b1;",
                        "a write to a read-only CSR is not illegal", V2),
    "bus_err_cause_swap": ("csr.v", "(fault_store ? 4'd7 : 4'd5)", "(fault_store ? 4'd5 : 4'd7)",
                           "bus error: load / store access-fault causes swapped", V2),
    "mis_cause_swap": ("execute.v", "(id_mem_write ? 4'd6 : 4'd4)", "(id_mem_write ? 4'd4 : 4'd6)",
                       "misaligned load / store causes swapped", V2),
    "minstret_ignores_inhibit": ("csr.v", "else if (!inhibit_now[2] && retire) minstret",
                                 "else if (retire) minstret", "minstret counts while inhibited", V2),
    # ---- v2.0 logic: interrupts and WFI
    "irq_ignores_mie": ("csr.v", "assign irq_pend_en = mstatus_mie && wfi_wake;", "assign irq_pend_en = wfi_wake;",
                        "interrupts taken with mstatus.MIE = 0", V2),
    "irq_priority": ("csr.v", "pend[11] ? 4'd11 : pend[3] ? 4'd3 : 4'd7", "pend[11] ? 4'd11 : pend[7] ? 4'd7 : 4'd3",
                     "timer interrupt outranks software interrupt", V2),
    "irq_window_missed": ("decode.v", "assign irq_wait = PRECISE && id_valid && csr_in_flight && irq_line && !ctrl_wfi;",
                          "assign irq_wait = 1'b0;",
                          "no interrupt in a one-instruction MIE / mie window (the v2.0 bug T3)", V2),
    "wfi_as_nop": ("decode.v", "assign wfi_stall = PRECISE && id_valid && ctrl_wfi && !wfi_wake;",
                   "assign wfi_stall = 1'b0;", "control: WFI does not wait (legal NOP, timing only)", V2),
    # ---- v2.0 logic: M extension and late results
    "mulhsu_signed_b": ("muldiv.v", "wire b_signed = (op == 2'b01);", "wire b_signed = (op == 2'b01) || (op == 2'b10);",
                        "MULHSU treats rs2 as signed", V2),
    "div_zero_result": ("muldiv.v", "res <= want_rem ? a_raw : 32'hFFFF_FFFF;", "res <= want_rem ? a_raw : 32'h0;",
                        "division by zero returns 0 instead of all ones", V2),
    "rem_sign_divisor": ("muldiv.v", "neg_r    <= sa;", "neg_r    <= sb;",
                         "remainder takes the divisor's sign", V2),
    "div_no_abort": ("muldiv.v", "end else if (abort) begin", "end else if (1'b0) begin",
                     "divider ignores the abort of a flushed division", V2),
    "mul_not_late": ("decode.v", "(ctrl_mem_read || ctrl_csr || ctrl_mul) && issue",
                     "(ctrl_mem_read || ctrl_csr) && issue", "no interlock for a multiply's dependent instruction", V2),
    "div_no_skip": ("muldiv.v", "wire [5:0]  lz = clz32(da);", "wire [5:0]  lz = (da == 32'h0) ? 6'd32 : 6'd0;",
                    "control: divider without leading-zero skip (timing only)", V2),
    # ---- v2.0 logic: C extension (fetch alignment, expansion, PC + 2 paths)
    "fetch_no_fill": ("fetch.v", "wire                 fill    = upper && !cb_hit && is32;",
                      "wire                 fill    = 1'b0;",
                      "a straddling instruction at an upper-half target is not assembled", V3),
    "fetch_seq_plus4": ("fetch.v", "pc_reg + (is32 ? 32'd4 : 32'd2)", "pc_reg + 32'd4",
                        "the PC always advances by 4", V3),
    "fallthrough_plus4": ("fetch.v", "actual_pc + (actual_len2 ? 32'd2 : 32'd4)", "actual_pc + 32'd4",
                          "a mispredicted compressed branch falls through to PC + 4", V3),
    "link_plus4": ("execute.v", "id_ex_pc + (id_ex_len2 ? 32'd2 : 32'd4)", "id_ex_pc + 32'd4",
                   "C.JAL / C.JALR link PC + 4", V3),
    "cillegal_tval_zero": ("decode.v", "(if_id_len2 ? {16'b0, if_id_cinst} : if_id_inst)", "if_id_inst",
                           "mtval of an illegal compressed instruction is 0", V3),
    "mepc_drop_bit1": ("csr.v", "EN_C ? mepc_r[1] : 1'b0", "1'b0",
                       "mepc bit 1 reads 0 (MRET / trap return to an upper-half PC)", V3),
    "addi16sp_imm": ("rvc_expand.v", "c[4:3], c[5], c[2], c[6], 4'b0};", "c[4:3], c[2], c[5], c[6], 4'b0};",
                     "C.ADDI16SP immediate bits 5 and 6 swapped", V3),
    "csrai_logical": ("rvc_expand.v", "inst = i_type({7'b0100000, shamt}, rs1p, 3'b101, rs1p, OP_IMM);",
                      "inst = i_type({7'b0000000, shamt}, rs1p, 3'b101, rs1p, OP_IMM);",
                      "C.SRAI expands to SRLI", V3),
    "clwsp_rd0_legal": ("rvc_expand.v", "inst = i_type(imm_lwsp, 5'd2, 3'b010, rd, OP_LOAD);\n          illegal = (rd == 5'd0);",
                        "inst = i_type(imm_lwsp, 5'd2, 3'b010, rd, OP_LOAD);\n          illegal = 1'b0;",
                        "reserved C.LWSP with rd = x0 accepted", V3),
    "bp_word_index": ("fetch.v", "localparam IDX_LSB   = EN_C ? 1 : 2;", "localparam IDX_LSB   = 2;",
                      "predictor indexed by PC[9:2] with C: PC bit 1 is in neither the BTB index nor its tag, "
                      "so two compressed branches of one word share an entry and a taken prediction can carry "
                      "the other branch's target (only JALR targets are checked)", V3),
}
CONTROL = {"uses_rs1_auipc", "wfi_as_nop", "div_no_skip"}


def directed_jobs(config):
    """assemble the configuration's directed programs once -> [(name, hex, chk, plus)]"""
    jobs = []
    for prog in rt.core_programs(config):
        src, exp = rt.TESTS / "programs" / f"{prog}.s", rt.TESTS / "programs" / f"{prog}.exp"
        hexf, chkf = rt.BUILD / f"mut_{prog}.hex", rt.BUILD / f"mut_{prog}_{config}.chk"
        checks, _ = rt.parse_exp(exp)
        chkf.write_text("\n".join(checks) + "\n")
        subprocess.run([sys.executable, str(rt.ROOT / "asm.py"), str(src), str(hexf)],
                       capture_output=True, stdin=subprocess.DEVNULL, check=True)
        irq = rt.exp_field(exp, "IRQ")
        jobs.append((prog, hexf, chkf, {"mmio_wait": 0, **({"irq_rand": int(irq)} if irq else {})}))
    return jobs


def run_mutant(name, a, jobs_by_cfg, rv_by_cfg, rr):
    f, old, new, what, config = MUTANTS[name]
    d = rt.BUILD / "mut" / name
    if d.exists():
        shutil.rmtree(d)
    shutil.copytree(rt.BUILD / "mut" / f"_base_src_{os.getpid()}", d)
    t = (d / f).read_text()
    if t.count(old) != 1:
        sys.exit(f"{name}: pattern found {t.count(old)} times in {f} (must be exactly once)")
    (d / f).write_text(t.replace(old, new))
    vvp = rt.compile_tb(rt.DEFAULT_RAM_AW, rtl_dir=d, tag=f"_mut_{name}", config=config)
    outdir = rt.BUILD / "mut_results" / name
    outdir.mkdir(parents=True, exist_ok=True)
    bdir = rt.BUILD / "mut_riscv_tests" / name
    bdir.mkdir(parents=True, exist_ok=True)
    seeds = range(1000, 1000 + a.random)

    def directed(j):
        prog, hexf, chkf, plus = j
        return prog, rt.run_one(vvp, prog, hexf, chkf, "wait0", plus, 1, outdir, rt.DEFAULT_RAM_AW, config=config)

    def rnd(seed):
        if config == V1:
            return seed, random_test.one(seed, 250, vvp, outdir, rt.DEFAULT_RAM_AW)
        return seed, random_v2.one(seed, 250, vvp, outdir, config)

    def riscv(st):
        suite, test = st
        rows = rr.run_test(vvp, test, rt.DEFAULT_RAM_AW, outdir, bdir, modes=("wait0",), suite=suite, config=config)
        return f"{suite}-{test}", rows[0]

    with cf.ThreadPoolExecutor(max_workers=a.jobs) as ex:
        dir_res = list(ex.map(directed, jobs_by_cfg[config]))
        rnd_res = list(ex.map(rnd, seeds))
        rv_res = [] if a.no_riscv_tests else list(ex.map(riscv, rv_by_cfg[config]))
    directed_fail = [p for p, r in dir_res if r["result"] != "PASS"]
    random_fail = [s for s, r in rnd_res if r["result"] != "PASS"]
    rv_fail = [n for n, r in rv_res if r["result"] != "PASS"]
    detected = bool(directed_fail or random_fail or rv_fail)
    ok = detected != (name in CONTROL)
    row = {"mutant": name, "config": config, "file": f, "defect": what, "control": name in CONTROL,
           "detected": detected, "as_expected": ok,
           "directed_programs": len(dir_res), "directed_failing": directed_fail,
           "random_failing_seeds": random_fail,
           "riscv_tests": None if a.no_riscv_tests else len(rv_res),
           "riscv_tests_failing": None if a.no_riscv_tests else rv_fail}
    print(f"{name:25s} {config:8s} {'DETECTED' if detected else 'not detected':13s} "
          f"directed {len(directed_fail):2d}/{len(dir_res):<3d} random {len(random_fail):2d}/{a.random:<3d} "
          + ("" if a.no_riscv_tests else f"riscv-tests {len(rv_fail):2d}/{len(rv_res):<3d} ") +
          f"{'ok' if ok else 'UNEXPECTED'}  ({what})", flush=True)
    return row


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--random", type=int, default=20)
    ap.add_argument("--no-riscv-tests", action="store_true", help="skip the riscv-tests column (no toolchain)")
    ap.add_argument("--only", help="comma-separated mutant names")
    ap.add_argument("--jobs", type=int, default=4)
    a = ap.parse_args()
    names = a.only.split(",") if a.only else list(MUTANTS)
    for n in names:
        if n not in MUTANTS:
            sys.exit(f"unknown mutant {n}")
    configs = sorted({MUTANTS[n][4] for n in names})
    rr = None
    rv_by_cfg = {}
    if not a.no_riscv_tests:
        import run_riscv_tests as rr
        for c in configs:
            precise = rt.config_flags(c)["precise"]
            rv_by_cfg[c] = [(s, t) for s in rr.config_suites(c) for t in rr.suite_tests(s)
                            if (f"{s}-{t}" not in rr.OUT_OF_SCOPE_P if precise else t not in rr.OUT_OF_SCOPE)]
    t0 = time.time()
    # one snapshot of src/ for every mutant, so the RTL may be edited while this runs
    base = rt.BUILD / "mut" / f"_base_src_{os.getpid()}"
    if base.exists():
        shutil.rmtree(base)
    shutil.copytree(rt.ROOT / "src", base)
    jobs_by_cfg = {c: directed_jobs(c) for c in configs}
    rows = [run_mutant(n, a, jobs_by_cfg, rv_by_cfg, rr) for n in names]
    functional = [r for r in rows if not r["control"]]
    controls = [r for r in rows if r["control"]]
    summary = {"schema": "rv32i-mutation-v2", "project": "rv32i", "wall_s": round(time.time() - t0, 1),
               "random_seeds": a.random, "mmio_mode": "wait0",
               "directed_programs": {c: len(j) for c, j in jobs_by_cfg.items()},
               "riscv_tests": None if a.no_riscv_tests else {c: len(v) for c, v in rv_by_cfg.items()},
               "functional_mutants": len(functional),
               "functional_detected": sum(r["detected"] for r in functional),
               "controls": len(controls),
               "controls_undetected": sum(not r["detected"] for r in controls),
               "rows": rows}
    out = rt.RESULTS / "mutation.json"
    if a.only and out.exists():
        # merge: rows of this run replace the same mutants' rows of the full run
        old = json.loads(out.read_text())
        mine = {r["mutant"] for r in rows}
        merged = [r for r in old["rows"] if r["mutant"] not in mine and r["mutant"] in MUTANTS] + rows
        merged.sort(key=lambda r: list(MUTANTS).index(r["mutant"]))
        functional = [r for r in merged if not r["control"]]
        controls = [r for r in merged if r["control"]]
        summary.update(rows=merged, wall_s=round(old.get("wall_s", 0) + summary["wall_s"], 1),
                       directed_programs={**old.get("directed_programs", {}), **summary["directed_programs"]},
                       riscv_tests={**(old.get("riscv_tests") or {}), **(summary["riscv_tests"] or {})},
                       functional_mutants=len(functional), functional_detected=sum(r["detected"] for r in functional),
                       controls=len(controls), controls_undetected=sum(not r["detected"] for r in controls),
                       merged_runs=old.get("merged_runs", 1) + 1)
        rows = merged
    out.write_text(json.dumps(summary, indent=1) + "\n")
    print(f"functional mutants detected: {summary['functional_detected']}/{len(functional)}, "
          f"controls undetected: {summary['controls_undetected']}/{len(controls)}")
    return 0 if all(r["as_expected"] for r in rows) else 1


if __name__ == "__main__":
    raise SystemExit(main())
