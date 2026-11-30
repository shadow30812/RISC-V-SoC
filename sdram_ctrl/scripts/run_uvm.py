#!/usr/bin/env python3
"""UVM regression driver for sdram_ctrl (Vivado xsim with its bundled UVM 1.2).

    python3 scripts/run_uvm.py --suite <suite> [--jobs 4] [--only substr] [--scale N]

Suites (each run is bench x test x seed [x mutant]):
  ram_port      VIP validation on RV32IMC_Zicsr v2.1's axi4_ram_port (plan rule 3): 3 seeds must pass with 0
                scoreboard, order, response and protocol-checker failures; each RAM-port mutant must be
                caught ("detect" runs pass when the bench fails)
  checker_selftest  the SDRAM timing checker on ~50 directed legal / illegal command streams (each rule
                must stay silent on its legal case and fire alone on its illegal one) and the SDRAM monitor
                decoding real pins (plan section 4.3)
  backend       Phase 4: the back end alone (tb_backend: directed scheduler stub, behavioural device, the
                SDRAM agent's checker) at BL 1, 2, 4, 8 with CL 3, and BL 2 with CL 2 on the -7E grade
  ctrl_smoke    sdram_ctrl_top x16 and x32 with the behavioural device: directed bursts, the address walk,
                illegal bursts (one seed each, default policy)
  ctrl_rand     mixed random traffic, x16 and x32, several seeds
  ctrl_scen     directed scenarios (plan 4.5): row thrash (each map), bank-parallel streams, RAW hazards,
                sparse strobes, maximum outstanding with back-pressure, refresh storm, policy change between
                phases, mode reload under traffic (and CL 2 on the -7E grade), write drain, error flags,
                starvation under FR-FCFS (the age cap); x16 and x32
  ctrl_csr      UVM register sequences (hw_reset, bit_bash, access) on the generated RAL, x16 and x32
  ctrl_soak     72 dense short runs (soak_words, soak_streams) for the scale target
  ctrl_trace    Phase 11: the policy model's recorded FFT trace replayed into the RTL (x16, x32)
  ctrl_full     every ctrl_* suite above (the block regression; coverage is merged over it)
  ctrl_policy   the random test under every SCHED x PAGE x ADDR_MAP x BL combination, x16 and x32, set
                through the registers (Phase 6 policy matrix); one seed per combination
  (later phases add: policy / mode sweeps, RAL, coverage, xbar, mutation)

Each build (bench + optional mutant) is compiled once into build/uvm/<name>/ (xvlog -L uvm, xelab).
Each run writes results/uvm/<run_id>.json in the portfolio's rtl-regression-v1 schema plus a
coverage-bin dump (results/uvm/cov/<run_id>.txt) for scripts/coverage_report.py, and the suite a
summary results/uvm_<suite>_summary.json. A run passes when it reaches its end with 0 UVM_ERROR and
UVM_FATAL, 0 scoreboard mismatches, order and response errors, and 0 SVA failures.
Runs at nice 19 on at most 12 cores, 0-11 here (SDRAM_CPUS); xsim uses the normal HOME (its licence check needs it).
"""

import argparse
import concurrent.futures as cf
import json
import re
import shutil
import subprocess
import sys
import time
from pathlib import Path

import xsimlib

ROOT = xsimlib.ROOT
TMP = ROOT.parent
DV = ROOT / "dv"
OUT = ROOT / "results" / "uvm"
BUILD = ROOT / "build" / "uvm"
INC = ["common", "agents/axi4_agent", "agents/axil_agent", "agents/sdram_agent", "ral", "env", "tb"]

COMMON = [TMP / "async_fifo/tb/sva/sva_pkg.sv", DV / "common/vip_common_pkg.sv", DV / "agents/axi4_agent/axi4_if.sv",
          DV / "agents/axi4_agent/axi4_pkg.sv", DV / "env/axi_sb_pkg.sv"]

RTL = ROOT / "rtl"
CTRL_RTL = [RTL / "sdram_pkg.sv", TMP / "fft_amba/rtl/axi_lite_slave.sv", RTL / "addr_map.sv", RTL / "sdram_timing.sv",
            RTL / "init_seq.sv", RTL / "refresh_ctrl.sv", RTL / "sdram_phy.sv", RTL / "sdram_backend.sv",
            RTL / "sdram_front.sv", RTL / "sdram_sched.sv", RTL / "perf_counters.sv", RTL / "sdram_csr.sv",
            RTL / "sdram_ctrl_top.sv"]
CTRL_SV = COMMON + [DV / "agents/axil_agent/axil_if.sv", DV / "agents/axil_agent/axil_pkg.sv",
                    DV / "agents/sdram_agent/sdram_if.sv", DV / "agents/sdram_agent/sdram_agent_pkg.sv",
                    DV / "ctrl_env/ctrl_probe_if.sv", DV / "ral/sdram_ctrl_ral_pkg.sv", DV / "ctrl_env/ctrl_pkg.sv", DV / "tb/sdram_csr_bd.sv",
                    TMP / "rv_fft_soc/tb/sva/axi4_protocol_sva.sv", DV / "tb/sdram_model.sv"] + CTRL_RTL + \
          [DV / "ctrl_env/tb_sdram_ctrl.sv"]

