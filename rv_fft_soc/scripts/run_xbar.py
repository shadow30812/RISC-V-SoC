#!/usr/bin/env python3
"""UVM regression for axi4_xbar (rv_fft_soc v2.2, Project 7 Phase 9).

    python3 scripts/run_xbar.py --suite xbar [--jobs 4] [--scale N]
    python3 scripts/run_xbar.py --suite xbar_mut [--jobs 4]

The environment (dv/xbar_env) is built from sdram_ctrl's VIP, so this script reuses sdram_ctrl's regression
driver (deps/sdram_ctrl/scripts/run_uvm.py) rather than copying it: it registers the crossbar bench, its
suites and its mutants, and points the build and result directories here. Every simulation therefore runs
the same way as sdram_ctrl's (nice 19, cores 0-11, a memory-limited scope, a time limit) and leaves the same
records: results/xbar/uvm/<run>.json, results/xbar/uvm/cov/<run>.txt, results/uvm_<suite>_summary.json.

Suites:
  xbar      xbar_rand_test (4 seeds), xbar_contend_test (2 seeds: one per slave), xbar_order_test (2 seeds);
            bridge_test (3 seeds: axil2axi4 between the AXI4-Lite agent and a reactive AXI4 slave)
  xbar_mut  planted crossbar bugs, each against the xbar suite's runs (each must make a run fail);
            summary in results/mutation_xbar_mut.json
A run passes with 0 UVM errors (routing scoreboard, order check), 0 protocol-checker and 0 RTL-assertion
failures (fairness, FIFO bounds).
"""

import sys
from pathlib import Path

SOC = Path(__file__).resolve().parent.parent
SD = SOC / "deps" / "sdram_ctrl"
sys.path.insert(0, str(SD / "scripts"))
import run_uvm as R  # noqa: E402

R.ROOT = SOC                                   # suite summaries: results/uvm_<suite>_summary.json
R.OUT = SOC / "results" / "xbar" / "uvm"
R.BUILD = SOC / "sim" / "xbar_uvm"
XBAR = SOC / "rtl" / "axi4_xbar.sv"
R.BENCHES["xbar"] = {"top": "tb_xbar",
                     "sv": R.COMMON + [SOC / "dv/xbar_env/xbar_pkg.sv", SOC / "tb/sva/axi4_protocol_sva.sv", XBAR,
                                       SOC / "dv/xbar_env/tb_xbar.sv"]}
BRIDGE = SOC / "rtl" / "axil2axi4.sv"
R.BENCHES["bridge"] = {"top": "tb_bridge",
                       "sv": R.COMMON + [SD / "dv/agents/axil_agent/axil_if.sv", SD / "dv/agents/axil_agent/axil_pkg.sv",
                                         SOC / "dv/xbar_env/bridge_pkg.sv",
                                         SOC / "deps/fft_amba/tb/assertions/axil_protocol_sva.sv",
                                         SOC / "tb/sva/axi4_protocol_sva.sv", BRIDGE, SOC / "dv/xbar_env/tb_bridge.sv"]}
XBAR_MUTANTS = {
    # W of a burst sent to whichever slave won AW last, not to the one its own AW went to
    "w_route_any": (XBAR, [("w_go[m] = wr_n[m] != 0 && wo_n[w_dst[m]] != 0 && wo_q[w_dst[m]][0] == MI_W'(m);",
                            "w_go[m] = wr_n[m] != 0;")]),
    # the master index not prepended: responses route back by the slave's ID bits alone
    "id_no_index": (XBAR, [("m_awid[s]    = {aw_win[s], s_awid[aw_win[s]]};", "m_awid[s]    = {1'b0, s_awid[aw_win[s]]};")]),
    # no same-ID ordering stall
    "no_id_stall": (XBAR, [("ar_ok[m] = (rcnt[m][s_arid[m]] == 0 || rslv[m][s_arid[m]] == ar_t[m]) && rcnt[m][s_arid[m]] != C_W'(MAX_OUT);",
                            "ar_ok[m] = 1'b1;")]),
    # round-robin pointer never advances (master 0 always first)
    "rr_stuck": (XBAR, [("if (aw_hs[t]) begin aw_lock[t] <= 1'b0; aw_ptr[t] <= MI_W'((int'(aw_win[t]) + 1) % NM); end",
                         "if (aw_hs[t]) begin aw_lock[t] <= 1'b0; end")]),
    # the default slave answers OKAY instead of DECERR
    "decerr_okay": (XBAR, [("t_bvalid[NS] = d_bvalid; t_bid[NS] = d_bid; t_bresp[NS] = 2'b11;",
                            "t_bvalid[NS] = d_bvalid; t_bid[NS] = d_bid; t_bresp[NS] = 2'b00;")]),
    # an R burst's grant released after every beat (bursts from two slaves may interleave at a master)
    "r_no_lock": (XBAR, [("else begin r_lock[m] <= 1'b1; r_gnt[m] <= r_win[m]; end",
                          "else begin r_lock[m] <= 1'b0; end")]),
}
BRIDGE_MUTANTS = {
    # the slave's write response not passed back (always OKAY)
    "br_bresp_okay": (BRIDGE, [("s_axil_bvalid <= 1'b1; s_axil_bresp <= m_axi_bresp; ws <= W_BACK;",
                                "s_axil_bvalid <= 1'b1; s_axil_bresp <= 2'b00; ws <= W_BACK;")]),
    # write strobes dropped (every byte written)
    "br_strb_full": (BRIDGE, [("m_axi_wstrb <= s_axil_wstrb;", "m_axi_wstrb <= 4'hF;")]),
}
R.EXTRA_STATS["XBARSTATS"] = ("matched", ["mismatches", "misrouted", "order_errors"])
R.EXTRA_STATS["BRIDGESTATS"] = ("matched", ["mismatches"])
R.MUTANTS.update(XBAR_MUTANTS)
R.MUTANTS.update(BRIDGE_MUTANTS)

_orig_suite_runs = R.suite_runs


def suite_runs(suite, scale):
    if suite not in ("xbar", "xbar_mut"):
        return _orig_suite_runs(suite, scale)
    base = []
    for sd in (1, 2, 3, 4):
        base.append({"test": "xbar_rand_test", "seed": sd, "plus": {"scale": scale}})
    for sd in (1, 2):
        base.append({"test": "xbar_contend_test", "seed": sd, "plus": {"scale": scale}})
        base.append({"test": "xbar_order_test", "seed": sd, "plus": {"scale": scale}})
    bridge = [{"test": "bridge_test", "seed": sd, "plus": {}} for sd in (1, 2, 3)]
    runs = []
    groups = [("xbar", base, [None] if suite == "xbar" else list(XBAR_MUTANTS)),
              ("bridge", bridge, [None] if suite == "xbar" else list(BRIDGE_MUTANTS))]
    for bench, tests, muts in groups:
        for m in muts:
            for b in tests:
                r = {"bench": bench, **b, "expect": "pass" if m is None else "detect"}
                if m:
                    r["mutant"] = m
                r["run_id"] = f"{bench}__{r['test']}__s{r['seed']}" + (f"__{m}" if m else "")
                runs.append(r)
    return runs


R.suite_runs = suite_runs

if __name__ == "__main__":
    R.main()
