// checker_selftest: proves the SDRAM agent before it is trusted (plan section 4.3).
//
// Part 1, timing checker: ~30 directed cases, each a short command stream fed straight into a
// freshly reset sdram_timing_checker after a legal power-up preamble (100 us wait, PRECHARGE ALL,
// two AUTO REFRESH, LOAD MODE REGISTER CL 3 / BL 2 at tCK 8 ns). A "legal" case must produce no
// violation; an "illegal" case must produce exactly its rule (and nothing else).
// Part 2, monitor: the pin driver plays a command stream on real pins; the monitor's decoded
// commands (kind, edge, bank, row / column, A10) and its expected data-beat edges must match.
// Output: "SELFTEST <case> PASS|FAIL <detail>" lines and "SELFTESTSTATS cases=.. failed=..".
`timescale 1ns/1ps
package checker_selftest_pkg;
    import uvm_pkg::*;
    `include "uvm_macros.svh"
    import sdram_agent_pkg::*;

    class selftest extends uvm_test;
        sdram_timing_checker chk6, chk7;    // -6A and -7E parts
        sdram_monitor mon;
        sdram_pin_driver drv;
        uvm_tlm_analysis_fifo #(sdram_cmd) mon_fifo;
        sdram_cmd stream[$];
        int n_cases, n_failed;
        `uvm_component_utils(selftest)
        function new(string name, uvm_component parent);
            super.new(name, parent);
        endfunction

        function void build_phase(uvm_phase phase);
            sdram_part p7 = sdram_part::type_id::create("p7");
            p7.set_grade("-7E");
            uvm_config_db #(real)::set(this, "*", "tck", 8.0);
            uvm_config_db #(longint unsigned)::set(this, "*", "max_ref_gap", 64'd100);
            chk6 = sdram_timing_checker::type_id::create("chk6", this);
            chk7 = sdram_timing_checker::type_id::create("chk7", this);
            chk7.part = p7;
            mon = sdram_monitor::type_id::create("mon", this);
            drv = sdram_pin_driver::type_id::create("drv", this);
            mon_fifo = new("mon_fifo", this);
            uvm_config_db #(int)::set(this, "mon", "dq_width", 16);
        endfunction

        function void connect_phase(uvm_phase phase);
            mon.ap.connect(mon_fifo.analysis_export);
            chk6.report_errors = 0;
            chk7.report_errors = 0;
        endfunction

        // ---- building command streams
        function void at(longint t, sd_kind_e k, int bank = 0, int a = 0, bit ap = 0);
            sdram_cmd c = sdram_cmd::type_id::create("c");
            c.cycle = t; c.kind = k; c.bank = bank; c.a = a; c.ap = ap;
            if (k == SD_ACT) c.row = a;
            if (k inside {SD_READ, SD_WRITE}) c.col = a;
            stream.push_back(c);
        endfunction

        // power-up preamble; returns the first free cycle. -6A: tRP 3, tRFC 8; -7E: tRP 2, tRFC 9.
        function longint preamble(bit cl2 = 0, bit skip_lmr = 0, longint start = 12500);
            at(start, SD_PREA);
            at(start + 3, SD_REF);
            at(start + 13, SD_REF);
            if (!skip_lmr) at(start + 23, SD_LMR, 0, cl2 ? 'h021 : 'h031);
            return start + 26;
        endfunction

        function void run_case(string name, sdram_timing_checker chk, string expect_rule);
            string got = "";
            int total = 0;
            chk.reset_state();
            foreach (stream[i]) chk.write(stream[i]);
            foreach (chk.counts[k]) begin
                got = {got, " ", k};
                total += chk.counts[k];
            end
            n_cases++;
            if ((expect_rule == "" && total == 0) || (expect_rule != "" && chk.counts.num() == 1 && chk.counts.exists(expect_rule)))
                $display("SELFTEST %-30s PASS expected {%s} got {%s}", name, expect_rule, got);
            else begin
                n_failed++;
                $display("SELFTEST %-30s FAIL expected {%s} got {%s}", name, expect_rule, got);
            end
            stream.delete();
        endfunction

        // a legal and an illegal variant of one rule (case name: the rule, or rule + "/" + variant);
        // b = preamble end; an empty list skips that variant
        function void pair(string name, sdram_timing_checker chk, bit cl2,
                           int lk[$], int lt[$], int lb[$], int la[$], int ik[$], int it[$], int ib[$], int ia[$]);
            longint b;
            string rule = name;
            foreach (name[i]) if (name[i] == "/") begin rule = name.substr(0, i - 1); break; end
            if (lk.size() > 0) begin
                b = preamble(cl2);
                foreach (lk[i]) at(b + lt[i], sd_kind_e'(lk[i]), lb[i], la[i] & 'h1FFF, la[i] >> 13);
                run_case({name, " legal"}, chk, "");
            end
            if (ik.size() > 0) begin
                b = preamble(cl2);
                foreach (ik[i]) at(b + it[i], sd_kind_e'(ik[i]), ib[i], ia[i] & 'h1FFF, ia[i] >> 13);
                run_case({name, " illegal"}, chk, rule);
            end
        endfunction

        task run_phase(uvm_phase phase);
            int AP = 1 << 13;    // la / ia bit 13: auto-precharge flag for READ / WRITE
            phase.raise_objection(this);
            // ---------- part 1: timing rules (kinds: ACT READ WRITE BST PRE PREA REF SELF LMR)
            pair("TRCD", chk6, 0, '{SD_ACT, SD_READ}, '{0, 3}, '{0, 0}, '{5, 0},
                                  '{SD_ACT, SD_READ}, '{0, 2}, '{0, 0}, '{5, 0});
            pair("TRP", chk6, 0, '{SD_ACT, SD_PRE, SD_ACT}, '{0, 6, 9}, '{0, 0, 0}, '{5, 0, 6},
                                 '{SD_ACT, SD_PRE, SD_ACT}, '{0, 6, 8}, '{0, 0, 0}, '{5, 0, 6});
            pair("TRC", chk7, 1, '{SD_ACT, SD_PRE, SD_ACT}, '{0, 5, 8}, '{0, 0, 0}, '{5, 0, 6},
                                 '{SD_ACT, SD_PRE, SD_ACT}, '{0, 5, 7}, '{0, 0, 0}, '{5, 0, 6});
            pair("TRRD", chk6, 0, '{SD_ACT, SD_ACT}, '{0, 2}, '{0, 1}, '{5, 5},
                                  '{SD_ACT, SD_ACT}, '{0, 1}, '{0, 1}, '{5, 5});
            pair("ACT_OPEN", chk6, 0, '{}, '{}, '{}, '{}, '{SD_ACT, SD_ACT}, '{0, 9}, '{0, 0}, '{5, 6});
            pair("COL_CLOSED", chk6, 0, '{}, '{}, '{}, '{}, '{SD_READ}, '{0}, '{1}, '{0});
            pair("TRAS", chk6, 0, '{SD_ACT, SD_PRE}, '{0, 6}, '{0, 0}, '{5, 0},
                                  '{SD_ACT, SD_PRE}, '{0, 5}, '{0, 0}, '{5, 0});
            pair("TRAS/autoprecharge", chk6, 0, '{SD_ACT, SD_READ}, '{0, 4}, '{0, 0}, '{5, AP},
                                          '{SD_ACT, SD_READ}, '{0, 3}, '{0, 0}, '{5, AP});
            pair("TWR", chk6, 0, '{SD_ACT, SD_WRITE, SD_PRE}, '{0, 4, 7}, '{0, 0, 0}, '{5, 0, 0},
                                 '{SD_ACT, SD_WRITE, SD_PRE}, '{0, 4, 6}, '{0, 0, 0}, '{5, 0, 0});
            // a WRITE with auto-precharge at 4 (BL 2, tWR 2): its precharge begins at 7; a PRECHARGE or PRECHARGE ALL
            // reaching the bank before then is the RTL bug #9 that only Micron's model saw (T19)
            pair("AP_PRE", chk6, 0, '{SD_ACT, SD_WRITE, SD_PRE}, '{0, 4, 7}, '{0, 0, 0}, '{5, AP, 0},
                                    '{SD_ACT, SD_WRITE, SD_PRE}, '{0, 4, 6}, '{0, 0, 0}, '{5, AP, 0});
            pair("AP_PRE/precharge_all", chk6, 0, '{SD_ACT, SD_WRITE, SD_PREA}, '{0, 4, 7}, '{0, 0, 0}, '{5, AP, 0},
                                                  '{SD_ACT, SD_WRITE, SD_PREA}, '{0, 4, 6}, '{0, 0, 0}, '{5, AP, 0});
            pair("WR_TRUNC", chk6, 0, '{SD_ACT, SD_WRITE, SD_WRITE}, '{0, 3, 5}, '{0, 0, 0}, '{5, 0, 2},
                                      '{SD_ACT, SD_WRITE, SD_WRITE}, '{0, 3, 4}, '{0, 0, 0}, '{5, 0, 2});
            pair("WR_TRUNC/by_read", chk6, 0, '{SD_ACT, SD_WRITE, SD_READ}, '{0, 3, 5}, '{0, 0, 0}, '{5, 0, 2},
                                              '{SD_ACT, SD_WRITE, SD_READ}, '{0, 3, 4}, '{0, 0, 0}, '{5, 0, 2});
            pair("RD_TRUNC", chk6, 0, '{SD_ACT, SD_READ, SD_READ}, '{0, 3, 5}, '{0, 0, 0}, '{5, 0, 2},
                                      '{SD_ACT, SD_READ, SD_READ}, '{0, 3, 4}, '{0, 0, 0}, '{5, 0, 2});
            pair("RD_TRUNC/by_precharge", chk6, 0, '{SD_ACT, SD_READ, SD_PRE}, '{0, 5, 7}, '{0, 0, 0}, '{5, 0, 0},
                                             '{SD_ACT, SD_READ, SD_PRE}, '{0, 5, 6}, '{0, 0, 0}, '{5, 0, 0});
            pair("TURNAROUND", chk6, 0, '{SD_ACT, SD_READ, SD_WRITE}, '{0, 3, 9}, '{0, 0, 0}, '{5, 0, 4},
                                        '{SD_ACT, SD_READ, SD_WRITE}, '{0, 3, 8}, '{0, 0, 0}, '{5, 0, 4});
            pair("TRFC", chk6, 0, '{SD_REF, SD_ACT}, '{0, 8}, '{0, 0}, '{0, 5},
                                  '{SD_REF, SD_ACT}, '{0, 7}, '{0, 0}, '{0, 5});
            pair("REF_OPEN", chk6, 0, '{SD_ACT, SD_PRE, SD_REF}, '{0, 6, 9}, '{0, 0, 0}, '{5, 0, 0},
                                      '{SD_ACT, SD_REF}, '{0, 10}, '{0, 0}, '{5, 0});
            pair("REF_OPEN/within_tRP", chk6, 0, '{}, '{}, '{}, '{}, '{SD_ACT, SD_PRE, SD_REF}, '{0, 6, 8}, '{0, 0, 0}, '{5, 0, 0});
            pair("TMRD", chk6, 0, '{SD_LMR, SD_ACT}, '{0, 2}, '{0, 0}, '{'h031, 5},
                                  '{SD_LMR, SD_ACT}, '{0, 1}, '{0, 0}, '{'h031, 5});
            pair("LMR_OPEN", chk6, 0, '{}, '{}, '{}, '{}, '{SD_ACT, SD_LMR}, '{0, 10}, '{0, 0}, '{5, 'h031});
            pair("LMR_MODE", chk6, 0, '{}, '{}, '{}, '{}, '{SD_LMR}, '{0}, '{0}, '{'h039});
            pair("LMR_MODE/full_page", chk6, 0, '{}, '{}, '{}, '{}, '{SD_LMR}, '{0}, '{0}, '{'h037});
            pair("LMR_MODE/cl1", chk6, 0, '{}, '{}, '{}, '{}, '{SD_LMR}, '{0}, '{0}, '{'h011});
            pair("CL_TCK", chk6, 0, '{}, '{}, '{}, '{}, '{SD_LMR}, '{0}, '{0}, '{'h021});
            pair("CL_TCK/-7E_cl2", chk7, 1, '{SD_LMR}, '{0}, '{0}, '{'h021}, '{}, '{}, '{}, '{});
            pair("REF_GAP", chk6, 0, '{SD_ACT, SD_PRE, SD_REF, SD_REF}, '{0, 6, 10, 110}, '{0, 0, 0, 0}, '{5, 0, 0, 0},
                                     '{SD_ACT, SD_PRE, SD_REF, SD_REF}, '{0, 6, 10, 111}, '{0, 0, 0, 0}, '{5, 0, 0, 0});
            pair("BST", chk6, 0, '{}, '{}, '{}, '{}, '{SD_BST}, '{0}, '{0}, '{0});
            pair("SELF", chk6, 0, '{}, '{}, '{}, '{}, '{SD_SELF}, '{0}, '{0}, '{0});
            pair("TRAS_MAX", chk6, 0, '{SD_ACT, SD_PRE}, '{0, 15000}, '{0, 0}, '{5, 0},
                                      '{SD_ACT, SD_PRE}, '{0, 15001}, '{0, 0}, '{5, 0});
            // CMD_X and DQ_X: items carrying x_seen
            begin
                longint b = preamble();
                at(b, SD_ACT, 0, 5);
                stream[$].x_seen = 1;
                run_case("CMD_X illegal", chk6, "CMD_X");
                b = preamble();
                at(b, SD_ACT, 0, 5); at(b + 3, SD_WRITE, 0, 0); at(b + 3, SD_WDATA);
                stream[$].x_seen = 1;
                run_case("DQ_X illegal", chk6, "DQ_X");
            end
            // DQ_X on reads: X from a never-written cell is legal (an unknown cell), X on a written lane is not
            begin
                longint b = preamble();
                at(b, SD_ACT, 0, 5); at(b + 3, SD_READ, 0, 8); at(b + 3 + 3, SD_RDATA, 0, 8);
                stream[$].x_seen = 1; stream[$].x_lanes = 4'b0011;
                run_case("DQ_X/read_unwritten legal", chk6, "");
                b = preamble();
                at(b, SD_ACT, 0, 5); at(b + 3, SD_WRITE, 0, 8); at(b + 3, SD_WDATA, 0, 8);
                at(b + 6, SD_READ, 0, 8); at(b + 6 + 3, SD_RDATA, 0, 8);
                stream[$].x_seen = 1; stream[$].x_lanes = 4'b0001;
                run_case("DQ_X/read_written illegal", chk6, "DQ_X");
            end
            // INIT_WAIT: a command before 100 us; INIT_SEQ: ACTIVE without LMR
            at(100, SD_PREA);
            run_case("INIT_WAIT illegal", chk6, "INIT_WAIT");
            begin
                longint b = preamble(0, 1);
                at(b, SD_ACT, 0, 5);
                run_case("INIT_SEQ illegal", chk6, "INIT_SEQ");
            end
            // REF_OPEN at power-up: the banks' state is unknown, so PRECHARGE ALL starts tRP for all of them
            // (the preamble's REF at +3 is the legal case; T16 in docs/bug_postmortem.md)
            at(12500, SD_PREA); at(12501, SD_REF);
            run_case("REF_OPEN/power_up illegal", chk6, "REF_OPEN");
            // ---------- part 2: the monitor decodes real pins
            monitor_selftest();
            $display("SELFTESTSTATS cases=%0d failed=%0d", n_cases, n_failed);
            phase.drop_objection(this);
        endtask

        task monitor_selftest();
            sdram_pin_cmd q[$];
            sdram_cmd got[$];
            sd_kind_e exp_kind[$];
            longint exp_cyc[$];
            string diffs = "";
            sdram_cmd c;
            longint base;
            drv.idle();
            repeat (3) @(posedge drv.vif.clk);
            base = drv.vif.cycle + 4;
            // LMR CL3 BL2, ACT, READ, WRITE with AP, PRECHARGE ALL, REF
            add(q, base, SD_LMR, 0, 'h031);
            add(q, base + 3, SD_ACT, 2, 'h123);
            add(q, base + 6, SD_READ, 2, 'h010);
            add(q, base + 12, SD_WRITE, 2, 'h412);    // A10 set: auto-precharge
            add(q, base + 20, SD_ACT, 1, 'h7);
            add(q, base + 26, SD_PREA, 0, 0);
            add(q, base + 30, SD_REF, 0, 0);
            drv.play(q);
            repeat (10) @(posedge drv.vif.clk);
            while (mon_fifo.try_get(c)) got.push_back(c);
            // expected: LMR, ACT, READ, WRITE, WDATA x2 (edges +12, +13), RDATA x2 (+9, +10), ACT, PREA, REF
            exp_kind = '{SD_LMR, SD_ACT, SD_READ, SD_RDATA, SD_RDATA, SD_WRITE, SD_WDATA, SD_WDATA, SD_ACT, SD_PREA, SD_REF};
            exp_cyc = '{base, base + 3, base + 6, base + 9, base + 10, base + 12, base + 12, base + 13, base + 20, base + 26, base + 30};
            n_cases++;
            if (got.size() != exp_kind.size()) diffs = $sformatf("%0d items, expected %0d", got.size(), exp_kind.size());
            else
                foreach (got[i])
                    if (got[i].kind != exp_kind[i] || got[i].cycle != exp_cyc[i])
                        diffs = {diffs, $sformatf(" [%0d] %s@%0d exp %s@%0d", i, got[i].kind.name(), got[i].cycle - base,
                                                  exp_kind[i].name(), exp_cyc[i] - base)};
            if (diffs == "" && !(got[1].bank == 2 && got[1].row == 'h123 && got[2].col == 'h010 && !got[2].ap &&
                                 got[5].col == 'h012 && got[5].ap && got[3].col == 'h010 && got[4].col == 'h011 &&
                                 got[6].col == 'h012 && got[7].col == 'h013))
                diffs = "decoded fields wrong";
            if (diffs == "") $display("SELFTEST %-22s PASS 11 items decoded at the right edges", "monitor_decode");
            else begin
                n_failed++;
                $display("SELFTEST %-22s FAIL%s", "monitor_decode", diffs);
                foreach (got[i]) $display("  got %s", got[i].convert2string());
            end
        endtask

        function void add(ref sdram_pin_cmd q[$], input longint t, input sd_kind_e k, input int bank, input int a);
            sdram_pin_cmd p = sdram_pin_cmd::type_id::create("p");
            p.cycle = t; p.kind = k; p.bank = bank; p.a = a;
            q.push_back(p);
        endfunction
    endclass
endpackage

module tb_checker_selftest;
    import uvm_pkg::*;
    import checker_selftest_pkg::*;
    logic clk = 0;
    always #4 clk = ~clk;
    sdram_if pins (clk);
    initial begin
        uvm_config_db #(virtual sdram_if)::set(null, "uvm_test_top.*", "vif", pins);
        run_test("selftest");
    end
endmodule