BACKEND_SV = [DV / "common/vip_common_pkg.sv", DV / "agents/sdram_agent/sdram_if.sv",
              DV / "agents/sdram_agent/sdram_agent_pkg.sv", DV / "tb/sdram_model.sv", RTL / "sdram_pkg.sv",
              RTL / "sdram_timing.sv", RTL / "init_seq.sv", RTL / "refresh_ctrl.sv", RTL / "sdram_phy.sv",
              RTL / "sdram_backend.sv", DV / "tb/tb_backend.sv"]

BENCHES = {
    # Phase 4: the back end alone with a directed scheduler stub (dv/tb/tb_backend.sv)
    "backend": {"top": "tb_backend", "sv": BACKEND_SV},
    "ctrl16": {"top": "tb_sdram_ctrl", "sv": CTRL_SV},
    "ctrl32": {"top": "tb_sdram_ctrl", "sv": CTRL_SV, "defines": ["DQ32"]},
    # a -7E part fitted (reset TIMING for that part; CL 2 allowed at 8 ns)
    "ctrl16_7e": {"top": "tb_sdram_ctrl", "sv": CTRL_SV, "defines": ["GRADE_7E"]},
    "ctrl32_7e": {"top": "tb_sdram_ctrl", "sv": CTRL_SV, "defines": ["DQ32", "GRADE_7E"]},
    "checker_selftest": {"top": "tb_checker_selftest",
                         "sv": [DV / "common/vip_common_pkg.sv", DV / "agents/sdram_agent/sdram_if.sv",
                                DV / "agents/sdram_agent/sdram_agent_pkg.sv", DV / "tests/checker_selftest.sv"]},
    # the same benches with Micron's own device model (-d MICRON; Verilog-2001, compiled with its include files)
    **{f"{b}_mic": {"top": "tb_sdram_ctrl", "sv": CTRL_SV, "defines": d + ["MICRON"],
                    "v": [TMP / "third_party/micron_sdram/mt48lc16m16a2.v"],
                    "v_inc": [TMP / "third_party/micron_sdram", DV / "tb/micron"]}
       for b, d in (("ctrl16", []), ("ctrl32", ["DQ32"]), ("ctrl16_7e", ["GRADE_7E"]), ("ctrl32_7e", ["DQ32", "GRADE_7E"]))},
    "ram_port": {"top": "tb_ram_port",
                 "sv": COMMON + [DV / "ram_port_env/ram_port_pkg.sv", TMP / "rv_fft_soc/tb/sva/axi4_protocol_sva.sv",
                                 DV / "ram_port_env/tb_ram_port.sv"],
                 "v": [TMP / "RV32IMC_Zicsr/src/axi4_ram_port.v"]},
}

