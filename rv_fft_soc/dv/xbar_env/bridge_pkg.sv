// bridge_pkg: UVM test of axil2axi4 (rv_fft_soc v2.2, Project 7 Phase 9) with sdram_ctrl's VIP: the AXI4-Lite
// master agent drives the bridge, a reactive AXI4 slave agent answers it.
//
// The checker pairs every AXI4-Lite access (axil monitor) with the AXI4 transaction the bridge made of it
// (axi4 slave-side monitor), in order per direction, and requires: exactly one burst per access, of one
// 4-byte INCR beat with ID 0; the same address, write data and strobes; the slave's response passed back
// unchanged (OKAY, SLVERR injected by a callback, DECERR from the slave outside its window) and, for reads,
// the slave's data. Protocol checkers sit on both sides (tb_bridge).
`timescale 1ns/1ps
package bridge_pkg;
    import uvm_pkg::*;
    `include "uvm_macros.svh"
    import vip_common_pkg::*;
    import axi4_pkg::*;
    import axil_pkg::*;

    // the slave answers SLVERR for some bursts (as sdram_ctrl does for an illegal or out-of-range burst)
    class slverr_cb extends axi4_slave_cb;
        vip_rng rng;
        int unsigned n_injected;
        `uvm_object_utils(slverr_cb)
        function new(string name = "slverr_cb");
            super.new(name);
            rng = new(vip_rng::seed_for(7, name));
        endfunction
        virtual function void pre_resp(axi4_slave_driver drv, axi4_item t);
            if (t.resp.size() && t.resp[0] == AXI_OKAY && rng.chance(1, 10)) begin
                foreach (t.resp[i]) t.resp[i] = AXI_SLVERR;
                n_injected++;
            end
        endfunction
    endclass

    `uvm_analysis_imp_decl(_lite)
    `uvm_analysis_imp_decl(_full)

    class bridge_sb extends uvm_component;
        uvm_analysis_imp_lite #(axil_item, bridge_sb) lite_imp;
        uvm_analysis_imp_full #(axi4_item, bridge_sb) full_imp;
        axil_item lq [2][$];                             // [read 0 / write 1]
        axi4_item fq [2][$];
        longint unsigned n_ok, n_bad, n_slverr, n_decerr;
        longint unsigned n_seen;                         // completed accesses seen on either side (watchdog)
        `uvm_component_utils(bridge_sb)
        function new(string name, uvm_component parent);
            super.new(name, parent);
            lite_imp = new("lite_imp", this);
            full_imp = new("full_imp", this);
        endfunction
        function void write_lite(axil_item t); n_seen++; lq[t.write].push_back(t); match(t.write); endfunction
        function void write_full(axi4_item u); n_seen++; fq[u.dir == AXI_WRITE].push_back(u); match(u.dir == AXI_WRITE); endfunction
        function void match(int d);
            while (lq[d].size() && fq[d].size()) begin
                axil_item t = lq[d].pop_front();
                axi4_item u = fq[d].pop_front();
                bit ok = u.len == 0 && u.size == 3'd2 && u.burst == AXI_INCR && u.id == 0 && u.addr == t.addr &&
                         u.resp.size() == 1 && t.resp == 2'(u.resp[0]);
                if (ok && d == 1) ok = u.data[0] == t.data && u.strb[0] == t.strb;
                if (ok && d == 0) ok = u.data[0] == t.data;
                if (ok) begin
                    n_ok++;
                    if (u.resp[0] == AXI_SLVERR) n_slverr++;
                    if (u.resp[0] == AXI_DECERR) n_decerr++;
                end else begin
                    n_bad++;
                    if (n_bad <= 20) `uvm_error("BRIDGE_SB", {"AXI4-Lite ", t.convert2string(), " became AXI4 ", u.convert2string()})
                end
            end
        endfunction
        function void check_phase(uvm_phase phase);
            for (int d = 0; d < 2; d++) if (lq[d].size() || fq[d].size())
                `uvm_error("BRIDGE_SB", $sformatf("%s: %0d AXI4-Lite and %0d AXI4 accesses unmatched", d ? "writes" : "reads",
                                                  lq[d].size(), fq[d].size()))
        endfunction
        function void report_phase(uvm_phase phase);
            $display("BRIDGESTATS matched=%0d mismatches=%0d slverr=%0d decerr=%0d", n_ok, n_bad, n_slverr, n_decerr);
        endfunction
    endclass

    class bridge_seq extends uvm_sequence #(axil_item);
        int unsigned n = 400;
        longint unsigned seed = 1;
        `uvm_object_utils(bridge_seq)
        function new(string name = "bridge_seq");
            super.new(name);
        endfunction
        task body();
            vip_rng rng = new(vip_rng::seed_for(seed, get_full_name()));
            repeat (n) begin
                axil_item t = axil_item::type_id::create("t");
                t.write = rng.chance(1, 2);
                // mostly inside the slave's window; some outside (the slave answers DECERR)
                t.addr = (rng.chance(1, 10) ? 32'hA000_0000 : 32'h9000_0000) + 4 * rng.range(0, 4095);
                t.data = rng.next32();
                t.strb = rng.chance(3, 4) ? 4'hF : 4'(rng.range(0, 15));
                start_item(t);
                finish_item(t);
            end
        endtask
    endclass

    class bridge_test extends uvm_test;
        axil_agent lagt;
        axi4_agent sagt;
        axi4_cfg scfg;
        bridge_sb sb;
        slverr_cb cb;
        longint unsigned seed = 1;
        `uvm_component_utils(bridge_test)
        function new(string name, uvm_component parent);
            super.new(name, parent);
        endfunction
        function void build_phase(uvm_phase phase);
            int s;
            if ($value$plusargs("seed=%d", s)) seed = s;
            uvm_config_db #(longint unsigned)::set(this, "lagt.drv", "seed", seed);
            lagt = axil_agent::type_id::create("lagt", this);
            scfg = axi4_cfg::type_id::create("scfg");
            scfg.seed = seed + 100; scfg.is_master = 0; scfg.id_bits = 1;
            scfg.slave_base = 32'h9000_0000; scfg.slave_size = 32'h1000_0000;
            scfg.allow_decerr = 1;                       // the slave answers DECERR outside its window
            scfg.id_bits = 0;                            // the bridge always uses ID 0
            scfg.cov_max_beats = 1; scfg.cov_max_out = 0;
            scfg.cov_limit_why = "axil2axi4 makes single-beat bursts, one at a time";
            uvm_config_db #(axi4_cfg)::set(this, "sagt", "cfg", scfg);
            sagt = axi4_agent::type_id::create("sagt", this);
            sb = bridge_sb::type_id::create("sb", this);
        endfunction
        function void connect_phase(uvm_phase phase);
            lagt.mon.ap.connect(sb.lite_imp);
            sagt.mon.ap_done.connect(sb.full_imp);
            cb = slverr_cb::type_id::create("cb");
            uvm_callbacks #(axi4_slave_driver, axi4_slave_cb)::add(sagt.sdrv, cb);
        endfunction
        task run_phase(uvm_phase phase);
            bridge_seq q = bridge_seq::type_id::create("q");
            phase.raise_objection(this);
            q.seed = seed;
            fork watchdog(); join_none
            q.start(lagt.sqr);
            repeat (100) @(posedge lagt.drv.vif.clk);
            phase.drop_objection(this);
        endtask

        // a hang ends the run with an error instead of running into the regression's wall-clock limit
        localparam int STALL_CYCLES = 20000;
        task watchdog();
            longint unsigned last = 0;
            forever begin
                repeat (STALL_CYCLES) @(posedge lagt.drv.vif.clk);
                if (sb.n_seen == last) `uvm_fatal("STALL", $sformatf("no access completed for %0d cycles", STALL_CYCLES))
                last = sb.n_seen;
            end
        endtask
    endclass
endpackage
