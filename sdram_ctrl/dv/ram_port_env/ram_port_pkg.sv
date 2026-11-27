// ram_port_pkg: environment and tests that validate the AXI4 VIP on axi4_ram_port.
`timescale 1ns/1ps
package ram_port_pkg;
    import uvm_pkg::*;
    `include "uvm_macros.svh"
    import vip_common_pkg::*;
    import axi4_pkg::*;
    import axi_sb_pkg::*;

    class ram_port_env extends uvm_env;
        axi4_agent agt;
        axi_mem_sb sb;
        axi4_cfg cfg;
        `uvm_component_utils(ram_port_env)
        function new(string name, uvm_component parent);
            super.new(name, parent);
        endfunction
        function void build_phase(uvm_phase phase);
            if (!uvm_config_db #(axi4_cfg)::get(this, "", "cfg", cfg)) `uvm_fatal("NOCFG", "env cfg")
            uvm_config_db #(axi4_cfg)::set(this, "agt", "cfg", cfg);
            agt = axi4_agent::type_id::create("agt", this);
            sb = axi_mem_sb::type_id::create("sb", this);
            sb.base = 32'h0001_0000;
            sb.size = 32'h4000;
            sb.order_mode = "accept";        // one burst at a time: acceptance order (axi4_ram_port header)
            sb.unknown_is_zero = 1;          // the bench's RAM model starts at zero
        endfunction
        function void connect_phase(uvm_phase phase);
            agt.mon.ap_req.connect(sb.req_imp);
            agt.mon.ap_done.connect(sb.done_imp);
        endfunction
    endclass

    // Mixed random traffic, DMA-like streams, CPU-like words and error bursts, all at once.
    class ram_port_test extends uvm_test;
        ram_port_env env;
        axi4_cfg cfg;
        longint unsigned seed;
        int unsigned scale = 1;
        `uvm_component_utils(ram_port_test)
        function new(string name, uvm_component parent);
            super.new(name, parent);
        endfunction
        function void build_phase(uvm_phase phase);
            int s;
            cfg = axi4_cfg::type_id::create("cfg");
            if ($value$plusargs("seed=%d", s)) cfg.seed = s;
            if (!$value$plusargs("scale=%d", scale)) scale = 1;
            seed = cfg.seed;
            cfg.id_bits = 2;
            cfg.max_outstanding = 8;
            uvm_config_db #(axi4_cfg)::set(this, "env", "cfg", cfg);
            env = ram_port_env::type_id::create("env", this);
        endfunction
        task run_phase(uvm_phase phase);
            axi4_rand_seq r = axi4_rand_seq::type_id::create("rand");
            axi4_stream_seq s = axi4_stream_seq::type_id::create("stream");
            axi4_word_seq w = axi4_word_seq::type_id::create("word");
            axi4_err_seq e = axi4_err_seq::type_id::create("err");
            phase.raise_objection(this);
            r.seed = seed; r.base = 32'h0001_0000; r.span = 32'h4000; r.n = 200 * scale; r.id_bits = 2; r.name_tag = "rand";
            s.seed = seed; s.base = 32'h0001_2000; s.span = 32'h2000; s.n = 100 * scale; s.id_bits = 2; s.name_tag = "stream";
            w.seed = seed; w.base = 32'h0001_0000; w.span = 32'h4000; w.n = 200 * scale; w.id_bits = 2; w.local_pct = 50;
            w.name_tag = "word";
            e.seed = seed; e.base = 32'h0001_0000; e.span = 32'h4000; e.n = 20 * scale; e.id_bits = 2;
            fork
                r.start(env.agt.sqr);
                s.start(env.agt.sqr);
                w.start(env.agt.sqr);
                e.start(env.agt.sqr);
            join
            while (!env.agt.mdrv.idle()) @(posedge env.agt.mdrv.vif.clk);
            repeat (50) @(posedge env.agt.mdrv.vif.clk);
            phase.drop_objection(this);
        endtask
    endclass
endpackage