# mutants: name -> (file, [(old, new)]); each substitution must apply exactly once
RTLD = ROOT / "rtl"
MUTANTS = {
    # sdram_ctrl (plan section 5, mutation row, plus checks added later); the comment names the layer
    # expected to kill it, the record names the one that did
    "trcd_short": (RTLD / "sdram_timing.sv", [("rw_cnt[b]  <= wait_for(rw_cnt[b], 7'(tm.trcd));",
                                                "rw_cnt[b]  <= wait_for(rw_cnt[b], 7'(tm.trcd) - 7'd1);")]),  # timing checker
    # since the Phase 12 scheduler (postmortem #8) trcd_short is equivalent: no column command can follow an ACTIVE
    # to its bank in fewer than 3 cycles, and tRCD is at most 3 cycles for every supported part at 125 MHz, so a
    # shorter (or no) tRCD count can never produce an early command (it survived all its runs). Kept, not run;
    # tras_short replaces it as the timing engine's mutant
    "tras_short": (RTLD / "sdram_timing.sv", [("pre_cnt[b] <= wait_for(pre_cnt[b], 7'(tm.tras));",
                                                "pre_cnt[b] <= wait_for(pre_cnt[b], 7'(tm.tras) - 7'd1);")]),  # timing checker
    "ref_overflow": (RTLD / "refresh_ctrl.sv", [("if (5'(n) > 5'(limit)) forcing <= 1'b1;",
                                                  "if (5'(n) > 5'(limit) + 5'd4) forcing <= 1'b1;")]),  # timing checker REF_GAP
    "raw_removed": (RTLD / "sdram_sched.sv", [("dep_new[q][j] = w_v[j] && !w_gone[j] &&", "dep_new[q][j] = 1'b0 && w_v[j] && !w_gone[j] &&")]),  # scoreboard
    "bank_swap": (RTLD / "sdram_backend.sv", [("iss_valid = 1'b1; iss_cmd = s_cmd; iss_ba = s_ba; iss_ap = s_ap;",
                                               "iss_valid = 1'b1; iss_cmd = s_cmd; iss_ap = s_ap;\n"
                                               "            iss_ba = (s_cmd == CMD_ACT) ? s_ba : {s_ba[0], s_ba[1]};")]),
    "ap_wrong": (RTLD / "sdram_sched.sv", [("s_cmd = p_q ? CMD_WR : CMD_RD; s_ap = ap_now; end",
                                            "s_cmd = p_q ? CMD_WR : CMD_RD; s_ap = want_ap; end")]),  # checker / assertion
    "dqm_inverted": (RTLD / "sdram_backend.sv", [("assign wr_dqm = b_dqm | ~(b_half ? wb_rdata[35:34] : wb_rdata[33:32]);",
                                                  "assign wr_dqm = b_dqm | (b_half ? wb_rdata[35:34] : wb_rdata[33:32]);"),
                                                 ("assign wr_dqm = b_dqm | ~wb_rdata[35:32];",
                                                  "assign wr_dqm = b_dqm | wb_rdata[35:32];")]),  # scoreboard
    "tag_early": (RTLD / "sdram_front.sv", [("if (rd_valid && 4'(rd_beat) == bl - 4'd1) tag_busy[rd_tag] <= 1'b0;",
                                             "if (rd_valid && rd_beat == 3'd0) tag_busy[rd_tag] <= 1'b0;")]),  # scoreboard
    "age_disabled": (RTLD / "sdram_sched.sv", [("c_rover[i] = r_v[i] && (now - rq[i].born) >= 16'(pol.age_max);",
                                                "c_rover[i] = 1'b0;"),
                                               ("c_wover[i] = w_v[i] && (now - wq[i].born) >= 16'(pol.age_max);",
                                                "c_wover[i] = 1'b0;")]),  # starvation check / liveness assertion
    # bug #9 put back: PRECHARGE ALL checks only the open banks, not a pending auto-precharge
    "prea_ap_ignored": (RTLD / "sdram_timing.sv", [("if (open_q[b] ? (pre_cnt[b] != 0) : (7'(act_cnt[b]) >= 7'(tm.trp))) prea_ok = 1'b0;",
                                                   "if (open_q[b] && pre_cnt[b] != 0) prea_ok = 1'b0;")]),  # timing checker AP_PRE
    "split_mask": (RTLD / "sdram_front.sv", [("(blk + 27'(i) >= cur) && (blk + 27'(i) < nxt);",
                                              "(blk + 27'(i) >= cur) && (blk + 27'(i) <= nxt);")]),  # scoreboard
    "b_early": (RTLD / "sdram_front.sv", [("!wt[w_b].bsent && wt[w_b].wdone &&\n                          (wt[w_b].err || wt[w_b].split);",
                                           "!wt[w_b].bsent && (wt[w_b].wcnt != 0);")]),  # AXI SVA
    "pres_ap": (RTLD / "perf_counters.sv", [("(cmd_kind == CMD_RD || cmd_kind == CMD_WR) && cmd_ap)))",
                                             "(cmd_kind == CMD_RD || cmd_kind == CMD_WR) && 1'b0)))")]),  # predictor
    "csr_age_reset": (RTLD / "sdram_csr.sv", [("r_age <= 10'd256;", "r_age <= 10'd255;")]),  # RAL hw_reset
    # a mapping error applied the same way to reads and writes: invisible to the scoreboard
    "map_bank_swap": (RTLD / "addr_map.sv", [("default: begin bank = b[10:9]; row = b[23:11]; end",
                                              "default: begin bank = {b[9], b[10]}; row = b[23:11]; end")]),  # placement

    "rp_strb_ignored": (TMP / "RV32IMC_Zicsr/src/axi4_ram_port.v", [("assign ram_be      = s_axi_wstrb;",
                                                               "assign ram_be      = 4'hF;")]),
    "rp_read_addr_step": (TMP / "RV32IMC_Zicsr/src/axi4_ram_port.v", [("r_addr  <= r_addr + 32'd4;",
                                                                 "r_addr  <= r_addr + 32'd8;")]),
    "rp_write_addr_stuck": (TMP / "RV32IMC_Zicsr/src/axi4_ram_port.v", [("w_addr <= w_addr + 32'd4;",
                                                                   "w_addr <= w_addr;")]),
}


CTRL_MUTANTS = ["tras_short", "ref_overflow", "raw_removed", "bank_swap", "ap_wrong", "dqm_inverted", "tag_early",
                "age_disabled", "split_mask", "b_early", "pres_ap", "csr_age_reset", "map_bank_swap",
                "prea_ap_ignored"]


def killed_by(log, sb, pred):
    """The verification layer whose failure appears first in the log."""
    layers = []
    for ln in log.splitlines():
        if "[ASSERT]" in ln:
            layers.append("RTL assertion")
        elif re.search(r" : at time .* ERROR: ", ln) or "Timing violation in scope" in ln:
            layers.append("device model (Micron)")
        elif "SVA FAIL" in ln:
            layers.append("AXI protocol SVA")
        elif re.search(r"UVM_(ERROR|FATAL) .*\[SDRAM_", ln):
            layers.append("timing checker")
        elif re.search(r"UVM_(ERROR|FATAL) .*\[MEM\]", ln):
            layers.append("placement back door")
        elif re.search(r"UVM_(ERROR|FATAL) .*\[PRED\]", ln):
            layers.append("counter predictor")
        elif re.search(r"UVM_(ERROR|FATAL) .*\[(STARVE|ERRS|DRAIN)\]", ln):
            layers.append("test check")
        elif re.search(r"UVM_(ERROR|FATAL) .*\[STALL\]", ln):
            layers.append("watchdog")
        elif re.search(r"UVM_(ERROR|FATAL) .*uvm_reg", ln) or re.search(r"UVM_(ERROR|FATAL) .*\[RegModel\]", ln):
            layers.append("RAL")
        elif re.search(r"UVM_(ERROR|FATAL) .*\[XBAR_ORDER\]", ln):
            layers.append("same-ID order check")
        elif re.search(r"UVM_(ERROR|FATAL) .*\[(SB|MISMATCH|DATA|ORDER|RESP|XBAR_SB|BRIDGE_SB)", ln):
            layers.append("scoreboard")
        elif re.search(r"UVM_(ERROR|FATAL) .*\[AXI_", ln):
            layers.append("AXI agent check")
        elif re.match(r"UVM_(ERROR|FATAL) /", ln):
            layers.append("other: " + ln.split("[")[1].split("]")[0] if "[" in ln else "other")
        if layers:
            break
    if not layers and (sb.get("mismatches", 0) or sb.get("order_errors", 0) or sb.get("resp_errors", 0)):
        layers.append("scoreboard")
    if not layers and pred.get("mismatches", 0):
        layers.append("counter predictor")
    return layers[0] if layers else None


