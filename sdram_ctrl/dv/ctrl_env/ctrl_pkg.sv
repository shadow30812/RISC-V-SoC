// ctrl_pkg: the sdram_ctrl block-level environment and tests (docs/uvm_architecture.md).
//
// Environment: AXI4 master agent + contract scoreboard; AXI4-Lite agent driving the RAL model (frontdoor,
// with a predictor on the AXI4-Lite monitor); SDRAM pin monitor + the independent timing checker.
// Tests (+UVM_TESTNAME):
//   ctrl_smoke_test  directed: single words, 16- and 256-beat bursts, partial strobes, an address walk
//                    over every address bit of the device, a few illegal bursts; reports the idle
//                    row-hit read latency
//   ctrl_rand_test   fills two 64 KB windows, then the VIP's mixed traffic at once: random bursts,
//                    DMA-like streams, CPU-like words (half near a hot address), illegal bursts; +scale
//                    multiplies the counts
//   ctrl_scen_test   +scen=thrash|banks|raw|sparse|outstanding|storm|policy|reload|drain|errors (plan 4.5),
//                    starve (the age cap bounds a victim's wait), soak_words / soak_streams (scale target)
//   ctrl_csr_test    UVM register sequences: hw_reset, bit_bash, access (+csr=...), then traffic
// Plusargs common to all tests: +seed=<n> +scale=<n> +sched=<0|1> +page=<0|1|2> +map=<0|1|2>
//   +bl=<1|2|4|8> +cl=<2|3> (MODE + RELOAD_MODE) +grade=<-6A|-7E|-75> (timing checker part; -7E also
//   loads the -7E timing into TIMING0/1, which CL 2 at 8 ns needs)
// Every test ends by checking that each byte the scoreboard knows is in the device model where the
// programmed address map puts it (MEMSTATS), then snapshotting the 16 performance counters, printing
// them (CTRSTATS) and comparing them with the predictor (PREDSTATS).
`timescale 1ns/1ps
package ctrl_pkg;
    import uvm_pkg::*;
    `include "uvm_macros.svh"
    import vip_common_pkg::*;
    import axi4_pkg::*;
    import axi_sb_pkg::*;
    import axil_pkg::*;
    import sdram_agent_pkg::*;
    import sdram_ctrl_ral_pkg::*;

    // Snapshot / clear pulses as the counters see them (pin-clock edge numbers), recorded by a probe in
    // tb_sdram_ctrl; and the constant difference between the pin and the AXI cycle counters.
    longint unsigned snap_pins[$];
    longint unsigned clear_pins[$];
    longint pin_minus_bus;

    // Back door into the device model's storage (plan 4.4), implemented in tb_sdram_ctrl: the half-word
    // a device holds at {bank, row, column}. Returns 0 if that location was never written.
    virtual class dev_backdoor;
        pure virtual function bit peek(int dev, bit [23:0] key, output bit [15:0] v);
    endclass
    dev_backdoor dev_bd;

    // Where the programmed address map puts a byte (docs/design.md 6; the RTL's addr_map is not used):
    // device, {bank, row, column} key and byte lane within the device's half-word.
    function automatic void place(int dq_width, int map, bit [31:0] off, output int dev, output bit [23:0] key,
                                  output int lane);
        bit [23:0] b;
        bit [1:0] bank;
        bit [12:0] row;
        b = (dq_width == 16) ? 24'(off >> 1) : 24'(off >> 2);
        case (map)
            1: begin bank = b[23:22]; row = b[21:9]; end
            2: begin bank = b[10:9] ^ b[12:11]; row = b[23:11]; end
            default: begin bank = b[10:9]; row = b[23:11]; end
        endcase
        key = {bank, row, b[8:0]};
        if (dq_width == 16) begin dev = 0; lane = off[0]; end
        else begin dev = off[1]; lane = off[0]; end
    endfunction

    `uvm_analysis_imp_decl(_pcmd)
    `uvm_analysis_imp_decl(_paxi)

    // ------------------------------------------------------------------ performance-counter predictor
    // Recomputes the 16 counters (rdl/sdram_ctrl.rdl) from the SDRAM pins and the AXI port only, and
    // compares them with the values read through the RAL after the final snapshot (interface.md 5).
    //   exact:    READS, WRITES (AXI completions), ACTS, PRES (PRECHARGE, PRECHARGE ALL, auto-precharge),
    //             REFS, DATA_CYC (beats on DQ), TURNS (direction changes between column commands),
    //             RLAT_SUM / RLAT_MAX (AR handshake to first R beat); commands of the initialisation and
    //             mode-reload sequences (everything up to the first LOAD MODE REGISTER, and a PRECHARGE ALL
    //             followed directly by LOAD MODE REGISTER) are not counted, as the definitions say.
    //   identity: ROW_HITS + ROW_EMPTY + ROW_CONFL = column commands. The split itself is a property of
    //             each request (its first command), which the pins alone do not show; bounds below.
    //   bounds:   EMPTY <= ACTS; CONFL <= PRES; REF_MAXOWED <= REF_POSTPONE + 1; AGE_ESC <= commands;
    //             RAW_HOLDS <= EN_CYC; EN_CYC within 8 cycles of (snapshot - end of initialisation).
    // Timing: a counter event is added at a clock edge; SNAPSHOT at edge S copies events added at edges
    // < S, CLEAR at edge C drops events added at edges <= C. A command seen on the pins at edge P was
    // issued (counted) at P - 3 (stage 1, stage 2, PHY register); a write beat on DQ at P was counted at
    // P - 1 (launch), a read beat at P + 1 (capture register).
    // What the predictor keeps of each command and each completed AXI transaction: only the fields the
    // counters need. Keeping the objects themselves (with every beat's data) cost about 4 KB per command
    // and 9 KB per beat, and grew a long random run to 2 GB (2026-10-30); these records are 16-32 bytes.
    typedef struct packed {
        longint unsigned cycle;
        sd_kind_e        kind;
        bit              ap;
        bit [6:0]        mode;          // A[6:0] of a LOAD MODE REGISTER: burst length and CAS latency
    } pred_cmd_t;
    typedef struct packed {
        longint unsigned t_req, t_first, t_last;
        bit              is_read;
    } pred_axi_t;

    class ctrl_perf_pred extends uvm_component;
        uvm_analysis_imp_pcmd #(sdram_cmd, ctrl_perf_pred) cmd_imp;
        uvm_analysis_imp_paxi #(axi4_item, ctrl_perf_pred) axi_imp;
        pred_cmd_t cmds[$];
        pred_axi_t done[$];
        int unsigned n_exact, n_mismatch, n_bound_fail;

        `uvm_component_utils(ctrl_perf_pred)
        function new(string name, uvm_component parent);
            super.new(name, parent);
            cmd_imp = new("cmd_imp", this);
            axi_imp = new("axi_imp", this);
        endfunction

        function void write_pcmd(sdram_cmd c);
            if (c.kind inside {SD_ACT, SD_READ, SD_WRITE, SD_PRE, SD_PREA, SD_REF, SD_LMR, SD_BST, SD_SELF})
                cmds.push_back('{cycle: c.cycle, kind: c.kind, ap: c.ap, mode: c.a[6:0]});
        endfunction

        function void write_paxi(axi4_item t);
            done.push_back('{t_req: t.t_req, t_first: t.t_first, t_last: t.t_last, is_read: t.dir == AXI_READ});
        endfunction

        function void cmp(string name, longint unsigned exp, longint unsigned got);
            n_exact++;
            if (exp != got) begin
                n_mismatch++;
                `uvm_error("PRED", $sformatf("counter %s: hardware %0d, predicted from pins / AXI %0d", name, got, exp))
            end
        endfunction

        function void bound(string what, bit ok);
            if (!ok) begin
                n_bound_fail++;
                `uvm_error("PRED", {"counter bound violated: ", what})
            end
        endfunction

        // got: counter values read after the final snapshot; postpone: POLICY.REF_POSTPONE
        function void compare_counters(longint unsigned got[string], int postpone);   // not check(): uvm_component has one
            longint unsigned s, lo, init_end = 0;
            longint unsigned acts, pres, refs, cols, data, turns, rlat_sum, rlat_max, reads, writes;
            int bl = 1, cl = 3, last_dir = -1, lim;
            bit init_seen = 0;
            if (snap_pins.size() == 0) begin `uvm_error("PRED", "no snapshot recorded") return; end
            s = snap_pins[$];
            lo = 0;
            foreach (clear_pins[i]) if (clear_pins[i] < s) lo = clear_pins[i] + 1;   // first edge that counts
            acts = 0; pres = 0; refs = 0; cols = 0; data = 0; turns = 0; rlat_sum = 0; rlat_max = 0; reads = 0;
            writes = 0;
            foreach (cmds[i]) begin
                pred_cmd_t c = cmds[i];
                longint unsigned e = c.cycle - 3;             // edge the command was counted at
                bit in_win = (e >= lo && e < s);
                bit excluded = !init_seen;
                if (c.kind == SD_LMR) begin
                    bl = 1 << c.mode[2:0]; cl = c.mode[6:4];
                    if (!init_seen) init_end = c.cycle;
                    init_seen = 1;
                    excluded = 1;
                end
                if (c.kind == SD_PREA && i + 1 < cmds.size() && cmds[i + 1].kind == SD_LMR) excluded = 1;  // reload
                if (excluded) continue;
                case (c.kind)
                    SD_ACT: if (in_win) acts++;
                    SD_PRE, SD_PREA: if (in_win) pres++;
                    SD_REF: if (in_win) refs++;
                    SD_READ, SD_WRITE: begin
                        int dir = (c.kind == SD_WRITE);
                        if (in_win) begin
                            cols++;
                            if (c.ap) pres++;
                            if (last_dir >= 0 && last_dir != dir) turns++;
                        end
                        last_dir = dir;
                        for (int k = 0; k < bl; k++) begin
                            longint unsigned be = (c.kind == SD_WRITE) ? c.cycle + k - 1 : c.cycle + cl + k + 1;
                            if (be >= lo && be < s) data++;
                        end
                    end
                    default: ;
                endcase
            end
            foreach (done[i]) begin
                pred_axi_t t = done[i];
                longint unsigned e = longint'(t.t_last) + pin_minus_bus;   // completion edge, pin cycles
                if (!(e >= lo && e < s)) continue;
                if (t.is_read) begin
                    longint unsigned l = t.t_first - t.t_req;
                    reads++;
                    rlat_sum += l;
                    if (l > rlat_max) rlat_max = l;
                end else writes++;
            end
            $display("PREDVALS READS=%0d WRITES=%0d ACTS=%0d PRES=%0d REFS=%0d DATA_CYC=%0d TURNS=%0d RLAT_SUM=%0d RLAT_MAX=%0d COLS=%0d",
                     reads, writes, acts, pres, refs, data, turns, rlat_sum, rlat_max, cols);
            cmp("READS", reads, got["READS"]);
            cmp("WRITES", writes, got["WRITES"]);
            cmp("ACTS", acts, got["ACTS"]);
            cmp("PRES", pres, got["PRES"]);
            cmp("REFS", refs, got["REFS"]);
            cmp("DATA_CYC", data, got["DATA_CYC"]);
            cmp("TURNS", turns, got["TURNS"]);
            cmp("RLAT_SUM", rlat_sum, got["RLAT_SUM"]);
            cmp("RLAT_MAX", rlat_max, got["RLAT_MAX"]);
            cmp("ROW_HITS+ROW_EMPTY+ROW_CONFL", cols, got["ROW_HITS"] + got["ROW_EMPTY"] + got["ROW_CONFL"]);
            lim = (postpone == 15) ? 14 : postpone;
            // each ACTIVE classifies at most one request "empty", each PRECHARGE at most one "conflict"; the
            // sum is not bounded by ACTS: under FR-FCFS a request can be classified "conflict" by its PRE and
            // then hit the row another request's ACTIVE opened
            bound("ROW_EMPTY <= ACTS", got["ROW_EMPTY"] <= acts);
            bound("ROW_CONFL <= PRES", got["ROW_CONFL"] <= pres);
            bound($sformatf("REF_MAXOWED %0d <= REF_POSTPONE + 1 = %0d", got["REF_MAXOWED"], lim + 1),
                  got["REF_MAXOWED"] <= lim + 1);
            bound("AGE_ESC <= commands", got["AGE_ESC"] <= acts + pres + cols);
            bound("RAW_HOLDS <= EN_CYC", got["RAW_HOLDS"] <= got["EN_CYC"]);
            if (lo == 0) begin
                longint en = longint'(s) - longint'(init_end);
                bound($sformatf("EN_CYC %0d within 8 of snapshot - init end = %0d", got["EN_CYC"], en),
                      got["EN_CYC"] <= en + 8 && got["EN_CYC"] + 8 >= en);
            end
            $display("PREDSTATS exact=%0d mismatches=%0d bound_failures=%0d snapshot=%0d cleared_at=%0d snapshots=%0d clears=%0d",
                     n_exact, n_mismatch, n_bound_fail, s, lo, snap_pins.size(), clear_pins.size());
        endfunction
    endclass

    `uvm_analysis_imp_decl(_caxi)
    `uvm_analysis_imp_decl(_creg)

    // ------------------------------------------------------------------ functional coverage (plan 4.5)
    // Named bins (cov_bins.svh: merged over a regression by scripts/coverage_report.py), one group per
    // plan row, each prefixed with the build width so x16 and x32 must each close:
    //   split    AXI bursts against the column-burst and row geometry of the moment (from AXI requests)
    //   bank     per bank: first command of a request found the row hit / empty / conflict x read / write;
    //            all four banks open at once (white-box probe)
    //   sched    age-cap escalation, RAW hold, write drain entered / left, each queue full, a column
    //            command issued for an entry that is not the oldest (reorder)                  (probe)
    //   refresh  REF with nothing queued / reads queued / writes queued; credits owed at the REF
    //            (postponement depth 0 .. 8); a forced episode                                (probe)
    //   turn     read->write and write->read between consecutive column commands, same / other bank
    //   config   every SCHED x PAGE x MAP x BL in use at a column command (72), CL 2 and 3
    //   regs     every register read and written (writes to VERSION / CAPABILITY must be ignored; AXI4-Lite
    //            monitor); each STATUS error flag seen set
    // The covergroup samples the config cross from the same values; its hit count must equal the bins'.
    class ctrl_cov extends uvm_component;
        virtual ctrl_probe_if vif;
        uvm_analysis_imp_caxi #(axi4_item, ctrl_cov) axi_imp;
        uvm_analysis_imp_creg #(axil_item, ctrl_cov) reg_imp;
        cov_bins split, bank, sch, refr, turn, cfg, regs_b;
        int dq_width = 16;
        int s_c, p_c, m_c, b_c;
        int cg_cov, cg_tot;
        static const string DIR[2] = '{"rd", "wr"};
        static const string KIND[3] = '{"hit", "empty", "conflict"};
        static const string RNAME[10] = '{"CONTROL", "STATUS", "VERSION", "CAPABILITY", "MODE", "TIMING0", "TIMING1",
                                          "TIMING2", "POLICY", "ADDR_MAP"};
        static const int BLV[4] = '{1, 2, 4, 8};

        covergroup cg_cfg;
            cp_s : coverpoint s_c { bins b[] = {[0:1]}; }
            cp_p : coverpoint p_c { bins b[] = {[0:2]}; }
            cp_m : coverpoint m_c { bins b[] = {[0:2]}; }
            cp_b : coverpoint b_c { bins b[] = {[0:3]}; }
            x_cfg : cross cp_s, cp_p, cp_m, cp_b;
        endgroup

        `uvm_component_utils(ctrl_cov)
        function new(string name, uvm_component parent);
            super.new(name, parent);
            axi_imp = new("axi_imp", this);
            reg_imp = new("reg_imp", this);
            cg_cfg = new();
        endfunction

        function void build_phase(uvm_phase phase);
            string w;
            if (!uvm_config_db #(virtual ctrl_probe_if)::get(this, "", "vif", vif)) `uvm_fatal("NOVIF", "probe vif")
            void'(uvm_config_db #(int)::get(this, "", "dq_width", dq_width));
            w = $sformatf("x%0d:", dq_width);
            split = new({w, "split"}); bank = new({w, "bank"}); sch = new({w, "sched"}); refr = new({w, "refresh"});
            turn = new({w, "turn"}); cfg = new({w, "config"}); regs_b = new({w, "regs"});
            foreach (DIR[d]) begin
                split.define({"cross_row_", DIR[d]});
                if (dq_width == 32)        // 256 beats x 4 bytes = 1 KB; an x32 row is 2 KB
                    split.exclude({"whole_row_", DIR[d]}, "an AXI burst (at most 1 KB) cannot cover a 2 KB x32 row");
                else split.define({"whole_row_", DIR[d]});
                split.define({"start_mid_cb_", DIR[d]}); split.define({"end_mid_cb_", DIR[d]});
                split.define({"inside_one_cb_", DIR[d]});
            end
            for (int b = 0; b < 4; b++) foreach (KIND[k]) foreach (DIR[d]) bank.define($sformatf("b%0d_%s_%s", b, KIND[k], DIR[d]));
            bank.define("all_banks_open");
            sch.define("age_escalation");
            sch.define("raw_hold"); sch.define("drain_enter"); sch.define("drain_exit");
            sch.define("rq_full"); sch.define("wq_full"); sch.define("reorder");
            refr.define("ref_nothing_queued"); refr.define("ref_reads_queued"); refr.define("ref_writes_queued");
            for (int i = 0; i <= 8; i++) refr.define($sformatf("postponed_%0d", i));
            refr.define("forced");
            turn.define("rd_wr_same_bank"); turn.define("rd_wr_other_bank");
            turn.define("wr_rd_same_bank"); turn.define("wr_rd_other_bank");
            for (int sc = 0; sc < 2; sc++) for (int pg = 0; pg < 3; pg++) for (int m = 0; m < 3; m++)
                foreach (BLV[b]) cfg.define($sformatf("s%0d_p%0d_m%0d_bl%0d", sc, pg, m, BLV[b]));
            cfg.define("cl_2"); cfg.define("cl_3");
            // every register written (a write to VERSION or CAPABILITY must be ignored) and read
            foreach (RNAME[i]) begin
                regs_b.define({"rd_", RNAME[i]});
                regs_b.define({"wr_", RNAME[i]});
            end
            regs_b.define("rd_COUNTERS");
            regs_b.define("err_slverr"); regs_b.define("err_burst"); regs_b.define("err_range"); regs_b.define("err_locked");
        endfunction

        // splitting, against the geometry in force when the request is accepted
        function void write_caxi(axi4_item t);
            int unsigned unit = dq_width / 8;
            int unsigned cb = BLV[vif.bl_code] * unit;              // column-burst bytes
            int unsigned row = 512 * unit;                          // row bytes
            bit [31:0] a0 = t.addr, a1 = t.addr + 4 * t.beats() - 1;
            string d = DIR[t.dir == AXI_WRITE];
            if (t.burst != AXI_INCR || t.size != 3'd2) return;
            if (a0 / row != a1 / row) split.hit({"cross_row_", d});
            if (a0 % row == 0 && a1 - a0 + 1 >= row) split.hit({"whole_row_", d});
            if (a0 % cb != 0) split.hit({"start_mid_cb_", d});
            if ((a1 + 1) % cb != 0) split.hit({"end_mid_cb_", d});
            if (a0 / cb == a1 / cb) split.hit({"inside_one_cb_", d});
        endfunction

        function void write_creg(axil_item t);
            int a = int'(t.addr[7:0]);
            string n;
            if (a >= 'h40 && a < 'h80) n = "COUNTERS";
            else if (a <= 'h24 && a % 4 == 0) n = RNAME[a / 4];
            else return;
            if (t.write && n != "COUNTERS") regs_b.hit({"wr_", n});
            if (!t.write) begin
                regs_b.hit({"rd_", n});
                if (n == "STATUS") begin
                    if (t.data[8]) regs_b.hit("err_slverr");
                    if (t.data[9]) regs_b.hit("err_burst");
                    if (t.data[10]) regs_b.hit("err_range");
                    if (t.data[11]) regs_b.hit("err_locked");
                end
            end
        endfunction

        task run_phase(uvm_phase phase);
            bit last_drain = 0, last_forcing = 0, have_last = 0;
            bit last_wr;
            logic [1:0] last_bank;
            forever begin
                @(posedge vif.clk);
                if (vif.fire_col) begin
                    s_c = vif.sched_frfcfs; p_c = (vif.page == 3) ? 0 : vif.page; m_c = (vif.amap == 3) ? 0 : vif.amap;
                    b_c = vif.bl_code;
                    cg_cfg.sample();
                    cfg.hit($sformatf("s%0d_p%0d_m%0d_bl%0d", s_c, p_c, m_c, BLV[b_c]));
                    cfg.hit((vif.cl == 2) ? "cl_2" : "cl_3");
                    if (have_last && last_wr != vif.col_wr) begin
                        string k;
                        if (last_wr) k = "wr_rd_"; else k = "rd_wr_";
                        if (last_bank == vif.col_bank) k = {k, "same_bank"}; else k = {k, "other_bank"};
                        turn.hit(k);
                    end
                    have_last = 1; last_wr = vif.col_wr; last_bank = vif.col_bank;
                    if (vif.reorder) sch.hit("reorder");
                end
                if (vif.ev_hit || vif.ev_empty || vif.ev_conflict) begin
                    string k;
                    if (vif.ev_hit) k = "hit"; else if (vif.ev_empty) k = "empty"; else k = "conflict";
                    bank.hit($sformatf("b%0d_%s_%s", vif.col_bank, k, DIR[vif.col_wr]));
                end
                if (vif.bank_open == 4'hF) bank.hit("all_banks_open");
                if (vif.ev_age) sch.hit("age_escalation");
                if (vif.ev_raw) sch.hit("raw_hold");
                if (vif.drain && !last_drain) sch.hit("drain_enter");
                if (!vif.drain && last_drain) sch.hit("drain_exit");
                if (vif.rq_full) sch.hit("rq_full");
                if (vif.wq_full) sch.hit("wq_full");
                if (vif.ref_issue) begin
                    if (vif.rq_n == 0 && vif.wq_n == 0) refr.hit("ref_nothing_queued");
                    if (vif.rq_n != 0) refr.hit("ref_reads_queued");
                    if (vif.wq_n != 0) refr.hit("ref_writes_queued");
                    if (vif.ref_owed >= 1 && vif.ref_owed <= 9) refr.hit($sformatf("postponed_%0d", vif.ref_owed - 1));
                end
                if (vif.ref_forcing && !last_forcing) refr.hit("forced");
                last_drain = vif.drain; last_forcing = vif.ref_forcing;
            end
        endtask

        function void report_phase(uvm_phase phase);
            int n = 0;
            for (int sc = 0; sc < 2; sc++) for (int pg = 0; pg < 3; pg++) for (int m = 0; m < 3; m++)
                foreach (BLV[b]) if (cfg.count[$sformatf("s%0d_p%0d_m%0d_bl%0d", sc, pg, m, BLV[b])] > 0) n++;
            void'(cg_cfg.x_cfg.get_coverage(cg_cov, cg_tot));   // one ctrl_cov per run: type = instance
            if (cg_cov != n)
                `uvm_error("COV_XCHK", $sformatf("config cross: covergroup %0d of %0d bins, bin model %0d", cg_cov, cg_tot, n))
            split.dump(); bank.dump(); sch.dump(); refr.dump(); turn.dump(); cfg.dump(); regs_b.dump();
        endfunction
    endclass

    class ctrl_env extends uvm_env;
        axi4_agent agt;
        axi_mem_sb sb;
        axi4_cfg cfg;
        axil_agent lagt;
        sdram_ctrl_regs regs;
        axil_reg_adapter adapter;
        uvm_reg_predictor #(axil_item) pred;
        sdram_monitor smon;
        sdram_timing_checker tchk;
        ctrl_perf_pred pred_ctr;
        ctrl_cov cov;
        bit [31:0] base;
        bit [31:0] size;

        `uvm_component_utils(ctrl_env)
        function new(string name, uvm_component parent);
            super.new(name, parent);
        endfunction

        function void build_phase(uvm_phase phase);
            sdram_part part;
            string grade;
            if (!uvm_config_db #(axi4_cfg)::get(this, "", "cfg", cfg)) `uvm_fatal("NOCFG", "env cfg")
            uvm_config_db #(axi4_cfg)::set(this, "agt", "cfg", cfg);
            agt = axi4_agent::type_id::create("agt", this);
            sb = axi_mem_sb::type_id::create("sb", this);
            sb.base = base;
            sb.size = size;
            sb.order_mode = "accept";        // interface.md 3.1: R in AR acceptance order across IDs
            sb.unknown_is_zero = 0;          // an SDRAM powers up with arbitrary contents
            uvm_config_db #(longint unsigned)::set(this, "lagt.drv", "seed", cfg.seed);
            lagt = axil_agent::type_id::create("lagt", this);
            regs = new("regs");                 // PeakRDL blocks are not factory-registered
            regs.build();
            add_hdl_paths();
            regs.lock_model();
            build_resets();
            adapter = axil_reg_adapter::type_id::create("adapter");
            pred = uvm_reg_predictor #(axil_item)::type_id::create("pred", this);
            part = sdram_part::type_id::create("part");
            if (!$value$plusargs("grade=%s", grade)) grade = "-6A";
            part.set_grade(grade);
            uvm_config_db #(sdram_part)::set(this, "tchk", "part", part);
            smon = sdram_monitor::type_id::create("smon", this);
            tchk = sdram_timing_checker::type_id::create("tchk", this);
            pred_ctr = ctrl_perf_pred::type_id::create("pred_ctr", this);
            cov = ctrl_cov::type_id::create("cov", this);
        endfunction

        // Back-door keys: every register's hdl path is its RDL name (counters CTR0 .. CTR15); the bound
        // dv/tb/sdram_csr_bd.sv switches on the last path component.
        function void add_hdl_paths();
            uvm_reg rl[$];
            regs.add_hdl_path("csr");
            regs.COUNTERS.add_hdl_path("ctr");
            regs.get_registers(rl, UVM_NO_HIER);
            foreach (rl[i]) rl[i].add_hdl_path_slice(rl[i].get_name(), 0, 32);
            rl.delete();
            regs.COUNTERS.get_registers(rl);
            foreach (rl[i]) rl[i].add_hdl_path_slice($sformatf("CTR%0d", i), 0, 32);
        endfunction

        // The RDL's reset values describe the x16 build; x32 resets SCHED to FR-FCFS, MAP to
        // row-bank-column and reports 32 / 8 / 8 in CAPABILITY (design.md 8).
        function void build_resets();
            int dqw = 16;
            void'(uvm_config_db #(int)::get(this, "", "dq_width", dqw));
            if (dqw == 32) begin
                regs.CONTROL.SCHED.set_reset(1);
                regs.ADDR_MAP.MAP.set_reset(0);
                regs.CAPABILITY.DQ_WIDTH.set_reset(32);
                regs.CAPABILITY.RQ_LOG2.set_reset(3);
                regs.CAPABILITY.WQ_LOG2.set_reset(3);
                regs.reset();
            end
        endfunction

        function void connect_phase(uvm_phase phase);
            sdram_bd_access bd;
            uvm_reg rl[$];
            if (uvm_config_db #(sdram_bd_access)::get(null, "", "csr_bd", bd)) begin
                regs.get_registers(rl);
                foreach (rl[i]) begin
                    sdram_bd_reg r;
                    if ($cast(r, rl[i])) r.bd = bd;
                end
            end else `uvm_warning("NOBD", "no CSR back door bound (dv/tb/sdram_csr_bd.sv): back-door accesses fail")
            agt.mon.ap_req.connect(sb.req_imp);
            agt.mon.ap_done.connect(sb.done_imp);
            regs.default_map.set_sequencer(lagt.sqr, adapter);
            regs.default_map.set_auto_predict(0);
            pred.map = regs.default_map;
            pred.adapter = adapter;
            lagt.mon.ap.connect(pred.bus_in);
            smon.ap.connect(tchk.analysis_export);
            smon.ap.connect(pred_ctr.cmd_imp);
            agt.mon.ap_done.connect(pred_ctr.axi_imp);
            agt.mon.ap_req.connect(cov.axi_imp);
            lagt.mon.ap.connect(cov.reg_imp);
        endfunction
    endclass

    // ------------------------------------------------------------------ directed sequences
    // Address walk: one word at BASE and at BASE + 2**k for every address bit k of the device, each with
    // its own value, then all read back. Two addresses that the address map aliases onto one location
    // would return the later value for the earlier one.
    class ctrl_walk_seq extends axi4_base_seq;
        int unsigned dev_log2 = 25;
        `uvm_object_utils(ctrl_walk_seq)
        function new(string name = "ctrl_walk_seq");
            super.new(name);
        endfunction
        task body();
            bit [31:0] addrs[$];
            init_rng();
            wait_each = 1;
            addrs.push_back(base);
            for (int k = 2; k < dev_log2; k++) addrs.push_back(base + (32'd1 << k));
            for (int k = 2; k < dev_log2; k++) addrs.push_back(base + (32'd1 << dev_log2) - (32'd1 << k));
            foreach (addrs[i]) begin
                axi4_item t = make(AXI_WRITE, 1, addrs[i]);
                t.strb[0] = 4'hF;
                t.src = "walk";
                send(t);
            end
            foreach (addrs[i]) begin
                axi4_item t = make(AXI_READ, 1, addrs[i]);
                t.src = "walk";
                send(t);
            end
        endtask
    endclass

    // Directed bursts: write then read back, one at a time, at the given offsets and lengths.
    class ctrl_burst_seq extends axi4_base_seq;
        `uvm_object_utils(ctrl_burst_seq)
        longint unsigned lat[$];         // AR handshake to first R beat of each read, cycles
        function new(string name = "ctrl_burst_seq");
            super.new(name);
        endfunction
        task wr_rd(bit [31:0] off, int unsigned beats, bit partial = 0);
            axi4_item w = make(AXI_WRITE, beats, base + off);
            axi4_item r;
            foreach (w.strb[i]) w.strb[i] = partial ? 4'(rng.range(0, 15)) : 4'hF;
            w.src = "burst";
            send(w);
            r = make(AXI_READ, beats, base + off);
            r.src = "burst";
            send(r);
            lat.push_back(r.t_first - r.t_req);
        endtask
        task body();
            init_rng();
            wait_each = 1;
            wr_rd('h0000, 1);
            wr_rd('h0004, 1);
            wr_rd('h0100, 16);
            wr_rd('h1000, 256);
            wr_rd('h2000, 4);
            wr_rd('h2000, 4, 1);               // partial strobes over the words just written
            wr_rd('h2104, 3);                  // odd start and length (x16: half-word blocks; x32: word)
            for (int i = 0; i < 8; i++) wr_rd(32'h3000 + 32'(i) * 32'h400, rng.range(1, 32));
        endtask
    endclass

    // Fill [base, base + span) with 256-beat bursts and every strobe set, so later reads of the window
    // check every byte (an SDRAM powers up with unknown contents the scoreboard cannot check).
    class ctrl_fill_seq extends axi4_base_seq;
        `uvm_object_utils(ctrl_fill_seq)
        function new(string name = "ctrl_fill_seq");
            super.new(name);
        endfunction
        task body();
            axi4_item last;
            init_rng();
            for (bit [31:0] a = base; a < base + span; a += 1024) begin
                axi4_item t = make(AXI_WRITE, 256, a);
                foreach (t.strb[i]) t.strb[i] = 4'hF;
                t.src = "fill";
                send(t);
                last = t;
            end
            if (last != null) last.done.wait_trigger();
        endtask
    endclass

    // ------------------------------------------------------------------ tests
    class ctrl_base_test extends uvm_test;
        ctrl_env env;
        axi4_cfg cfg;
        longint unsigned seed;
        int unsigned scale = 1;
        int dq_width = 16;
        bit [31:0] base;
        uvm_status_e st;

        `uvm_component_utils(ctrl_base_test)
        function new(string name, uvm_component parent);
            super.new(name, parent);
        endfunction

        function void build_phase(uvm_phase phase);
            int s;
            cfg = axi4_cfg::type_id::create("cfg");
            if ($value$plusargs("seed=%d", s)) cfg.seed = s;
            if (!$value$plusargs("scale=%d", scale)) scale = 1;
            void'(uvm_config_db #(int)::get(this, "", "dq_width", dq_width));
            if (!uvm_config_db #(bit [31:0])::get(this, "", "base", base)) base = 32'h9000_0000;
            seed = cfg.seed;
            cfg.id_bits = 4;
            cfg.max_outstanding = 16;
            uvm_config_db #(axi4_cfg)::set(this, "env", "cfg", cfg);
            env = ctrl_env::type_id::create("env", this);
            env.base = base;
            env.size = (dq_width == 32) ? 32'h0400_0000 : 32'h0200_0000;
        endfunction

        function int unsigned dev_log2();
            return (dq_width == 32) ? 26 : 25;
        endfunction

        task clk_wait(int unsigned n);
            repeat (n) @(posedge env.agt.mdrv.vif.clk);
        endtask

        task rd(uvm_reg r, output uvm_reg_data_t v);
            r.read(st, v, .parent(null));
            if (st != UVM_IS_OK) `uvm_error("RAL", {"read failed: ", r.get_name()})
        endtask

        task wr(uvm_reg r, uvm_reg_data_t v);
            r.write(st, v, .parent(null));
            if (st != UVM_IS_OK) `uvm_error("RAL", {"write failed: ", r.get_name()})
        endtask

        // INIT_DONE after the 100 us power-up wait and the initialisation sequence
        task wait_init();
            uvm_reg_data_t v;
            int n = 0;
            do begin
                clk_wait(500);
                rd(env.regs.STATUS, v);
                n++;
            end while (!v[0] && n < 100);
            if (!v[0]) `uvm_fatal("INIT", "STATUS.INIT_DONE never rose")
            `uvm_info("INIT", $sformatf("INIT_DONE at cycle %0d", env.agt.mdrv.vif.cycle), UVM_LOW)
        endtask

        // policy: CONTROL.SCHED / PAGE (-1 keeps the current value), ADDR_MAP (written only when idle)
        task set_policy(int sched = -1, int page = -1, int map = -1);
            uvm_reg_data_t ctl;
            rd(env.regs.CONTROL, ctl);
            if (sched >= 0) ctl[1] = sched[0];
            if (page >= 0) ctl[3:2] = page[1:0];
            wr(env.regs.CONTROL, ctl);
            if (map >= 0) wr(env.regs.ADDR_MAP, map);
        endtask

        // MODE.BL / CL (-1 keeps) and RELOAD_MODE; returns once RELOAD_PENDING is 0 again. Allowed while
        // traffic runs: the controller stops accepting, drains, reloads and resumes (design.md 5.6).
        task reload(int bl = -1, int cl = -1);
            uvm_reg_data_t ctl, v;
            int n = 0;
            rd(env.regs.MODE, v);
            if (bl > 0) v[5:4] = (bl == 1) ? 0 : (bl == 2) ? 1 : (bl == 4) ? 2 : 3;
            if (cl > 0) v[1:0] = cl[1:0];
            wr(env.regs.MODE, v);
            rd(env.regs.CONTROL, ctl);
            wr(env.regs.CONTROL, ctl | (1 << 8));            // RELOAD_MODE
            do begin rd(env.regs.STATUS, v); n++; end while (v[2] && n < 100000);
            if (v[2]) `uvm_error("RELOAD", "RELOAD_PENDING never cleared")
        endtask

        // device timing for the speed grade the checker uses (sdram_part): -6A is the reset value; -7E
        // allows CL 2 at 8 ns (data sheet Table 12 / 13, ns rounded up to 8 ns cycles)
        task set_grade_timing(string grade);
            if (grade == "-7E") begin
                wr(env.regs.TIMING0, (2 << 24) | (8 << 16) | (5 << 8) | (2 << 4) | 2);   // tRRD tRC tRAS tRP tRCD
                wr(env.regs.TIMING1, (9 << 8) | (2 << 4) | 2);                           // tRFC tMRD tWR
            end
        endtask

        // the policy and mode plusargs, through the registers
        task configure();
            uvm_reg_data_t ctl, v, map_v;
            int sched = -1, page = -1, map = -1, bl = -1, cl = -1;
            string grade;
            void'($value$plusargs("sched=%d", sched));
            void'($value$plusargs("page=%d", page));
            void'($value$plusargs("map=%d", map));
            void'($value$plusargs("bl=%d", bl));
            void'($value$plusargs("cl=%d", cl));
            if ($value$plusargs("grade=%s", grade)) set_grade_timing(grade);
            set_policy(sched, page, map);
            if (bl > 0 || cl > 0) reload(bl, cl);
            rd(env.regs.CONTROL, ctl);
            rd(env.regs.MODE, v);
            rd(env.regs.ADDR_MAP, map_v);
            `uvm_info("CFG", $sformatf("x%0d SCHED %0d PAGE %0d MAP %0d BL code %0d CL %0d", dq_width, ctl[1],
                                        ctl[3:2], map_v, v[5:4], v[1:0]), UVM_LOW)
        endtask

        virtual task traffic();
        endtask

        task drain();
            uvm_reg_data_t v;
            int n = 0;
            while (!env.agt.mdrv.idle()) clk_wait(1);
            do begin clk_wait(20); rd(env.regs.STATUS, v); n++; end while (v[1] && n < 1000);   // BUSY
            if (v[1]) `uvm_error("DRAIN", "STATUS.BUSY still 1 after every AXI response was received")
        endtask

        // A hang (no AXI beat completed for STALL_CYCLES while the master waits) ends the run with an
        // error instead of simulating forever.
        localparam int STALL_CYCLES = 20000;
        task watchdog();
            longint unsigned last = 0;
            forever begin
                clk_wait(STALL_CYCLES);
                if (!env.agt.mdrv.idle() && env.sb.n_beats + env.sb.n_rd + env.sb.n_wr == last)
                    `uvm_fatal("STALL", $sformatf("no AXI response for %0d cycles (reads %0d writes %0d done)",
                                                   STALL_CYCLES, env.sb.n_rd, env.sb.n_wr))
                last = env.sb.n_beats + env.sb.n_rd + env.sb.n_wr;
            end
        endtask

        task report_counters();
            uvm_reg_data_t ctl, v, pol;
            uvm_reg cr[$];
            longint unsigned got[string];
            string s = "";
            rd(env.regs.CONTROL, ctl);
            wr(env.regs.CONTROL, ctl | (1 << 9));            // SNAPSHOT
            env.regs.COUNTERS.get_registers(cr);
            foreach (cr[i]) begin
                rd(cr[i], v);
                got[cr[i].get_name()] = v;
                s = {s, $sformatf(" %s=%0d", cr[i].get_name(), v)};
            end
            $display("CTRSTATS%s", s);
            rd(env.regs.POLICY, pol);
            env.pred_ctr.compare_counters(got, int'(pol[31:28]));
        endtask

        // Every byte the scoreboard knows must sit in the device at the place the programmed map gives
        // (a mapping error applied consistently to reads and writes is invisible to the scoreboard).
        task check_placement();
            uvm_reg_data_t m;
            int unsigned n = 0, bad = 0;
            if (dev_bd == null) begin `uvm_warning("MEM", "no device back door") return; end
            rd(env.regs.ADDR_MAP, m);
            foreach (env.sb.ref_mem[a]) begin
                int dev, lane;
                bit [23:0] key;
                bit [15:0] v;
                if (a < base || a >= base + env.size) continue;
                place(dq_width, int'(m) == 3 ? 0 : int'(m), a - base, dev, key, lane);
                n++;
                if (!dev_bd.peek(dev, key, v) || v[8 * lane +: 8] !== env.sb.ref_mem[a]) begin
                    bad++;
                    if (bad <= 10) `uvm_error("MEM", $sformatf("byte %08h: device %0d key %06h lane %0d holds %02h, expected %02h",
                                                              a, dev, key, lane, v[8 * lane +: 8], env.sb.ref_mem[a]))
                end
            end
            $display("MEMSTATS bytes=%0d mismatches=%0d", n, bad);
        endtask

        task run_phase(uvm_phase phase);
            phase.raise_objection(this);
            wait_init();
            configure();
            fork watchdog(); join_none
            traffic();
            drain();
            check_placement();
            report_counters();
            clk_wait(50);
            phase.drop_objection(this);
        endtask
    endclass

    class ctrl_smoke_test extends ctrl_base_test;
        `uvm_component_utils(ctrl_smoke_test)
        function new(string name, uvm_component parent);
            super.new(name, parent);
        endfunction
        virtual task traffic();
            ctrl_burst_seq b = ctrl_burst_seq::type_id::create("burst");
            ctrl_walk_seq w = ctrl_walk_seq::type_id::create("walk");
            axi4_err_seq e = axi4_err_seq::type_id::create("err");
            longint unsigned lmin = 0;
            b.seed = seed; b.base = base; b.span = env.size; b.id_bits = 4;
            b.start(env.agt.sqr);
            w.seed = seed; w.base = base; w.span = env.size; w.id_bits = 4; w.dev_log2 = dev_log2();
            w.start(env.agt.sqr);
            e.seed = seed; e.base = base; e.span = env.size; e.n = 20; e.id_bits = 4; e.wait_each = 1;
            e.start(env.agt.sqr);
            foreach (b.lat[i]) if (lmin == 0 || b.lat[i] < lmin) lmin = b.lat[i];
            $display("SMOKESTATS reads=%0d min_read_latency=%0d", b.lat.size(), lmin);
        endtask
    endclass

    class ctrl_rand_test extends ctrl_base_test;
        `uvm_component_utils(ctrl_rand_test)
        function new(string name, uvm_component parent);
            super.new(name, parent);
        endfunction
        virtual task traffic();
            axi4_rand_seq r = axi4_rand_seq::type_id::create("rand");
            axi4_stream_seq s = axi4_stream_seq::type_id::create("stream");
            axi4_word_seq w = axi4_word_seq::type_id::create("word");
            axi4_err_seq e = axi4_err_seq::type_id::create("err");
            ctrl_fill_seq fill[2];
            // random bursts and words share a 64 KB window (row hits, conflicts and RAW / WAW overlap);
            // the stream runs through its own 64 KB further up
            r.seed = seed; r.base = base + 32'h0001_0000; r.span = 32'h1_0000; r.n = 200 * scale; r.id_bits = 4;
            r.name_tag = "rand";
            s.seed = seed; s.base = base + 32'h0010_0000; s.span = 32'h1_0000; s.n = 100 * scale; s.id_bits = 4;
            s.name_tag = "stream";
            w.seed = seed; w.base = base + 32'h0001_0000; w.span = 32'h1_0000; w.n = 300 * scale; w.id_bits = 4;
            w.local_pct = 50; w.name_tag = "word";
            e.seed = seed; e.base = base; e.span = env.size; e.n = 20 * scale; e.id_bits = 4;
            foreach (fill[i]) begin
                fill[i] = ctrl_fill_seq::type_id::create($sformatf("fill%0d", i));
                fill[i].seed = seed; fill[i].id_bits = 4; fill[i].span = 32'h1_0000;
                fill[i].base = base + (i == 0 ? 32'h0001_0000 : 32'h0010_0000);
                fill[i].start(env.agt.sqr);
            end
            fork
                r.start(env.agt.sqr);
                s.start(env.agt.sqr);
                w.start(env.agt.sqr);
                e.start(env.agt.sqr);
            join
        endtask
    endclass
    // ------------------------------------------------------------------ directed scenarios (plan 4.5)
    // Row thrash: accesses to 8 rows of ONE bank, so nearly every access is a row conflict. The row
    // stride that keeps the bank depends on the address map (design.md 6), in DQ units b:
    // row-bank-column 2**11, bank-row-column 2**9, bank XOR 2**13 (row + 4 keeps row[1:0], hence the bank).
    class ctrl_thrash_seq extends axi4_base_seq;
        int unsigned stride = 4096;      // bytes
        `uvm_object_utils(ctrl_thrash_seq)
        function new(string name = "ctrl_thrash_seq");
            super.new(name);
        endfunction
        task body();
            init_rng();
            repeat (n) begin
                bit [31:0] a = base + stride * rng.range(0, 7) + 4 * rng.range(0, 7);
                send(make(rng.chance(1, 2) ? AXI_WRITE : AXI_READ, rng.range(1, 8), a));
            end
        endtask
    endclass

    // Read-after-write hazards: a write and an overlapping read sent back to back (the read is accepted
    // before the write's B: either value is legal per byte), or the read sent after the B (it must
    // return the write's data). Writes and reads also overlap only partly.
    class ctrl_raw_seq extends axi4_base_seq;
        `uvm_object_utils(ctrl_raw_seq)
        function new(string name = "ctrl_raw_seq");
            super.new(name);
        endfunction
        task body();
            init_rng();
            repeat (n) begin
                bit [31:0] a = base + 16 + 4 * rng.range(0, 59);     // reads reach 3 words either side
                axi4_item w = make(AXI_WRITE, rng.range(1, 8), a);
                axi4_item r;
                w.src = "raw";
                send(w);
                if (rng.chance(1, 2)) w.done.wait_trigger();          // read after B
                a = a + 4 * rng.range(0, 3) - 4 * rng.range(0, 3);
                r = make(AXI_READ, clip(a, rng.range(1, 8)), a);
                r.src = "raw";
                send(r);
            end
        endtask
    endclass

    // Sparse strobes: every beat's WSTRB uniform over 0..15, then the window is read back.
    class ctrl_sparse_seq extends axi4_base_seq;
        `uvm_object_utils(ctrl_sparse_seq)
        function new(string name = "ctrl_sparse_seq");
            super.new(name);
        endfunction
        task body();
            init_rng();
            repeat (n) begin
                bit [31:0] a = base + 4 * rng.range(0, span / 4 - 1);
                int unsigned b = clip(a, rng.range(1, 32));
                axi4_item t = make(rng.chance(2, 3) ? AXI_WRITE : AXI_READ, b, a);
                if (t.dir == AXI_WRITE) foreach (t.strb[i]) t.strb[i] = 4'(rng.range(0, 15));
                t.src = "sparse";
                send(t);
            end
        endtask
    endclass

    // A few reads to one address, spaced in time (the victims of the starvation scenario); each item's
    // latency (AR handshake to first R beat) is kept.
    class ctrl_victim_seq extends axi4_base_seq;
        int unsigned gap_ns = 4000;
        longint unsigned lat[$];
        `uvm_object_utils(ctrl_victim_seq)
        function new(string name = "ctrl_victim_seq");
            super.new(name);
        endfunction
        task body();
            init_rng();
            repeat (n) begin
                axi4_item t;
                #(gap_ns * 1ns);
                t = make(AXI_READ, 1, base + 4 * rng.range(0, 7));
                t.src = "victim";
                send(t);
                t.done.wait_trigger();
                lat.push_back(t.t_first - t.t_req);
            end
        endtask
    endclass

    class ctrl_scen_test extends ctrl_base_test;
        string scen = "thrash";
        `uvm_component_utils(ctrl_scen_test)
        function new(string name, uvm_component parent);
            super.new(name, parent);
        endfunction

        function void build_phase(uvm_phase phase);
            super.build_phase(phase);
            void'($value$plusargs("scen=%s", scen));
            if (scen == "outstanding") begin
                cfg.max_outstanding = 64;                 // more than the controller can hold
                cfg.valid_delay_w = '{1, 0, 0};           // requests back to back
                cfg.ready_delay_w = '{2, 2, 6};           // RREADY / BREADY mostly slow: buffers fill
            end
            if (scen == "storm" || scen == "soak_words" || scen == "soak_streams") begin
                cfg.valid_delay_w = '{1, 0, 0};
                cfg.ready_delay_w = '{1, 0, 0};
            end
            if (scen inside {"soak_words", "soak_streams", "starve"}) cfg.max_outstanding = 32;
            if (scen == "starve") begin cfg.valid_delay_w = '{1, 0, 0}; cfg.ready_delay_w = '{1, 0, 0}; end
        endfunction

        function int unsigned row_stride(int map);
            int unsigned unit = dq_width / 8;
            case (map)
                1: return unit << 9;
                2: return unit << 13;
                default: return unit << 11;
            endcase
        endfunction

        task fill(bit [31:0] a, bit [31:0] n_bytes, string tag);
            ctrl_fill_seq f = ctrl_fill_seq::type_id::create({"fill_", tag});
            f.seed = seed; f.id_bits = 4; f.base = a; f.span = n_bytes;
            f.start(env.agt.sqr);
        endtask

        task readback(bit [31:0] a, bit [31:0] n_bytes, string tag);
            axi4_stream_seq r = axi4_stream_seq::type_id::create({"readback_", tag});
            r.seed = seed; r.id_bits = 4; r.base = a; r.span = n_bytes; r.beats = 256; r.n = n_bytes / 1024;
            r.dir = AXI_READ; r.name_tag = "readback";
            r.start(env.agt.sqr);
        endtask

        task rand_phase(bit [31:0] a, int unsigned n, string tag);
            axi4_rand_seq r = axi4_rand_seq::type_id::create({"rand_", tag});
            axi4_word_seq w = axi4_word_seq::type_id::create({"word_", tag});
            r.seed = seed; r.base = a; r.span = 32'h1_0000; r.n = n; r.id_bits = 4; r.name_tag = "rand";
            w.seed = seed; w.base = a; w.span = 32'h1_0000; w.n = n; w.id_bits = 4; w.local_pct = 50;
            w.name_tag = "word";
            fork r.start(env.agt.sqr); w.start(env.agt.sqr); join
        endtask

        virtual task traffic();
            uvm_reg_data_t v;
            bit [31:0] win = base + 32'h0001_0000;
            int map;
            rd(env.regs.ADDR_MAP, v);
            map = int'(v);
            `uvm_info("SCEN", {"scenario ", scen}, UVM_LOW)
            case (scen)
                "thrash": begin
                    ctrl_thrash_seq t = ctrl_thrash_seq::type_id::create("thrash");
                    t.seed = seed; t.base = win; t.span = 32'h0100_0000; t.id_bits = 4; t.n = 400 * scale;
                    t.stride = row_stride(map); t.name_tag = "thrash";
                    for (int r = 0; r < 8; r++) fill(win + r * t.stride, 1024, $sformatf("row%0d", r));
                    t.start(env.agt.sqr);
                end
                "banks": begin
                    axi4_stream_seq s[4];
                    foreach (s[i]) begin
                        s[i] = axi4_stream_seq::type_id::create($sformatf("bank%0d", i));
                        s[i].seed = seed + i; s[i].id_bits = 4; s[i].span = 32'h4000; s[i].n = 50 * scale;
                        s[i].base = base + 32'h0020_0000 * (i + 1) + 32'(i) * (row_stride(map) / 4);
                        s[i].dir = (i % 2) ? AXI_WRITE : AXI_READ; s[i].beats = 64;
                        s[i].name_tag = "banks";
                        if (s[i].dir == AXI_READ) fill(s[i].base, s[i].span, $sformatf("b%0d", i));
                    end
                    fork
                        s[0].start(env.agt.sqr); s[1].start(env.agt.sqr);
                        s[2].start(env.agt.sqr); s[3].start(env.agt.sqr);
                    join
                end
                "raw": begin
                    ctrl_raw_seq r = ctrl_raw_seq::type_id::create("raw");
                    fill(win, 1024, "raw");
                    r.seed = seed; r.base = win; r.span = 1024; r.id_bits = 4; r.n = 300 * scale;
                    r.name_tag = "raw";
                    r.start(env.agt.sqr);
                end
                "sparse": begin
                    ctrl_sparse_seq q = ctrl_sparse_seq::type_id::create("sparse");
                    fill(win, 32'h4000, "sparse");
                    q.seed = seed; q.base = win; q.span = 32'h4000; q.id_bits = 4; q.n = 300 * scale;
                    q.name_tag = "sparse";
                    q.start(env.agt.sqr);
                    readback(win, 32'h4000, "sparse");
                end
                "outstanding": begin
                    fill(win, 32'h1_0000, "out");
                    rand_phase(win, 200 * scale, "out");
                end
                "storm": begin
                    // streams with no idle time: refreshes must be postponed, then forced
                    axi4_stream_seq s[2];
                    fill(win, 32'h1_0000, "storm");
                    foreach (s[i]) begin
                        s[i] = axi4_stream_seq::type_id::create($sformatf("storm%0d", i));
                        s[i].seed = seed + i; s[i].id_bits = 4; s[i].base = win; s[i].span = 32'h1_0000;
                        s[i].n = 60 * scale; s[i].beats = 256; s[i].dir = i ? AXI_WRITE : AXI_READ;
                        s[i].name_tag = "storm";
                    end
                    fork s[0].start(env.agt.sqr); s[1].start(env.agt.sqr); join
                end
                "policy": begin
                    // phase 1 with the configured policy, then every other scheduler / page / map
                    fill(win, 32'h1_0000, "pol0");
                    rand_phase(win, 50 * scale, "pol0");
                    for (int k = 1; k <= 3; k++) begin
                        uvm_reg_data_t ctl;
                        drain();
                        rd(env.regs.CONTROL, ctl);
                        set_policy(!ctl[1], (int'(ctl[3:2]) + 1) % 3, (map + k) % 3);
                        env.sb.forget();                  // the new map puts the same addresses elsewhere
                        `uvm_info("SCEN", $sformatf("policy phase %0d: SCHED %0d PAGE %0d MAP %0d", k, !ctl[1],
                                                     (int'(ctl[3:2]) + 1) % 3, (map + k) % 3), UVM_LOW)
                        fill(win, 32'h1_0000, $sformatf("pol%0d", k));
                        rand_phase(win, 50 * scale, $sformatf("pol%0d", k));
                    end
                end
                "reload": begin
                    // a reload requested while traffic runs, then another one while idle; the data written
                    // before them must read back unchanged (interface.md 3.7)
                    string grade;
                    int cl2 = $value$plusargs("grade=%s", grade) && grade == "-7E";
                    fill(win, 32'h1_0000, "rl");
                    fork
                        rand_phase(win, 100 * scale, "rl1");
                        begin clk_wait(3000); reload(4, -1); `uvm_info("SCEN", "reload to BL 4 done", UVM_LOW) end
                    join
                    drain();
                    reload(8, cl2 ? 2 : 3);
                    `uvm_info("SCEN", $sformatf("reload to BL 8, CL %0d done", cl2 ? 2 : 3), UVM_LOW)
                    readback(win, 32'h1_0000, "rl");
                    rand_phase(win, 50 * scale, "rl2");
                end
                "drain": begin
                    // write drain with reachable watermarks (x32 resets to 12/4, above its 8-entry queue:
                    // docs/policy_study.md 6.6), FR-FCFS, write-heavy random traffic
                    uvm_reg_data_t pol;
                    axi4_rand_seq r = axi4_rand_seq::type_id::create("drain_rand");
                    rd(env.regs.POLICY, pol);
                    pol[14:10] = (dq_width == 32) ? 6 : 8;                 // WM_HI
                    pol[19:15] = 2;                                        // WM_LO
                    wr(env.regs.POLICY, pol);
                    set_policy(1, -1, -1);
                    fill(win, 32'h1_0000, "drain");
                    r.seed = seed; r.base = win; r.span = 32'h1_0000; r.n = 300 * scale; r.id_bits = 4;
                    r.write_pct = 80; r.name_tag = "drain";
                    r.start(env.agt.sqr);
                end
                "errors": begin
                    // sticky error flags (interface.md 2, 5): each cause sets its flag; ADDR_MAP written while
                    // busy is ignored and sets ERR_LOCKED; writing 1s clears them
                    uvm_reg_data_t v, m0, m1;
                    axi4_err_seq e = axi4_err_seq::type_id::create("errors");
                    axi4_rand_seq r = axi4_rand_seq::type_id::create("errors_rand");
                    e.seed = seed; e.base = base; e.span = env.size; e.n = 40 * scale; e.id_bits = 4;
                    e.start(env.agt.sqr);
                    while (!env.agt.mdrv.idle()) clk_wait(1);
                    rd(env.regs.STATUS, v);
                    if (v[10:8] != 3'b111) `uvm_error("ERRS", $sformatf("STATUS %08h: SLVERR / BURST / RANGE not all set", v))
                    fill(win, 32'h4000, "errors");
                    rd(env.regs.ADDR_MAP, m0);
                    r.seed = seed; r.base = win; r.span = 32'h4000; r.n = 100 * scale; r.id_bits = 4; r.name_tag = "errors";
                    fork
                        r.start(env.agt.sqr);
                        begin
                            int n = 0;
                            do begin rd(env.regs.STATUS, v); n++; end while (!v[1] && n < 2000);   // BUSY
                            if (!v[1]) `uvm_error("ERRS", "STATUS.BUSY never seen during traffic")
                            wr(env.regs.ADDR_MAP, (m0 + 1) % 3);
                        end
                    join
                    rd(env.regs.ADDR_MAP, m1);
                    rd(env.regs.STATUS, v);
                    if (m1 != m0) `uvm_error("ERRS", $sformatf("ADDR_MAP written while busy changed %0d -> %0d", m0, m1))
                    if (!v[11]) `uvm_error("ERRS", "ADDR_MAP written while busy did not set ERR_LOCKED")
                    wr(env.regs.STATUS, 32'hF00);
                    rd(env.regs.STATUS, v);
                    if (v[11:8] != 0) `uvm_error("ERRS", $sformatf("STATUS %08h: errors not cleared by writing 1s", v))
                end
                "soak_words", "soak_streams": begin
                    // the scale target (plan 5), in two flavours so each runs near the bus limit (mixing them makes
                    // single words wait on R behind 256-beat reads, which returns in acceptance order):
                    //   soak_words    CPU-like single words (40 % writes, half near a hot address): transactions
                    //   soak_streams  256-beat reads (two streams) and writes (one) over filled windows: data beats
                    // +scale multiplies the counts
                    if (scen == "soak_words") begin
                        axi4_word_seq w = axi4_word_seq::type_id::create("soak_word");
                        fill(win, 32'h1_0000, "soak_w");
                        w.seed = seed; w.base = win; w.span = 32'h1_0000; w.n = 20000 * scale; w.id_bits = 4;
                        w.local_pct = 50; w.write_pct = 40; w.name_tag = "soak_word";
                        w.start(env.agt.sqr);
                    end else begin
                        axi4_stream_seq sr[2];
                        axi4_stream_seq sw = axi4_stream_seq::type_id::create("soak_swr");
                        fill(win, 32'h1_0000, "soak_s");
                        foreach (sr[k]) begin
                            sr[k] = axi4_stream_seq::type_id::create($sformatf("soak_srd%0d", k));
                            sr[k].seed = seed + k; sr[k].base = win + 32'(k) * 32'h8000; sr[k].span = 32'h8000;
                            sr[k].n = 200 * scale; sr[k].beats = 256; sr[k].dir = AXI_READ; sr[k].id_bits = 4;
                            sr[k].name_tag = "soak_stream";
                        end
                        sw.seed = seed + 2; sw.base = base + 32'h0020_0000; sw.span = 32'h1_0000; sw.n = 100 * scale;
                        sw.beats = 256; sw.dir = AXI_WRITE; sw.id_bits = 4; sw.name_tag = "soak_stream";
                        fork sr[0].start(env.agt.sqr); sr[1].start(env.agt.sqr); sw.start(env.agt.sqr); join
                    end
                end
                "starve": begin
                    // The age cap bounds waiting under FR-FCFS (design.md 5.3). Reads cannot starve reads here: R
                    // returns in acceptance order and the read table holds 8, so reads accepted after a waiting
                    // one stop being accepted and the hits run out. What can starve a read is write drain: with
                    // watermarks the write queue never falls below (WM_LO near WM_HI) and a write stream that
                    // never pauses, drain never ends and reads are served only by the age cap. Victim reads
                    // must be served within AGE_MAX + 1,024 cycles.
                    uvm_reg_data_t pol;
                    longint unsigned worst = 0;
                    axi4_stream_seq hot = axi4_stream_seq::type_id::create("starve_hot");
                    ctrl_victim_seq v = ctrl_victim_seq::type_id::create("starve_victim");
                    set_policy(1, 0, -1);                                    // FR-FCFS, open page
                    rd(env.regs.POLICY, pol);
                    pol[14:10] = (dq_width == 32) ? 6 : 8;                  // WM_HI
                    pol[19:15] = (dq_width == 32) ? 4 : 6;                  // WM_LO
                    wr(env.regs.POLICY, pol);
                    fill(win + 32'h0002_0000, 1024, "starve_victim");
                    hot.seed = seed; hot.base = win; hot.span = 32'h1_0000; hot.n = 40 * scale; hot.beats = 256;
                    hot.dir = AXI_WRITE; hot.id_bits = 4; hot.name_tag = "starve_hot";
                    v.seed = seed; v.base = win + 32'h0002_0000; v.span = 32; v.n = 6 * scale; v.id_bits = 4;
                    v.gap_ns = 3000; v.name_tag = "victim";
                    fork hot.start(env.agt.sqr); v.start(env.agt.sqr); join
                    foreach (v.lat[i]) if (v.lat[i] > worst) worst = v.lat[i];
                    $display("STARVESTATS victims=%0d worst_latency=%0d age_max=%0d", v.lat.size(), worst, pol[9:0]);
                    if (worst > longint'(pol[9:0]) + 1024)
                        `uvm_error("STARVE", $sformatf("a victim read waited %0d cycles (AGE_MAX %0d)", worst, pol[9:0]))
                end
                default: `uvm_fatal("SCEN", {"unknown scenario ", scen})
            endcase
        endtask
    endclass
    // ------------------------------------------------------------------ register test (Phase 7)
    // UVM's built-in register sequences on the RAL model generated from the RDL: hardware reset values,
    // bit bash (every writable bit written 1 and 0 and read back), and access (front-door write checked
    // through the back door, back-door write checked through the front door). The checker is muted while
    // they run, because they write illegal TIMING values that refresh keeps using; afterwards every
    // register goes back to its reset value, refresh recovers, and a short random phase checks the
    // controller still works. +csr=hw_reset|bit_bash|access|all (default all).
    class ctrl_csr_test extends ctrl_base_test;
        `uvm_component_utils(ctrl_csr_test)
        function new(string name, uvm_component parent);
            super.new(name, parent);
        endfunction

        task restore();
            uvm_reg rl[$];
            uvm_reg_data_t v;
            env.regs.get_registers(rl, UVM_NO_HIER);
            foreach (rl[i]) begin
                string n = rl[i].get_name();
                if (n inside {"CONTROL", "MODE", "TIMING0", "TIMING1", "TIMING2", "POLICY", "ADDR_MAP"})
                    wr(rl[i], rl[i].get_reset());
            end
            wr(env.regs.STATUS, 32'hF00);                 // clear the sticky errors
            rd(env.regs.STATUS, v);
        endtask

        virtual task traffic();
            string which = "all";
            uvm_reg_hw_reset_seq hw = uvm_reg_hw_reset_seq::type_id::create("hw_reset");
            uvm_reg_bit_bash_seq bb = uvm_reg_bit_bash_seq::type_id::create("bit_bash");
            uvm_reg_access_seq ac = uvm_reg_access_seq::type_id::create("access");
            axi4_rand_seq r = axi4_rand_seq::type_id::create("rand");
            ctrl_fill_seq f = ctrl_fill_seq::type_id::create("fill");
            void'($value$plusargs("csr=%s", which));
            // hw_reset first: nothing has been written since reset
            if (which inside {"hw_reset", "all"}) begin
                uvm_reg rl[$];
                hw.model = env.regs;
                hw.start(null);
                // This UVM build's hw_reset skips every map that has sub-maps (xlnx_uvm_package.sv,
                // uvm_reg_hw_reset_seq::do_block), so it checks only the COUNTERS sub-map; the top-level
                // registers are checked here the same way (front-door mirror with UVM_CHECK).
                env.regs.get_registers(rl, UVM_NO_HIER);
                foreach (rl[i]) begin
                    `uvm_info("uvm_reg_hw_reset_seq", {"Verifying reset value of register ", rl[i].get_full_name(),
                                                       " (top-level map, checked by the test)"}, UVM_LOW)
                    rl[i].mirror(st, UVM_CHECK, UVM_FRONTDOOR);
                    if (st != UVM_IS_OK) `uvm_error("CSR", {"mirror failed: ", rl[i].get_name()})
                end
                `uvm_info("CSR", "hw_reset done", UVM_LOW)
            end
            env.tchk.mute = 1;
            `uvm_info("CSR", $sformatf("timing checker muted at cycle %0d", env.agt.mdrv.vif.cycle), UVM_LOW)
            if (which inside {"bit_bash", "all"}) begin
                bb.model = env.regs;
                bb.start(null);
                `uvm_info("CSR", "bit_bash done", UVM_LOW)
            end
            if (which inside {"access", "all"}) begin
                ac.model = env.regs;
                ac.start(null);
                `uvm_info("CSR", "access done", UVM_LOW)
            end
            restore();
            clk_wait(12 * 976);                          // owed refreshes are made up under reset timing
            env.tchk.mute = 0;
            `uvm_info("CSR", $sformatf("timing checker unmuted at cycle %0d (%0d violations muted)",
                                       env.agt.mdrv.vif.cycle, env.tchk.n_muted), UVM_LOW)
            f.seed = seed; f.base = base + 32'h0001_0000; f.span = 32'h4000; f.id_bits = 4;
            f.start(env.agt.sqr);
            r.seed = seed; r.base = base + 32'h0001_0000; r.span = 32'h4000; r.n = 100 * scale; r.id_bits = 4;
            r.name_tag = "rand";
            r.start(env.agt.sqr);
        endtask
    endclass
    // ------------------------------------------------------------------ Phase 11: the model's trace on the RTL
    // Items handed over by a test process, sent in that order (the test decides when each is issued).
    class ctrl_feed_seq extends axi4_base_seq;
        mailbox #(axi4_item) mb = new();
        `uvm_object_utils(ctrl_feed_seq)
        function new(string name = "ctrl_feed_seq");
            super.new(name);
        endfunction
        task body();
            axi4_item t;
            forever begin
                mb.get(t);
                send(t);
            end
        endtask
    endclass

    // The policy model's prediction checked on the RTL (plan Phase 11): a recorded trace (model/traces/,
    // converted by scripts/trace_stim.py with the model's own placement code) replayed into the controller
    // with the model's elastic rule (model/mc_model.py, Model.can_issue_req): a request is issued no
    // earlier than its recorded cycle plus the largest slip so far of the requests that, in the recording,
    // completed before it was issued, and not before all of those have completed here; at most one AR and
    // one AW per cycle, each direction in recorded order. The master has no random delays and is always
    // ready, as the model assumes. The controller runs its reset (shipped) configuration. TRACESTATS gives
    // the span from the first recorded issue to the last completion, the measure of the model's "cycles".
    class ctrl_trace_test extends ctrl_base_test;
        typedef struct {
            longint t, done0, done, lat;     // lat: AR -> first R beat (reads), AW -> B (writes)
            bit wr;
            bit [31:0] addr;
            int beats, deps;
            bit finished;
        } treq_t;
        treq_t q[$];
        int by_done0[$];                  // request indexes in recorded completion order
        int n_done_in_order;
        longint max_slip, t0, off, last_done;
        int n_finished;
        ctrl_feed_seq feed;
        `uvm_component_utils(ctrl_trace_test)
        function new(string name, uvm_component parent);
            super.new(name, parent);
        endfunction

        function void build_phase(uvm_phase phase);
            super.build_phase(phase);
            cfg.valid_delay_w = '{1, 0, 0};
            cfg.ready_delay_w = '{1, 0, 0};
            cfg.w_before_aw_pct = 0;
            cfg.max_outstanding = 64;
        endfunction

        function void load(string path);
            int fd = $fopen(path, "r");
            string line;
            if (fd == 0) `uvm_fatal("TRACE", {"cannot open ", path})
            while ($fgets(line, fd)) begin
                treq_t r;
                string d;
                if (line.len() == 0 || line[0] == "#") continue;
                if ($sscanf(line, "%d %s %h %d %d %d", r.t, d, r.addr, r.beats, r.deps, r.done0) != 6) continue;
                r.wr = (d == "W");
                r.addr = base + (r.addr & 32'h0FFF_FFFF);
                q.push_back(r);
            end
            $fclose(fd);
            // recorded completion order: an insertion sort (xsim's kernel crashed on sort() with a clause
            // indexing this class's queue)
            foreach (q[i]) begin
                int k = by_done0.size();
                while (k > 0 && q[by_done0[k - 1]].done0 > q[i].done0) k--;
                by_done0.insert(k, i);
            end
            t0 = q[0].t;
            foreach (q[i]) if (q[i].t < t0) t0 = q[i].t;
        endfunction

        function longint now();
            return longint'(env.agt.mdrv.vif.cycle) - off;
        endfunction

        function void finish(int k, axi4_item it);
            q[k].done = now();
            q[k].lat = longint'(it.t_first) - longint'(it.t_req);
            // one line per request (trace order k, direction, recorded issue, handshake, first data / B, done),
            // for comparing request by request with the model
            $display("TREQ %0d %0d %0d %0d %0d %0d", k, q[k].wr, q[k].t, longint'(it.t_req) - off,
                     longint'(it.t_first) - off, q[k].done);
            q[k].finished = 1;
            n_finished++;
            if (q[k].done > last_done) last_done = q[k].done;
            while (n_done_in_order < by_done0.size() && q[by_done0[n_done_in_order]].finished) begin
                int j = by_done0[n_done_in_order];
                if (q[j].done - q[j].done0 > max_slip) max_slip = q[j].done - q[j].done0;
                n_done_in_order++;
            end
        endfunction

        task issue(bit wr);
            longint next_ok = 0;
            foreach (q[i]) begin
                axi4_item t;
                if (q[i].wr != wr) continue;
                while (!(now() >= next_ok && n_done_in_order >= q[i].deps && now() >= q[i].t + max_slip))
                    clk_wait(1);
                t = axi4_item::type_id::create("t");
                t.dir = wr ? AXI_WRITE : AXI_READ;
                t.id = wr ? 1 : 0;                   // the DMA's constant IDs
                t.addr = q[i].addr;
                t.len = q[i].beats - 1;
                t.src = "trace";
                if (wr) begin
                    t.data = new[q[i].beats];
                    t.strb = new[q[i].beats];
                    foreach (t.data[b]) begin t.data[b] = {q[i].addr[15:0], 16'(b)}; t.strb[b] = 4'hF; end
                end
                feed.mb.put(t);
                next_ok = now() + 1;
                fork
                    automatic int k = i;
                    automatic axi4_item it = t;
                    begin it.done.wait_trigger(); finish(k, it); end
                join_none
            end
        endtask

        virtual task traffic();
            string path;
            if (!$value$plusargs("trace=%s", path)) `uvm_fatal("TRACE", "+trace=<stimulus file> missing")
            load(path);
            feed = ctrl_feed_seq::type_id::create("feed");
            fork feed.start(env.agt.sqr); join_none
            clk_wait(2);
            off = longint'(env.agt.mdrv.vif.cycle) - t0;     // trace time t0 = now
            fork
                issue(0);
                issue(1);
            join
            while (n_finished < q.size()) clk_wait(1);
            // rd_first_lat / wr_first_lat: the trace's first read and first write, issued to an idle controller
            // (the fixed pipeline latency, handshake to first data / B)
            $display("TRACESTATS requests=%0d reads=%0d writes=%0d cycles=%0d max_slip=%0d frames_per_s_16=%0d %s %s rd_first_lat=%0d wr_first_lat=%0d",
                     q.size(), q.size() - count_w(), count_w(), last_done - t0, max_slip,
                     longint'(125.0e6 * 16.0 / real'(last_done - t0)), lat_stats(0), lat_stats(1),
                     first_lat(0), first_lat(1));
        endtask

        function longint first_lat(bit wr);
            foreach (q[i]) if (q[i].wr == wr) return q[i].lat;
            return -1;
        endfunction

        // mean, 50th and 99th percentile and maximum latency of one direction, as "rd_lat_avg=.. rd_lat_p50=.."
        function string lat_stats(bit wr);
            longint v[$];
            real sum = 0;
            string p = wr ? "wr" : "rd";
            foreach (q[i]) if (q[i].wr == wr) begin v.push_back(q[i].lat); sum += q[i].lat; end
            if (v.size() == 0) return "";
            v.sort();
            return $sformatf("%s_lat_avg=%0d %s_lat_p50=%0d %s_lat_p99=%0d %s_lat_max=%0d", p,
                             longint'(sum / v.size()), p, v[v.size() / 2], p, v[(v.size() * 99 + 99) / 100 - 1],
                             p, v[$]);
        endfunction

        function int count_w();
            int n = 0;
            foreach (q[i]) n += q[i].wr;
            return n;
        endfunction
    endclass
endpackage
