// xbar_pkg: UVM environment and tests for axi4_xbar (Project 7 plan, Phase 9), built from sdram_ctrl's VIP
// (deps/sdram_ctrl/dv): two AXI4 master agents on the crossbar's slave ports, two reactive memory-backed
// slave agents on its master ports, and a routing scoreboard.
//
// The routing scoreboard (xbar_route_sb) is the crossbar's reference model. Every transaction a master
// completes must have gone to the slave its address decodes to (the plan's map: S0 = the data RAM window,
// 0x0001_0000 + 16 KB; S1 = the SDRAM window, 0x9000_0000 + 256 MB) and appear there, in the same order for
// the same ID, with the ID {master index, ID}, the same address, length, size, burst, write data and strobes,
// and the slave's responses and read data returned unchanged. An address no slave decodes must never reach a
// slave and must be answered DECERR on every beat (read data 0). Nothing may be left unmatched at the end.
// Project 5's AXI4 protocol checker is bound to all four ports (tb_xbar); the fairness and no-interleave rules
// are RTL assertions in axi4_xbar.
//
// Tests: xbar_rand_test (both masters, random bursts to both slaves and to unmapped addresses, random
// valid / ready delays everywhere, out-of-order slaves), xbar_contend_test (both masters saturating one
// slave with no delays: arbitration and fairness), xbar_order_test (each master alternating one ID
// between the two slaves: the same-ID ordering stall). Plusargs: +seed=<n> +scale=<n>.
`timescale 1ns/1ps
package xbar_pkg;
    import uvm_pkg::*;
    `include "uvm_macros.svh"
    import vip_common_pkg::*;
    import axi4_pkg::*;

    localparam bit [31:0] S0_BASE = 32'h0001_0000, S0_SIZE = 32'h0000_4000;
    localparam bit [31:0] S1_BASE = 32'h9000_0000, S1_SIZE = 32'h1000_0000;

    function automatic int target(bit [31:0] a);
        if ((a & 32'hFFFF_C000) == S0_BASE) return 0;
        if ((a & 32'hF000_0000) == S1_BASE) return 1;
        return 2;                                        // the crossbar's default slave
    endfunction

    `uvm_analysis_imp_decl(_m0)
    `uvm_analysis_imp_decl(_m1)
    `uvm_analysis_imp_decl(_s0)
    `uvm_analysis_imp_decl(_s1)
    `uvm_analysis_imp_decl(_q0)
    `uvm_analysis_imp_decl(_q1)

    typedef axi4_item item_q_t[$];

    class xbar_route_sb extends uvm_component;
        uvm_analysis_imp_m0 #(axi4_item, xbar_route_sb) m0_imp;
        uvm_analysis_imp_m1 #(axi4_item, xbar_route_sb) m1_imp;
        uvm_analysis_imp_s0 #(axi4_item, xbar_route_sb) s0_imp;
        uvm_analysis_imp_s1 #(axi4_item, xbar_route_sb) s1_imp;
        uvm_analysis_imp_q0 #(axi4_item, xbar_route_sb) q0_imp;     // master-side requests (acceptance order)
        uvm_analysis_imp_q1 #(axi4_item, xbar_route_sb) q1_imp;
        item_q_t outq [2][2][2];                         // [master][read 0 / write 1][ID]: accepted, not completed
        // completed transactions waiting for their other side, per slave and slave-side ID, oldest first
        item_q_t mq [2][4];
        item_q_t sq [2][4];
        longint unsigned n_matched, n_decerr, n_mismatch, n_misroute, n_order_err, n_routed [2][2];
        int unsigned max_report = 20;

        `uvm_component_utils(xbar_route_sb)
        function new(string name, uvm_component parent);
            super.new(name, parent);
            m0_imp = new("m0_imp", this); m1_imp = new("m1_imp", this);
            s0_imp = new("s0_imp", this); s1_imp = new("s1_imp", this);
            q0_imp = new("q0_imp", this); q1_imp = new("q1_imp", this);
        endfunction

        function void bad(string what, axi4_item t);
            n_mismatch++;
            if (n_mismatch <= max_report) `uvm_error("XBAR_SB", {what, ": ", t.convert2string()})
        endfunction

        // AXI4 A5.3: transactions with one ID complete in the order they were accepted, whichever slave
        // each went to (the crossbar's same-ID stall is what makes this hold across slaves)
        function void check_order(int m, axi4_item t);
            int d = (t.dir == AXI_WRITE);
            item_q_t q = outq[m][d][t.id[0]];
            if (q.size() == 0 || q[0] != t) begin
                n_order_err++;
                if (n_order_err <= max_report)
                    `uvm_error("XBAR_ORDER", $sformatf("master %0d: completed out of order for its ID: %s", m, t.convert2string()))
                foreach (q[i]) if (q[i] == t) begin outq[m][d][t.id[0]].delete(i); break; end
            end else void'(outq[m][d][t.id[0]].pop_front());
        endfunction

        function void from_master(int m, axi4_item t);
            int s = target(t.addr);
            check_order(m, t);
            if (s == 2) begin
                // DECERR from the default slave: every beat, read data 0
                n_decerr++;
                foreach (t.resp[i]) if (t.resp[i] != AXI_DECERR) begin bad("unmapped address not answered DECERR", t); return; end
                if (t.dir == AXI_READ) foreach (t.data[i]) if (t.data[i] != 0) begin bad("DECERR read data not 0", t); return; end
                return;
            end
            mq[s][{m[0], t.id[0]}].push_back(t);
            n_routed[m][s]++;
            match(s, {m[0], t.id[0]});
        endfunction

        function void from_slave(int s, axi4_item u);
            if (u.id > 3) begin bad("slave saw an ID wider than 2 bits", u); return; end
            if (target(u.addr) != s) begin
                n_misroute++;
                bad($sformatf("transaction for slave %0d arrived at slave %0d", target(u.addr), s), u);
                return;
            end
            sq[s][u.id[1:0]].push_back(u);
            match(s, u.id[1:0]);
        endfunction

        // pair the oldest master-side and slave-side transactions of one (slave, ID)
        function void match(int s, bit [1:0] sid);
            while (mq[s][sid].size() && sq[s][sid].size()) begin
                axi4_item t = mq[s][sid].pop_front();
                axi4_item u = sq[s][sid].pop_front();
                bit ok = t.dir == u.dir && t.addr == u.addr && t.len == u.len && t.size == u.size &&
                         t.burst == u.burst && t.resp.size() == u.resp.size();
                if (ok) foreach (t.resp[i]) if (t.resp[i] != u.resp[i]) ok = 0;
                if (ok && t.dir == AXI_WRITE) begin
                    if (t.data.size() != u.data.size()) ok = 0;
                    else foreach (t.data[i]) if (t.data[i] != u.data[i] || t.strb[i] != u.strb[i]) ok = 0;
                end
                if (ok && t.dir == AXI_READ) foreach (t.data[i]) if (t.data[i] != u.data[i]) ok = 0;
                if (!ok) bad($sformatf("master side and slave %0d side differ (slave side: %s)", s, u.convert2string()), t);
                else n_matched++;
            end
        endfunction

        function void write_q0(axi4_item t); outq[0][t.dir == AXI_WRITE][t.id[0]].push_back(t); endfunction
        function void write_q1(axi4_item t); outq[1][t.dir == AXI_WRITE][t.id[0]].push_back(t); endfunction
        longint unsigned n_seen;                      // completed transactions seen on any port (watchdog)
        function void write_m0(axi4_item t); n_seen++; from_master(0, t); endfunction
        function void write_m1(axi4_item t); n_seen++; from_master(1, t); endfunction
        function void write_s0(axi4_item u); n_seen++; from_slave(0, u); endfunction
        function void write_s1(axi4_item u); n_seen++; from_slave(1, u); endfunction

        function void check_phase(uvm_phase phase);
            for (int s = 0; s < 2; s++) for (int i = 0; i < 4; i++)
                if (mq[s][i].size() || sq[s][i].size())
                    `uvm_error("XBAR_SB", $sformatf("slave %0d ID %0d: %0d master-side and %0d slave-side transactions unmatched",
                                                    s, i, mq[s][i].size(), sq[s][i].size()))
        endfunction

        function void report_phase(uvm_phase phase);
            $display("XBARSTATS matched=%0d decerr=%0d mismatches=%0d misrouted=%0d order_errors=%0d m0_s0=%0d m0_s1=%0d m1_s0=%0d m1_s1=%0d",
                     n_matched, n_decerr, n_mismatch, n_misroute, n_order_err, n_routed[0][0], n_routed[0][1],
                     n_routed[1][0], n_routed[1][1]);
        endfunction
    endclass

    `uvm_analysis_imp_decl(_c0)
    `uvm_analysis_imp_decl(_c1)

    // Crossbar functional coverage (cov_bins: merged over the suite by sdram_ctrl's coverage_report.py):
    //   route     every master x {slave 0, slave 1, unmapped} x read / write                    (12)
    //   contend   both masters asking for one slave's AW, and its AR, in the same cycle          (4)
    //   id_stall  a request held by the same-ID ordering rule, per master and direction         (4)
    //   w_first   W presented before its AW, per master                                         (2)
    //   misc      a master's W routing FIFO full; an R grant held while another slave had R for that
    //             master; B from both slaves for one master in one cycle                        (3)
    // The routes come from the master-side monitors; the rest from a probe of the crossbar's internals
    // (tb_xbar), used for coverage only.
    class xbar_cov extends uvm_component;
        virtual xbar_probe_if vif;
        uvm_analysis_imp_c0 #(axi4_item, xbar_cov) c0_imp;
        uvm_analysis_imp_c1 #(axi4_item, xbar_cov) c1_imp;
        cov_bins cb;
        static const string TGT[3] = '{"s0", "s1", "unmapped"};
        `uvm_component_utils(xbar_cov)
        function new(string name, uvm_component parent);
            super.new(name, parent);
            c0_imp = new("c0_imp", this); c1_imp = new("c1_imp", this);
        endfunction
        function void build_phase(uvm_phase phase);
            if (!uvm_config_db #(virtual xbar_probe_if)::get(this, "", "vif", vif)) `uvm_fatal("NOVIF", "probe")
            cb = new("xbar");
            for (int m = 0; m < 2; m++) begin
                foreach (TGT[t]) begin
                    cb.define($sformatf("route_m%0d_%s_rd", m, TGT[t]));
                    cb.define($sformatf("route_m%0d_%s_wr", m, TGT[t]));
                end
                cb.define($sformatf("id_stall_aw_m%0d", m)); cb.define($sformatf("id_stall_ar_m%0d", m));
                cb.define($sformatf("w_first_m%0d", m));
            end
            for (int t = 0; t < 2; t++) begin
                cb.define($sformatf("contend_aw_s%0d", t)); cb.define($sformatf("contend_ar_s%0d", t));
            end
            cb.define("w_route_fifo_full"); cb.define("r_grant_held_other_waiting"); cb.define("b_both_slaves");
        endfunction
        function void route(int m, axi4_item t);
            string d;
            if (t.dir == AXI_WRITE) d = "wr"; else d = "rd";
            cb.hit($sformatf("route_m%0d_%s_%s", m, TGT[target(t.addr)], d));
        endfunction
        function void write_c0(axi4_item t); route(0, t); endfunction
        function void write_c1(axi4_item t); route(1, t); endfunction
        task run_phase(uvm_phase phase);
            forever begin
                @(posedge vif.clk);
                for (int t = 0; t < 2; t++) begin
                    if (vif.aw_contend[t]) cb.hit($sformatf("contend_aw_s%0d", t));
                    if (vif.ar_contend[t]) cb.hit($sformatf("contend_ar_s%0d", t));
                end
                for (int m = 0; m < 2; m++) begin
                    if (vif.aw_stall[m]) cb.hit($sformatf("id_stall_aw_m%0d", m));
                    if (vif.ar_stall[m]) cb.hit($sformatf("id_stall_ar_m%0d", m));
                    if (vif.w_first[m]) cb.hit($sformatf("w_first_m%0d", m));
                end
                if (vif.wq_full) cb.hit("w_route_fifo_full");
                if (vif.r_held_other) cb.hit("r_grant_held_other_waiting");
                if (vif.b_both) cb.hit("b_both_slaves");
            end
        endtask
        function void report_phase(uvm_phase phase);
            cb.dump();
        endfunction
    endclass

    class xbar_env extends uvm_env;
        axi4_agent m_agt [2];
        axi4_agent s_agt [2];
        axi4_cfg m_cfg [2];
        axi4_cfg s_cfg [2];
        xbar_route_sb sb;
        xbar_cov cov;
        `uvm_component_utils(xbar_env)
        function new(string name, uvm_component parent);
            super.new(name, parent);
        endfunction
        function void build_phase(uvm_phase phase);
            for (int i = 0; i < 2; i++) begin
                if (!uvm_config_db #(axi4_cfg)::get(this, "", $sformatf("m_cfg%0d", i), m_cfg[i])) `uvm_fatal("NOCFG", "m_cfg")
                if (!uvm_config_db #(axi4_cfg)::get(this, "", $sformatf("s_cfg%0d", i), s_cfg[i])) `uvm_fatal("NOCFG", "s_cfg")
                uvm_config_db #(axi4_cfg)::set(this, $sformatf("m%0d", i), "cfg", m_cfg[i]);
                uvm_config_db #(axi4_cfg)::set(this, $sformatf("s%0d", i), "cfg", s_cfg[i]);
                m_agt[i] = axi4_agent::type_id::create($sformatf("m%0d", i), this);
                s_agt[i] = axi4_agent::type_id::create($sformatf("s%0d", i), this);
            end
            sb = xbar_route_sb::type_id::create("sb", this);
            cov = xbar_cov::type_id::create("cov", this);
        endfunction
        function void connect_phase(uvm_phase phase);
            m_agt[0].mon.ap_done.connect(cov.c0_imp);
            m_agt[1].mon.ap_done.connect(cov.c1_imp);
            m_agt[0].mon.ap_req.connect(sb.q0_imp);
            m_agt[1].mon.ap_req.connect(sb.q1_imp);
            m_agt[0].mon.ap_done.connect(sb.m0_imp);
            m_agt[1].mon.ap_done.connect(sb.m1_imp);
            s_agt[0].mon.ap_done.connect(sb.s0_imp);
            s_agt[1].mon.ap_done.connect(sb.s1_imp);
        endfunction
    endclass

    // Random bursts, each to one of the two slave windows or (pct_unmapped) to an unmapped address.
    class xbar_mix_seq extends axi4_base_seq;
        int unsigned pct_s1 = 50, pct_unmapped = 5;
        int only = -1;                                   // >= 0: every burst to that slave
        bit alternate = 0;                               // ID 0 alternating between the slaves
        `uvm_object_utils(xbar_mix_seq)
        function new(string name = "xbar_mix_seq");
            super.new(name);
        endfunction
        task body();
            init_rng();
            for (int k = 0; k < int'(n); k++) begin
                int s;
                bit [31:0] a, wbase, wspan;
                axi4_item t;
                if (only >= 0) s = only;
                else if (alternate) s = k % 2;
                else if (rng.chance(pct_unmapped, 100)) s = 2;
                else s = rng.chance(pct_s1, 100) ? 1 : 0;
                case (s)
                    0: begin wbase = S0_BASE; wspan = S0_SIZE; end
                    1: begin wbase = S1_BASE; wspan = 32'h0001_0000; end         // 64 KB of the SDRAM window
                    default: begin wbase = 32'h7000_0000; wspan = 32'h0001_0000; end
                endcase
                base = wbase; span = wspan;
                a = wbase + 4 * rng.range(0, wspan / 4 - 1);
                t = make(rng.chance(1, 2) ? AXI_WRITE : AXI_READ, clip(a, rand_len()), a);
                if (alternate) t.id = 0;
                t.src = $sformatf("to_s%0d", s);
                send(t);
            end
        endtask
    endclass

    class xbar_base_test extends uvm_test;
        xbar_env env;
        axi4_cfg m_cfg [2];
        axi4_cfg s_cfg [2];
        longint unsigned seed = 1;
        int unsigned scale = 1;
        `uvm_component_utils(xbar_base_test)
        function new(string name, uvm_component parent);
            super.new(name, parent);
        endfunction
        virtual function void tune();
        endfunction
        function void build_phase(uvm_phase phase);
            int s;
            if ($value$plusargs("seed=%d", s)) seed = s;
            if (!$value$plusargs("scale=%d", scale)) scale = 1;
            for (int i = 0; i < 2; i++) begin
                m_cfg[i] = axi4_cfg::type_id::create($sformatf("m_cfg%0d", i));
                m_cfg[i].seed = seed * 4 + i;
                m_cfg[i].id_bits = 1;                    // the SoC's masters use one ID bit (axi4_xbar ID_W)
                m_cfg[i].max_outstanding = 8;
                m_cfg[i].allow_decerr = 1;               // the crossbar's default slave answers unmapped bursts
                s_cfg[i] = axi4_cfg::type_id::create($sformatf("s_cfg%0d", i));
                s_cfg[i].seed = seed * 4 + 2 + i;
                s_cfg[i].is_master = 0;
                s_cfg[i].id_bits = 2;
                s_cfg[i].slave_slverr_pct = 5;           // SLVERR must come back to the right master unchanged
                s_cfg[i].slave_base = i ? S1_BASE : S0_BASE;
                s_cfg[i].slave_size = i ? S1_SIZE : S0_SIZE;
            end
            tune();
            for (int i = 0; i < 2; i++) begin
                uvm_config_db #(axi4_cfg)::set(this, "env", $sformatf("m_cfg%0d", i), m_cfg[i]);
                uvm_config_db #(axi4_cfg)::set(this, "env", $sformatf("s_cfg%0d", i), s_cfg[i]);
            end
            env = xbar_env::type_id::create("env", this);
        endfunction
        virtual task traffic(int m, xbar_mix_seq q);
        endtask
        task run_phase(uvm_phase phase);
            xbar_mix_seq q [2];
            phase.raise_objection(this);
            for (int i = 0; i < 2; i++) begin
                q[i] = xbar_mix_seq::type_id::create($sformatf("mix%0d", i));
                q[i].seed = seed * 4 + i; q[i].id_bits = 1; q[i].n = 300 * scale;
                traffic(i, q[i]);
            end
            fork watchdog(); join_none
            fork q[0].start(env.m_agt[0].sqr); q[1].start(env.m_agt[1].sqr); join
            while (!env.m_agt[0].mdrv.idle() || !env.m_agt[1].mdrv.idle()) @(posedge env.m_agt[0].mdrv.vif.clk);
            repeat (50) @(posedge env.m_agt[0].mdrv.vif.clk);
            phase.drop_objection(this);
        endtask

        // A hang (a planted bug can leave a master waiting forever for a response routed elsewhere) ends the
        // run with an error after STALL_CYCLES without any completed transaction, instead of running into the
        // regression's wall-clock limit (where it would count as a crash, not a detection).
        localparam int STALL_CYCLES = 20000;
        task watchdog();
            longint unsigned last = 0;
            forever begin
                repeat (STALL_CYCLES) @(posedge env.m_agt[0].mdrv.vif.clk);
                if ((!env.m_agt[0].mdrv.idle() || !env.m_agt[1].mdrv.idle()) && env.sb.n_seen == last)
                    `uvm_fatal("STALL", $sformatf("no AXI transaction completed for %0d cycles (%0d seen)",
                                                   STALL_CYCLES, env.sb.n_seen))
                last = env.sb.n_seen;
            end
        endtask
    endclass

    class xbar_rand_test extends xbar_base_test;
        `uvm_component_utils(xbar_rand_test)
        function new(string name, uvm_component parent);
            super.new(name, parent);
        endfunction
    endclass

    // both masters on one slave, no delays: the arbiters and their fairness assertions are busy all the time
    class xbar_contend_test extends xbar_base_test;
        `uvm_component_utils(xbar_contend_test)
        function new(string name, uvm_component parent);
            super.new(name, parent);
        endfunction
        virtual function void tune();
            for (int i = 0; i < 2; i++) begin
                m_cfg[i].valid_delay_w = '{1, 0, 0};
                m_cfg[i].ready_delay_w = '{1, 0, 0};
                m_cfg[i].max_outstanding = 16;
            end
        endfunction
        virtual task traffic(int m, xbar_mix_seq q);
            q.only = int'(seed % 2);
        endtask
    endclass

    // each master sends ID 0 alternately to the two slaves: the same-ID ordering stall must hold the second
    // request until the first completes, so responses with one ID never overtake each other
    class xbar_order_test extends xbar_base_test;
        `uvm_component_utils(xbar_order_test)
        function new(string name, uvm_component parent);
            super.new(name, parent);
        endfunction
        virtual function void tune();
            for (int i = 0; i < 2; i++) begin
                m_cfg[i].max_outstanding = 8;
                s_cfg[i].slave_lat_min = 1;
                s_cfg[i].slave_lat_max = 40;            // slow, uneven slaves: an overtake would be likely
            end
        endfunction
        virtual task traffic(int m, xbar_mix_seq q);
            q.alternate = 1;
        endtask
    endclass
endpackage