def suite_runs(suite, scale):
    runs = []
    if suite == "ctrl_full":
        for su in ("ctrl_smoke", "ctrl_rand", "ctrl_scen", "ctrl_csr", "ctrl_policy"):
            runs += suite_runs(su, scale)
        return runs
    if suite == "ram_port":
        for sd in (1, 2, 3):
            runs.append({"bench": "ram_port", "test": "ram_port_test", "seed": sd, "plus": {"scale": scale},
                         "expect": "pass"})
        for m in ("rp_strb_ignored", "rp_read_addr_step", "rp_write_addr_stuck"):
            runs.append({"bench": "ram_port", "test": "ram_port_test", "seed": 1, "plus": {"scale": 1},
                         "expect": "detect", "mutant": m})
    elif suite == "ctrl_smoke":
        for b in ("ctrl16", "ctrl32"):
            runs.append({"bench": b, "test": "ctrl_smoke_test", "seed": 1, "expect": "pass"})
    elif suite == "ctrl_rand":
        for b in ("ctrl16", "ctrl32"):
            for sd in (1, 2, 3, 4):
                runs.append({"bench": b, "test": "ctrl_rand_test", "seed": sd, "plus": {"scale": scale},
                             "expect": "pass"})
    elif suite == "ctrl_policy":
        k = 0
        for b in ("ctrl16", "ctrl32"):
            for sched in (0, 1):
                for page in (0, 1, 2):
                    for amap in (0, 1, 2):
                        for bl in (1, 2, 4, 8):
                            k += 1
                            runs.append({"bench": b, "test": "ctrl_rand_test", "seed": 100 + k, "expect": "pass",
                                         "tag": f"sch{sched}_pg{page}_map{amap}_bl{bl}",
                                         "plus": {"scale": scale, "sched": sched, "page": page, "map": amap,
                                                  "bl": bl}})
    elif suite == "ctrl_scen":
        k = 0
        for b in ("ctrl16", "ctrl32"):
            for sc in ("thrash", "banks", "raw", "sparse", "outstanding", "storm", "policy", "reload", "drain", "errors",
                       "starve"):
                for sd in (1, 2):
                    k += 1
                    runs.append({"bench": b, "test": "ctrl_scen_test", "seed": 300 + k, "expect": "pass", "tag": sc,
                                 "plus": {"scale": scale, "scen": sc}})
            for m in (0, 1, 2):
                k += 1
                runs.append({"bench": b, "test": "ctrl_scen_test", "seed": 300 + k, "expect": "pass",
                             "tag": f"thrash_map{m}", "plus": {"scale": scale, "scen": "thrash", "map": m}})
            k += 1
            runs.append({"bench": b + "_7e", "test": "ctrl_scen_test", "seed": 300 + k, "expect": "pass", "tag": "reload_7E_cl2",
                         "plus": {"scale": scale, "scen": "reload", "grade": "-7E"}})
    elif suite == "ctrl_csr":
        for b in ("ctrl16", "ctrl32"):
            for w in ("hw_reset", "bit_bash", "access"):
                runs.append({"bench": b, "test": "ctrl_csr_test", "seed": 1, "expect": "pass", "tag": w,
                             "plus": {"scale": 1, "csr": w},
                             # registers each sequence must report verifying (a vacuous pass fails): all 26;
                             # access skips the 18 read-only ones (VERSION, CAPABILITY, 16 counters)
                             "min_verify": {"hw_reset": 26, "bit_bash": 26, "access": 8}[w]})
    elif suite == "ctrl_mut":
        # each mutant against a fixed set of runs chosen so every layer gets a chance (random traffic on both
        # widths, the RAW and refresh-storm scenarios, closed page with auto-precharge, the register reset test)
        k = 0
        for m in CTRL_MUTANTS:
            for b, test, tag, plus in (("ctrl16", "ctrl_smoke_test", "smoke", {}),
                                       ("ctrl16", "ctrl_rand_test", "rand", {"scale": 1}),
                                       ("ctrl32", "ctrl_rand_test", "rand", {"scale": 1}),
                                       ("ctrl32", "ctrl_scen_test", "raw", {"scen": "raw"}),
                                       ("ctrl16", "ctrl_scen_test", "storm", {"scen": "storm"}),
                                       # the case where Micron's model found bug #9 (FR-FCFS, closed page; seed 313)
                                       ("ctrl16", "ctrl_scen_test", "policy313", {"scen": "policy", "scale": 5, "_seed": 313}),
                                       ("ctrl16", "ctrl_rand_test", "closed", {"sched": 1, "page": 1, "scale": 1}),
                                       ("ctrl32", "ctrl_rand_test", "closed", {"page": 1, "scale": 1}),
                                       ("ctrl16", "ctrl_csr_test", "hw_reset", {"csr": "hw_reset"}),
                                       ("ctrl16", "ctrl_rand_test", "bl8", {"bl": 8, "scale": 1}),
                                       ("ctrl32", "ctrl_rand_test", "bl4", {"bl": 4, "scale": 1}),
                                       ("ctrl16", "ctrl_scen_test", "starve", {"scen": "starve"}),
                                       ("ctrl32", "ctrl_scen_test", "starve", {"scen": "starve"})):
                k += 1
                runs.append({"bench": b, "test": test, "seed": plus.get("_seed", 1), "expect": "detect", "mutant": m,
                             "tag": tag, "plus": {k: v for k, v in plus.items() if k != "_seed"}})
    elif suite == "ctrl_soak":
        # the plan's scale target (>= 1e6 AXI transactions, >= 1e7 read beats compared, counted over ctrl_full
        # and this suite): dense runs, words for transactions and streams for beats, both widths. Many short
        # seeds rather than a few long runs: a simulation's memory grows with its length (about 2.4 KB per
        # cycle, xsimlib.py), so at scale 1 every run stays small (soak_words about 0.7 GB, soak_streams
        # 1.7 GB) and more of them fit side by side; the seeds add coverage of different traffic as well.
        # At scale 1 (measured, x16): soak_words 20,064 transactions in 24 s, soak_streams 102,400 read beats in
        # 37 s; ctrl_full gives 573,732 and 6.06 million.
        k = 0
        for b in ("ctrl16", "ctrl32"):
            for sc, n in (("soak_words", 12), ("soak_streams", 24)):
                for sd in range(n):
                    k += 1
                    runs.append({"bench": b, "test": "ctrl_scen_test", "seed": 500 + k, "expect": "pass", "tag": sc,
                                 "plus": {"scen": sc, "scale": 1}})
    elif suite == "ctrl_trace":
        # Phase 11: the policy model's recorded traces (aligned placement, the prediction's) replayed into the RTL
        # in its shipped configuration, against the model (scripts/trace_stim.py, scripts/rtl_vs_model.py);
        # fft_stream is the one the published frames/s prediction is for
        import trace_stim
        for b, dq in (("ctrl16", 16), ("ctrl32", 32)):
            for tr in ("fft_stream", "fft_overlap", "fft_single", "kf_batch"):
                f = ROOT / "build" / "trace" / f"{tr}_aligned_x{dq}.stim"
                f.parent.mkdir(parents=True, exist_ok=True)
                f.write_text(trace_stim.stim(tr, "aligned", dq))
                # relative to the run directory (build/uvm/<bench>/runs/<run>): xsim's argument parser splits
                # an absolute path at the space in the workspace's name
                runs.append({"bench": b, "test": "ctrl_trace_test", "seed": 1, "expect": "pass", "tag": tr,
                             "plus": {"trace": f"../../../../trace/{f.name}"}})
    elif suite == "checker_selftest":
        runs.append({"bench": "checker_selftest", "test": "selftest", "seed": 1, "expect": "pass"})
    elif suite == "ctrl_micron":
        # smoke, random, every scenario and every fourth policy combination, with Micron's device model
        base = (suite_runs("ctrl_smoke", scale) + suite_runs("ctrl_rand", scale) + suite_runs("ctrl_scen", scale)
                + suite_runs("ctrl_policy", scale)[::4])
        for r in base:
            r = dict(r)
            r["bench"] += "_mic"
            r.pop("run_id", None)
            runs.append(r)
    elif suite == "backend":
        for bl in (1, 2, 4, 8):
            runs.append({"bench": "backend", "test": "backend_test", "seed": 1, "expect": "pass", "tag": f"bl{bl}_cl3",
                         "plus": {"bl": bl, "cl": 3}})
        runs.append({"bench": "backend", "test": "backend_test", "seed": 1, "expect": "pass", "tag": "bl2_cl2_7E",
                     "plus": {"bl": 2, "cl": 2, "grade": "-7E"}})
    else:
        sys.exit(f"unknown suite {suite}")
    for r in runs:
        r["run_id"] = (f"{r['bench']}__{r['test']}__s{r['seed']}" + (f"__{r['tag']}" if r.get("tag") else "") +
                       (f"__{r['mutant']}" if r.get("mutant") else ""))
    return runs


