#!/usr/bin/env python3
"""Harness self-check: every mutant is one deliberate defect in a SoC block,
and its unit bench must detect it.

    python3 scripts/mutation_check.py [--only tb_axil_interconnect]

A mutant is a single text replacement in one RTL file, compiled into a
private copy under sim/build/mut/. Each mutant runs the bench profiles listed
with it (2 seeds each); it is detected if any run fails. Result:
results/mutation.json (results/mutation_only.json for an --only run).
"""

import argparse
import json
import sys
import time

import soclib

# name: (bench, rtl file, old text, new text, profiles, what it breaks[, plusargs])
MUTANTS = {
    # ---- mmio2axil
    "br_wstrb": ("tb_mmio2axil", "rtl/mmio2axil.sv", "assign m_axil_wstrb  = 4'hF;", "assign m_axil_wstrb  = 4'h1;",
                 ["rand"], "byte strobe instead of a word write"),
    "br_rdata_on_err": ("tb_mmio2axil", "rtl/mmio2axil.sv",
                        "(!write_q && resp_code == RESP_OKAY) ? m_axil_rdata : 32'h0",
                        "(!write_q) ? m_axil_rdata : 32'h0", ["err"], "error responses return slave data"),
    "br_err_only_slverr": ("tb_mmio2axil", "rtl/mmio2axil.sv", "err_valid     <= (resp_code != RESP_OKAY);",
                           "err_valid     <= (resp_code == 2'b10);", ["err"], "DECERR not reported to the timer"),
    "br_w_needs_both": ("tb_mmio2axil", "rtl/mmio2axil.sv", "if (m_axil_wready) m_axil_wvalid <= 1'b0;",
                        "if (m_axil_wready && m_axil_awready) m_axil_wvalid <= 1'b0;", ["rand"],
                        "W held until AW and W handshake in the same cycle (W issued twice)"),
    "br_no_done": ("tb_mmio2axil", "rtl/mmio2axil.sv", "            state         <= DONE;",
                   "            state         <= IDLE;", ["fast"], "DONE state removed (= the double-issue variant)"),
    # ---- axil_interconnect
    "ic_forward_to_orphan": ("tb_axil_interconnect", "rtl/axil_interconnect.sv",
                             "wire hit_orphan  = |(hit & (orphan_b | orphan_r));", "wire hit_orphan  = 1'b0;",
                             ["late"], "requests forwarded to a slave that still owes a late response"),
    "ic_no_swallow": ("tb_axil_interconnect", "rtl/axil_interconnect.sv",
                      "m_axil_rready[i] = orphan_r[i] || ", "m_axil_rready[i] = ", ["late"],
                      "late read responses never accepted"),
    "ic_decerr_as_slverr": ("tb_axil_interconnect", "rtl/axil_interconnect.sv",
                            "s_axil_rresp  <= DECERR;", "s_axil_rresp  <= SLVERR;", ["rand"],
                            "unmapped reads answer SLVERR"),
    "ic_slow_watchdog": ("tb_axil_interconnect", "rtl/axil_interconnect.sv", "(wdt == CW'(WDT_CYCLES - 1))",
                         "(wdt == CW'(2 * WDT_CYCLES - 1))", ["late"], "watchdog limit doubled"),
    "ic_write_before_w": ("tb_axil_interconnect", "rtl/axil_interconnect.sv",
                          "wire        take_write = aw_full && w_full;", "wire        take_write = aw_full;",
                          ["rand", "dual"], "write forwarded before its W beat arrived"),
    "ic_mask_low_bits": ("tb_axil_interconnect", "rtl/axil_interconnect.sv",
                         "hit[i] = (dec_addr & MASK[i]) == BASE[i];",
                         "hit[i] = (dec_addr & MASK[i] & 32'hFFFF_0000) == BASE[i];", ["rand"],
                         "decode ignores the low half of the mask (regions alias)"),
    # ---- stream ports
    "tx_no_block": ("tb_stream_ports", "rtl/axil2axis_tx.sv", "assign wr_ack        = push_ok ? m_axis_tready : 1'b1;",
                    "assign wr_ack        = 1'b1;", ["stall"], "TX write acknowledged while the FIFO is full"),
    "tx_last_wrong": ("tb_stream_ports", "rtl/axil2axis_tx.sv", "m_axis_tvalid && wr_addr[2];",
                      "m_axis_tvalid && !wr_addr[2];", ["frames"], "DATA / DATA_LAST swapped"),
    "tx_free_plus1": ("tb_stream_ports", "rtl/axil2axis_tx.sv",
                      "wire [16:0] free = full ? 17'd0 : 17'(DEPTH) - 17'(wr_level);",
                      "wire [16:0] free = full ? 17'd0 : 17'(DEPTH) - 17'(wr_level) + 17'd1;", ["stall"],
                      "FREE overstates the free space by one"),
    "rx_pop_on_status": ("tb_stream_ports", "rtl/axis2axil_rx.sv", "assign s_axis_tready = rd_req && is_data;",
                         "assign s_axis_tready = rd_req;", ["rand"], "a STATUS read pops a beat"),
    "rx_last_popped_stuck": ("tb_stream_ports", "rtl/axis2axil_rx.sv",
                             "else if (s_axis_tvalid && s_axis_tready) last_popped <= s_axis_tlast;",
                             "else if (1'b0) last_popped <= s_axis_tlast;", ["frames"], "LAST_POPPED never updated"),
    "rx_level_not_gated": ("tb_stream_ports", "rtl/axis2axil_rx.sv",
                           "wire [15:0] level = s_axis_tvalid ? 16'(rd_level) : 16'h0;",
                           "wire [15:0] level = 16'(rd_level);", ["fast"],
                           "LEVEL not cleared while EMPTY (postmortem S1)",
                           {"n": 1500, "t_cpu": 10000, "t_dsp": 10000, "same_clock": True}),
    # ---- AXI4-Lite CDC
    "cdc_drop_rresp": ("tb_axil_cdc", "rtl/axil_cdc.sv", ".s_axis_tdata({m_axil_rresp, m_axil_rdata})",
                       ".s_axis_tdata({2'b00, m_axil_rdata})", ["single"], "R response code lost in the crossing"),
    "cdc_wstrb_lost": ("tb_axil_cdc", "rtl/axil_cdc.sv", ".s_axis_tdata({s_axil_wstrb, s_axil_wdata})",
                       ".s_axis_tdata({4'hF, s_axil_wdata})", ["pipe"], "W strobes replaced by 4'hF"),
    # ---- axil_clint (Project 4 Phase G: the precise-mode SoC's interrupt source)
    "clint_cmp_strict": ("tb_axil_clint", "rtl/axil_clint.sv", "assign irq_timer    = (mtime >= mtimecmp);",
                         "assign irq_timer    = (mtime > mtimecmp);", ["rand"],
                         "timer interrupt one cycle late (mtime > mtimecmp)"),
    "clint_strb_ignored": ("tb_axil_clint", "rtl/axil_clint.sv",
                           "assign wr_err = !known(wr_addr) || (wr_strb != 4'hF);",
                           "assign wr_err = !known(wr_addr);", ["rand"], "partial-strobe writes accepted"),
    "clint_time_hi_ro": ("tb_axil_clint", "rtl/axil_clint.sv", "          A_TIME_HI: mtime[63:32]    <= wr_data;\n",
                         "", ["rand"], "MTIME_HI writes ignored"),
    "clint_msip_reset_1": ("tb_axil_clint", "rtl/axil_clint.sv", "      msip     <= 1'b0;", "      msip     <= 1'b1;",
                           ["rand"], "software interrupt pending from reset"),
    # ---- Project 5: axi4_dma (tb_axi4_dma)
    "dma_no_4k": ("tb_axi4_dma", "rtl/axi4_dma.sv", "    if (b > 32'(to_4k)) b = 32'(to_4k);\n", "", ["mm2s"],
                  "bursts may cross a 4 KB boundary", {"n": 100}),
    "dma_arlen_plus1": ("tb_axi4_dma", "rtl/axi4_dma.sv", "m_axi_arlen   <= 8'(mi_beats - 9'd1);",
                        "m_axi_arlen   <= 8'(mi_beats);", ["mm2s"], "read bursts one beat too long", {"n": 100}),
    "dma_tlast_every_burst": ("tb_axi4_dma", "rtl/axi4_dma.sv", "mq_last[mq_wr] <= ar_last_r;",
                              "mq_last[mq_wr] <= 1'b1;", ["mm2s"], "TLAST at the end of every burst", {"n": 100}),
    "dma_outstanding_plus1": ("tb_axi4_dma", "rtl/axi4_dma.sv", "(mi_out < 3'({1'b0, maxout_m1} + 3'd1))",
                              "(mi_out <= 3'({1'b0, maxout_m1} + 3'd1))", ["mm2s"],
                              "one more outstanding read than MAX_OUTSTANDING", {"n": 100}),
    "dma_bl_old_value": ("tb_axi4_dma", "rtl/axi4_dma.sv", "mi_bl <= bl_eff[0];", "mi_bl <= blog2[0];", ["mm2s"],
                         "a start uses the previous BURST_LOG2 (finding P5)", {"n": 100}),
    "dma_queue_ignored": ("tb_axi4_dma", "rtl/axi4_dma.sv", "wire       m_go_next = !m_go_cur && npend[0]",
                          "wire       m_go_next = 1'b0 && npend[0]", ["mm2s"], "a queued MM2S transfer never starts",
                          {"n": 100, "timeout_us": 20000}),
    "dma_irq_ignores_enable": ("tb_axi4_dma", "rtl/axi4_dma.sv", "assign irq_mm2s_done = done[0] && irq_en[0];",
                               "assign irq_mm2s_done = done[0];", ["mm2s"], "MM2S done interrupt ignores IRQ_EN",
                               {"n": 100}),
    "dma_err_addr_burst": ("tb_axi4_dma", "rtl/axi4_dma.sv",
                           "erraddr_r[0] <= mq_addr[mq_rd] + {21'b0, ms_beat, 2'b00};",
                           "erraddr_r[0] <= mq_addr[mq_rd];", ["err"], "MM2S ERR_ADDR is the burst, not the beat",
                           {"n": 10}),
    "dma_no_drain": ("tb_axi4_dma", "rtl/axi4_dma.sv", "          if (mi_out > 3'd1 || m_axi_arvalid) ms_drain <= 1'b1;\n",
                     "", ["err"], "bursts after an error are emitted, not drained", {"n": 10}),
    "dma_error_edge_load": ("tb_axi4_dma", "rtl/axi4_dma.sv",
                            "if (mi_load && !abort_p[0] && !(r_hs && r_err_now)) begin",
                            "if (mi_load && !abort_p[0]) begin", ["err"],
                            "an AR loaded in the cycle of an error beat (finding P7)", {"n": 40}),
    "dma_tlast_not_frozen": ("tb_axi4_dma", "rtl/axi4_dma.sv", "wire       ms_final  = ms_stop_vis &&",
                             "wire       ms_final  = mi_stop &&", ["abort"],
                             "TLAST may change under a held beat after ABORT (finding P6)", {"n": 40}),
    "dma_abort_ignored": ("tb_axi4_dma", "rtl/axi4_dma.sv", "      if (abort_p[0] && busy[0]) begin\n        mi_stop <= 1'b1;",
                          "      if (1'b0) begin\n        mi_stop <= 1'b1;", ["abort"], "MM2S ABORT ignored", {"n": 10}),
    "dma_len0_accepted": ("tb_axi4_dma", "rtl/axi4_dma.sv",
                          "return a[1:0] == 2'b00 && l != 32'd0 && l <= 32'd65535;", "return a[1:0] == 2'b00;",
                          ["badcfg"], "LENGTH 0 / > 65535 not rejected", {"timeout_us": 20000}),
    "dma_mode_unguarded": ("tb_axi4_dma", "rtl/axi4_dma.sv",
                           "if (route_idle && !busy[0] && !busy[1]) mode_dma <= wr_data[0];\n          else mode_err <= 1'b1;",
                           "mode_dma <= wr_data[0];", ["mode"], "MODE changes while busy"),
    "dma_s2mm_early_aw": ("tb_axi4_dma", "rtl/axi4_dma.sv", "(32'(sf_cnt) >= 32'(ws_beats));",
                          "(32'(sf_cnt) >= 32'd1);", ["s2mm"], "S2MM burst started before its data is buffered",
                          {"n": 100}),
    "dma_actual_minus1": ("tb_axi4_dma", "rtl/axi4_dma.sv", "en_len[en_wr] <= sa_cnt + 32'd1;",
                          "en_len[en_wr] <= sa_cnt;", ["s2mm"], "ACTUAL_LENGTH one short", {"n": 100}),
    "dma_overflow_no_drop": ("tb_axi4_dma", "rtl/axi4_dma.sv", "          if (!s_axis_tlast) sa_drop <= 1'b1;\n", "",
                             ["s2mm"], "after an overflow the rest of the frame is not dropped",
                             {"n": 100, "timeout_us": 30000}),
    "dma_completed_stuck": ("tb_axi4_dma", "rtl/axi4_dma.sv", "            completed[1] <= completed[1] + 32'd1;", "",
                            ["s2mm"], "S2MM COMPLETED never counts", {"n": 100}),
    # ---- Project 5: the core's DMA port and D-cache snoop (tb_dma_ram_port; RV32IMC_Zicsr v2.1 sources)
    "rp_range_unchecked": ("tb_dma_ram_port", "deps/rv32imc_zicsr/src/axi4_ram_port.v",
                           "in_ram = (a[31:ADDR_WIDTH+2] == BASE_ADDR[31:ADDR_WIDTH+2]) && (a[1:0] == 2'b00);",
                           "in_ram = (a[1:0] == 2'b00);", ["rand"], "addresses outside the data RAM accepted",
                           {"n": 150}),
    "rp_wstrb_ignored": ("tb_dma_ram_port", "deps/rv32imc_zicsr/src/axi4_ram_port.v", "assign ram_be      = s_axi_wstrb;",
                         "assign ram_be      = 4'hF;", ["rand"], "WSTRB ignored", {"n": 150}),
    "rp_rlast_early": ("tb_dma_ram_port", "deps/rv32imc_zicsr/src/axi4_ram_port.v", "p_last  <= (r_issue == 9'd1);",
                       "p_last  <= (r_issue == 9'd2);", ["rand"], "RLAST one beat early", {"n": 150}),
    "rp_fifo_overrun": ("tb_dma_ram_port", "deps/rv32imc_zicsr/src/axi4_ram_port.v",
                        "(r_issue != 9'd0) && (f_after != 2'd2);", "(r_issue != 9'd0);", ["rand"],
                        "reads issued without FIFO space (beats lost under RREADY back-pressure)", {"n": 150}),
    "rp_snoop_off": ("tb_dma_ram_port", "deps/rv32imc_zicsr/src/axi4_ram_port.v",
                     "assign snoop_valid = w_beat && w_inram && (s_axi_wstrb != 4'b0000);",
                     "assign snoop_valid = 1'b0;", ["snoop"], "no snoop: DMA writes leave stale D-cache lines",
                     {"n": 5}),
    "dc_snoop_misses_alias": ("tb_dma_ram_port", "deps/rv32imc_zicsr/src/dcache.v",
                              "wire snoop_hit = snoop_valid && (stag_line == snoop_addr[MEM_ADDR_WIDTH-1:CACHE_ADDR_BITS]);",
                              "wire snoop_hit = snoop_valid && (stag_line == snoop_addr[MEM_ADDR_WIDTH-1:CACHE_ADDR_BITS]) && !tag_array[sidx][RAM_TAG_BITS];",
                              ["snoop"], "the snoop misses a line filled through an alias address", {"n": 10}),
    "dc_no_fill_poison": ("tb_dma_ram_port", "deps/rv32imc_zicsr/src/dcache.v",
                          "valid_array[index] <= !(snoop_fill || fill_poison);", "valid_array[index] <= !snoop_fill;",
                          ["race"], "a fill read before a DMA write becomes valid (finding P4)",
                          {"n": 10, "allow_collisions": True}),
    "dc_no_fill_kill": ("tb_dma_ram_port", "deps/rv32imc_zicsr/src/dcache.v",
                        "valid_array[index] <= !(snoop_fill || fill_poison);", "valid_array[index] <= 1'b1;",
                        ["race"], "a fill racing a DMA write always becomes valid", {"n": 10, "allow_collisions": True}),
    # ---- Project 5: interrupt controller and stream routers (tb_intc_route)
    "intc_claim_highest": ("tb_intc_route", "rtl/axil_intc.sv",
                           "for (int i = N_SRC - 1; i >= 0; i--) if (pending[i]) claim = 32'(i + 1);",
                           "for (int i = 0; i < N_SRC; i++) if (pending[i]) claim = 32'(i + 1);", ["intc"],
                           "CLAIM returns the highest pending source", {"n": 2000}),
    "intc_ignores_enable": ("tb_intc_route", "rtl/axil_intc.sv", "wire [N_SRC-1:0] pending = src & enable;",
                            "wire [N_SRC-1:0] pending = src;", ["intc"], "PENDING and irq ignore ENABLE", {"n": 2000}),
    "intc_ro_writable": ("tb_intc_route", "rtl/axil_intc.sv",
                         "wire wr_ok = (wr_strb == 4'hF) && (wr_addr == 4'h4 || wr_addr == 4'h8);",
                         "wire wr_ok = (wr_strb == 4'hF);", ["intc"], "writes to PENDING / RAW accepted", {"n": 2000}),
    "route_rx_ready_pio": ("tb_intc_route", "rtl/axis_route.sv", "assign s_tready  = sel ? (!r_valid || m1_tready) : m0_tready;",
                           "assign s_tready  = m0_tready;", ["route"], "RX router takes TREADY from the PIO side always",
                           {"n": 1000}),
    "route_idle_ignores_frame": ("tb_intc_route", "rtl/axis_route.sv",
                                 "assign idle      = !in_frame && !s0_tvalid && !s1_tvalid;",
                                 "assign idle      = !s0_tvalid && !s1_tvalid;", ["route"],
                                 "TX router idle inside a frame (MODE could split it)", {"n": 1000}),
    "route_tlast_ungated": ("tb_intc_route", "rtl/axis_route.sv", "assign m0_tlast  = !sel && s_tlast && s_tvalid;",
                            "assign m0_tlast  = s_tlast;", ["route"], "TLAST reaches the unselected RX sink",
                            {"n": 1000}),
}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--only", default="")
    a = ap.parse_args()
    t0 = time.time()
    rows = []
    outdir = soclib.BUILD / "mut_results"
    outdir.mkdir(parents=True, exist_ok=True)
    # check every pattern before building anything (a stale one used to stop a long run halfway)
    for name, spec in MUTANTS.items():
        n = (soclib.ROOT / spec[1]).read_text().count(spec[2])
        if n != 1:
            sys.exit(f"{name}: pattern found {n} times in {spec[1]}")
    for name, spec in MUTANTS.items():
        bench, rtl, old, new, profiles, what = spec[:6]
        extra = spec[6] if len(spec) > 6 else {}
        if a.only and bench not in a.only.split(","):
            continue
        src = (soclib.ROOT / rtl).read_text()
        if src.count(old) != 1:
            sys.exit(f"{name}: pattern found {src.count(old)} times in {rtl}")
        mdir = soclib.BUILD / "mut" / name
        mdir.mkdir(parents=True, exist_ok=True)
        mfile = mdir / pathlib_name(rtl)
        mfile.write_text(src.replace(old, new))
        exe = soclib.build(bench, tag=f"mut_{name}", overrides={rtl: mfile})
        fails = []
        for prof in profiles:
            for seed in (1, 2):
                plus = {"seed": seed, "profile": prof, "n": 1500}
                if bench == "tb_stream_ports":
                    plus.update(n=400, t_cpu=10000, t_dsp=7000)
                if bench == "tb_axil_cdc":
                    plus.update(n=1000, t_s=10000, t_m=7000)
                plus.update(extra)
                rec = soclib.run(exe, f"mut_{name}_{prof}_s{seed}", bench, plus,
                                 {"profile": prof, "mutant": name}, seed, outdir, expect="detect", timeout=600)
                if rec["detected"]:
                    fails.append({"run": rec["run_id"], "first_failure": rec["first_failure"]})
        rows.append({"mutant": name, "bench": bench, "file": rtl, "defect": what, "profiles": profiles,
                     "detected": bool(fails), "detecting_runs": len(fails),
                     "first_failure": fails[0]["first_failure"] if fails else None})
        print(f"{name:22s} {'DETECTED' if fails else 'NOT DETECTED':13s} {len(fails)}/{2 * len(profiles)} runs  ({what})"
              + (f"\n      {fails[0]['first_failure'][:120]}" if fails else ""), flush=True)
    s = {"schema": "rv_fft_soc-mutation-v1", "project": "rv_fft_soc", "wall_s": round(time.time() - t0, 1),
         "tools": soclib.tool_versions(), "mutants": len(rows), "detected": sum(r["detected"] for r in rows),
         "rows": rows}
    # a filtered run (--only) must not replace the full roll-up
    (soclib.RESULTS / ("mutation_only.json" if a.only else "mutation.json")).write_text(json.dumps(s, indent=1) + "\n")
    print(f"mutants detected: {s['detected']}/{s['mutants']}")
    return 0 if s["detected"] == s["mutants"] else 1


def pathlib_name(p):
    return p.rsplit("/", 1)[-1]


if __name__ == "__main__":
    sys.exit(main())