def build(bench, mutant=None):
    b = BENCHES[bench]
    name = bench + (f"__{mutant}" if mutant else "")
    d = BUILD / name
    d.mkdir(parents=True, exist_ok=True)
    sv, v = list(b["sv"]), list(b.get("v", []))
    if mutant:
        src, subs = MUTANTS[mutant]
        text = src.read_text()
        for old, new in subs:
            if text.count(old) != 1:
                sys.exit(f"mutant {mutant}: substitution does not apply exactly once: {old!r}")
            text = text.replace(old, new)
        mfile = d / src.name
        mfile.write_text(f"// MUTANT {mutant} of {src}\n" + text)
        sv = [mfile if f == src else f for f in sv]
        v = [mfile if f == src else f for f in v]
    stamp = d / "built.ok"
    newest = max(Path(f).stat().st_mtime for f in sv + v) if sv + v else 0
    for i in INC:
        for f in (DV / i).glob("*"):
            newest = max(newest, f.stat().st_mtime)
    if stamp.exists() and stamp.stat().st_mtime > newest:
        return d, name
    v_inc = sum((["-i", str(i)] for i in b.get("v_inc", [])), [])
    if v and xsimlib.run([xsimlib.tool("xvlog")] + v_inc + v, d, "xvlog_v.out"):
        sys.exit(f"xvlog (Verilog) failed: {d / 'xvlog_v.out'}")
    inc = sum((["-i", str(DV / i)] for i in INC), [])
    inc += sum((["-d", m] for m in b.get("defines", [])), [])
    if xsimlib.run([xsimlib.tool("xvlog"), "-sv", "-L", "uvm"] + inc + sv, d, "xvlog_sv.out"):
        sys.exit(f"xvlog (SystemVerilog) failed: {d / 'xvlog_sv.out'}")
    if xsimlib.run([xsimlib.tool("xelab"), "-L", "uvm", "-timescale", "1ns/1ps", "-debug", "typical", b["top"], "-s",
                    b["top"]], d, "xelab.out"):
        sys.exit(f"xelab failed: {d / 'xelab.out'}")
    stamp.write_text(time.ctime() + "\n")
    return d, name


# Scoreboard summary lines of benches registered by other scripts (rv_fft_soc/scripts/run_xbar.py):
# tag -> (key that must be > 0 so the run did work, keys that must be 0). Stored under the record's "extra".
EXTRA_STATS = {"TRACESTATS": ("cycles", ())}   # Phase 11 trace replay (ctrl_trace_test)


def stats(line_tag, log):
    m = re.search(rf"^{line_tag} (.*)$", log, re.M)
    out = {}
    if m:
        for kv in m.group(1).split():
            k, v = kv.split("=", 1)
            out[k] = int(v) if re.fullmatch(r"-?\d+", v) else v
    return out


def peak_mb(xsim_out):
    """The simulator's own report of its peak memory ("Simulation Memory Usage: ... (Peak: N KB)")."""
    m = re.findall(r"Peak: (\d+) KB", xsim_out.read_text(errors="replace")) if xsim_out.exists() else []
    return int(m[-1]) // 1024 if m else None


def estimate_gb(r):
    """Memory to reserve for a run: its last measured resident peak (or that of the same run without its
    mutant) x 1.2 plus 0.15 GB for the xsim launcher beside the kernel and the page cache of its files.
    Records from before rss_mb existed hold only xsim's own peak figure, about 1.25 x the resident peak on
    long runs (xsimlib.py); they are used at that ratio. No record: 2 GB."""
    for rid in (r["run_id"], r["run_id"].split("__" + r["mutant"])[0] if r.get("mutant") else None):
        f = OUT / f"{rid}.json" if rid else None
        if f and f.exists():
            rec = json.loads(f.read_text())
            rss = rec.get("rss_mb") or (rec.get("peak_mb") or 0) / 1.25
            if rss:
                return max(0.3, 1.2 * rss / 1024 + 0.15)
    return xsimlib.DEFAULT_EST_GB


def read_log(path, limit=64 << 20):
    """The run log, and the number of setup/hold warnings from Micron's $setuphold checks in it.

    A flooded log (one ctrl_micron run wrote 500 MB of these warnings before the file-size limit stopped
    it, 2026-10-30) is never read whole: lines are counted streaming, and only its first 8 MB and last
    32 MB are kept for the summary parsers (the UVM report and the *STATS lines are at the end)."""
    if not path.exists():
        return "", 0
    n = 0
    with open(path, errors="replace") as f:
        for ln in f:
            if "Timing violation in scope" in ln:
                n += 1
    if path.stat().st_size <= limit:
        return path.read_text(errors="replace"), n
    with open(path, "rb") as f:
        head = f.read(8 << 20)
        f.seek(-(32 << 20), 2)
        tail = f.read()
    return (head + b"\n[... log cut by run_uvm.read_log ...]\n" + tail).decode(errors="replace"), n


def run_one(r, builds):
    d, name = builds[(r["bench"], r.get("mutant"))]
    top = BENCHES[r["bench"]]["top"]
    rd = d / "runs" / r["run_id"]
    if rd.exists():
        shutil.rmtree(rd)
    rd.mkdir(parents=True)
    plus = {"UVM_TESTNAME": r["test"], "seed": r["seed"], **r.get("plus", {})}
    args = [xsimlib.tool("xsim"), top, "-R", "-sv_seed", str(r["seed"]), "-log", "run.log"]
    for k, v in plus.items():
        args += ["-testplusarg", f"{k}={v}"]
    # A mutant run has done its job at the first errors; letting it run on once logged 33,925 errors and grew
    # one simulation to 1.2 GB (2026-10-30). Expected-pass runs keep UVM's default (no limit).
    if r["expect"] == "detect":
        args += ["-testplusarg", "UVM_MAX_QUIT_COUNT=20,NO"]
    # xsim rewrites files inside its snapshot directory at start-up (its tcl script, kernel logs), so
    # concurrent runs each get a private copy of xsim.dir (about 8 MB), removed after the run.
    shutil.copytree(d / "xsim.dir", rd / "xsim.dir", symlinks=True)
    t0 = time.time()
    info = {}
    # A failed licence check is the tool's, not the run's: the simulation never started. Retried (and
    # recorded); xsimlib spaces starts to avoid it.
    lic_retries = 0
    while True:
        rc = xsimlib.run(args, rd, "xsim.out", est_gb=estimate_gb(r), info=info)
        out = rd / "xsim.out"
        if lic_retries < 3 and out.exists() and "Could not obtain the necessary license" in out.read_text(errors="replace"):
            lic_retries += 1
            time.sleep(10)
            continue
        break
    wall = time.time() - t0
    pk = peak_mb(rd / "xsim.out")
    shutil.rmtree(rd / "xsim.dir", ignore_errors=True)
    for f in rd.glob("*.wdb"):
        f.unlink()
    log, n_tchk = read_log(rd / "run.log")
    # (no space after the colon once a count reaches 5 digits: "UVM_ERROR :33925")
    uvm = {k: int(m.group(1)) if (m := re.search(rf"^{k} :\s*(\d+)", log, re.M)) else -1
           for k in ("UVM_WARNING", "UVM_ERROR", "UVM_FATAL")}
    sb = stats("SBSTATS", log)
    sva = stats("SVASTATS", log)
    st = stats("SELFTESTSTATS", log)
    tstat = stats("TIMINGSTATS", log)
    ctr = stats("CTRSTATS", log)
    smoke = stats("SMOKESTATS", log)
    pred = stats("PREDSTATS", log)
    mem = stats("MEMSTATS", log)
    n_assert = sum(1 for ln in log.splitlines() if "[ASSERT]" in ln)
    # Micron's model: "<instance> : at time <t> ERROR: <rule>" for every violation it sees (-d MICRON benches)
    n_dev_err = sum(1 for ln in log.splitlines() if re.search(r" : at time .* ERROR: ", ln))
    be = stats("BACKENDSTATS", log)
    n_verify = sum(1 for ln in log.splitlines() if re.search(r"\[uvm_reg_\w+_seq\] Verifying", ln))
    extra = {tag: stats(tag, log) for tag in EXTRA_STATS}
    extra = {tag: v for tag, v in extra.items() if v}
    extra_ok = all(v.get(EXTRA_STATS[tag][0], 0) > 0 and all(v.get(k, 1) == 0 for k in EXTRA_STATS[tag][1])
                   for tag, v in extra.items())
    crashed = "FATAL_ERROR" in log or uvm["UVM_ERROR"] < 0
    first = next((ln for ln in log.splitlines() if re.match(r"UVM_(ERROR|FATAL) /", ln) or "SVA FAIL" in ln or
                  "FATAL_ERROR" in ln or "[ASSERT]" in ln or re.search(r" : at time .* ERROR: ", ln) or
                  "Timing violation in scope" in ln), None)
    bench_pass = (not crashed and rc == 0 and uvm["UVM_ERROR"] == 0 and uvm["UVM_FATAL"] == 0 and
                  sb.get("mismatches", 0) == 0 and sb.get("order_errors", 0) == 0 and
                  sb.get("resp_errors", 0) == 0 and sva.get("fail_count", 0) == 0 and n_assert == 0 and n_dev_err == 0 and n_tchk == 0 and
                  # (the checker self-test injects violations on purpose; its own SELFTESTSTATS is the verdict)
                  (st or tstat.get("violations", 0) == 0) and pred.get("mismatches", 0) == 0 and
                  pred.get("bound_failures", 0) == 0 and mem.get("mismatches", 0) == 0 and
                  (not be or (be.get("bad", 1) == 0 and be.get("checked", 0) > 0 and be.get("violations", 1) == 0 and
                              be.get("init_done", 0) == 1)) and n_verify >= r.get("min_verify", 0) and
                  (not st or (st.get("failed", 1) == 0 and st.get("cases", 0) > 0)) and extra_ok)
    ok = bench_pass if r["expect"] == "pass" else (not bench_pass and not crashed)
    (OUT / "cov").mkdir(parents=True, exist_ok=True)
    (OUT / "cov" / f"{r['run_id']}.txt").write_text("\n".join(ln for ln in log.splitlines()
                                                              if ln.startswith("COVBIN")) + "\n")
    rec = {"schema": "rtl-regression-v1", "project": "sdram_ctrl", "bench": r["bench"], "test": r["test"],
           "seed": r["seed"], "config": {"mutant": r.get("mutant"), "plus": plus, "build": name},
           "counts": {**{k.lower(): v for k, v in uvm.items()}, **sb, "sva_failures": sva.get("fail_count", -1),
                      **({"selftest_cases": st.get("cases"), "selftest_failed": st.get("failed")} if st else {}),
                      "rtl_asserts": n_assert, **({"device_model_errors": n_dev_err, "device_setup_hold": n_tchk} if "_mic" in r["bench"] else {}), **({"ral_verified": n_verify} if r.get("min_verify") else {}),
                      **({"timing_commands": tstat.get("commands"), "timing_violations": tstat.get("violations")}
                         if tstat else {})},
           "backend": be or None, "counters": ctr or None, "smoke": smoke or None, "predictor": pred or None, "placement": mem or None,
           "extra": extra or None,
           "timing": {"sim_cycles": None}, "expect": r["expect"],
           "detected": (not bench_pass) if r["expect"] == "detect" else None,
           "first_failure": first, "killed_by": killed_by(log, sb, pred) if not bench_pass else None,
           "crashed": crashed, "result": "PASS" if ok else "FAIL", "run_id": r["run_id"],
           "wall_s": round(wall, 2), "returncode": rc, "peak_mb": pk, "rss_mb": info.get("rss_mb"), "licence_retries": lic_retries,
           "tools": {"simulator": f"Vivado xsim {xsimlib.version()}", "uvm": xsimlib.uvm_version()}}
    (OUT / f"{r['run_id']}.json").write_text(json.dumps(rec, indent=1) + "\n")
    return rec


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--suite", required=True)
    ap.add_argument("--jobs", type=int, default=4)
    ap.add_argument("--only", default="")
    ap.add_argument("--scale", type=int, default=5)
    ap.add_argument("--build-jobs", type=int, default=1,
                    help="parallel builds (each xelab is multi-threaded and memory-capped; the slice caps the total)")
    ap.add_argument("--rerun-failed", action="store_true",
                    help="run only the suite's runs whose last record is missing or not PASS, then rebuild the "
                         "suite summary from every run's record (the summary lists the reruns)")
    a = ap.parse_args()
    every = suite_runs(a.suite, a.scale)
    runs = [r for r in every if not a.only or any(s in r["run_id"] for s in a.only.split(","))]
    if a.rerun_failed:
        def last_ok(r):
            f = OUT / f"{r['run_id']}.json"
            return f.exists() and json.loads(f.read_text()).get("result") == "PASS"
        runs = [r for r in runs if not last_ok(r)]
    OUT.mkdir(parents=True, exist_ok=True)
    t0 = time.time()
    builds = {}
    keys = sorted({(r["bench"], r.get("mutant")) for r in runs}, key=lambda k: (k[0], k[1] or ""))
    with cf.ThreadPoolExecutor(max(1, a.build_jobs)) as ex:
        for key, res in zip(keys, ex.map(lambda k: build(*k), keys)):
            builds[key] = res
    t_build = time.time() - t0
    with cf.ThreadPoolExecutor(a.jobs) as ex:
        recs = list(ex.map(lambda r: run_one(r, builds), runs))
    for rec in recs:
        c = rec["counts"]
        print(f"{rec['result']:4s} {rec['run_id']:60s} {rec['expect']:6s} beats {c.get('beats', '-')!s:>7} "
              f"mism {c.get('mismatches', '-')} uvm_err {c.get('uvm_error')} sva {c.get('sva_failures')} "
              f"{rec['wall_s']} s" + (f"  first: {rec['first_failure'][:90]}" if rec['first_failure'] else ""))
    summ = {"schema": "uvm-suite-v1", "suite": a.suite, "runs": len(recs),
            "passed": sum(r["result"] == "PASS" for r in recs), "build_s": round(t_build, 1),
            "wall_s": round(time.time() - t0, 1), "records": [r["run_id"] for r in recs],
            "tools": recs[0]["tools"] if recs else {}}
    sfile = ROOT / "results" / f"uvm_{a.suite}_summary.json"
    if a.rerun_failed:
        # the suite's result is every run's latest record; time is the first pass plus the reruns
        prev = json.loads(sfile.read_text()) if sfile.exists() else {}
        allrec = [json.loads((OUT / f"{r['run_id']}.json").read_text()) for r in every
                  if (OUT / f"{r['run_id']}.json").exists()]
        summ.update({"runs": len(every), "passed": sum(r["result"] == "PASS" for r in allrec),
                     "records": [r["run_id"] for r in every],
                     "wall_s": round(prev.get("wall_s", 0) + time.time() - t0, 1),
                     "build_s": round(prev.get("build_s", 0) + t_build, 1),
                     "reruns": prev.get("reruns", []) + [r["run_id"] for r in recs],
                     "tools": prev.get("tools") or summ["tools"]})
        recs = allrec
    if not a.only or a.rerun_failed:
        sfile.write_text(json.dumps(summ, indent=1) + "\n")
    if a.suite.endswith("_mut"):
        mut = {}
        for rec in recs:
            m = rec["config"]["mutant"]
            e = mut.setdefault(m, {"runs": 0, "detected_by_runs": 0, "layers": {}, "crashed": 0})
            e["runs"] += 1
            e["crashed"] += rec["crashed"]
            if rec["detected"] and not rec["crashed"]:
                e["detected_by_runs"] += 1
                e["layers"][rec["killed_by"] or "unclassified"] = e["layers"].get(rec["killed_by"] or "unclassified", 0) + 1
        for m, e in mut.items():
            e["killed"] = e["detected_by_runs"] > 0
            print(f"{m:16s} {'KILLED' if e['killed'] else 'SURVIVED':8s} {e['detected_by_runs']}/{e['runs']} runs  {e['layers']}")
        mname = "mutation.json" if a.suite == "ctrl_mut" else f"mutation_{a.suite}.json"
        (ROOT / "results" / mname).write_text(json.dumps(mut, indent=1) + "\n")
        print(f"{sum(e['killed'] for e in mut.values())}/{len(mut)} mutants killed")
    print(f"{summ['passed']}/{summ['runs']} passed ({a.suite}), build {t_build:.0f} s, total {summ['wall_s']} s")
    sys.exit(0 if summ["passed"] == summ["runs"] else 1)


if __name__ == "__main__":
    main()
