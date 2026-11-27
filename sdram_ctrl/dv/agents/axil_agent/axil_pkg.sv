// axil_pkg: AXI4-Lite master agent and the RAL adapter (written from the AXI4-Lite specification).
//
// The master issues one access at a time (registers are accessed by firmware one at a time) with
// random VALID delays; AW and W are offered together but their handshakes are taken independently,
// as AXI4-Lite allows. The monitor publishes every completed access; the RAL predictor uses it.
`timescale 1ns/1ps
package axil_pkg;
    import uvm_pkg::*;
    `include "uvm_macros.svh"
    import vip_common_pkg::*;

    class axil_item extends uvm_sequence_item;
        bit        write;
        bit [31:0] addr;
        bit [31:0] data;
        bit [3:0]  strb = 4'hF;
        bit [1:0]  resp;
        `uvm_object_utils(axil_item)
        function new(string name = "axil_item");
            super.new(name);
        endfunction
        function string convert2string();
            return $sformatf("%s %08h data %08h strb %h resp %0d", write ? "WR" : "RD", addr, data, strb, resp);
        endfunction
    endclass

    class axil_driver extends uvm_driver #(axil_item);
        virtual axil_if vif;
        vip_rng rng;
        longint unsigned seed = 1;
        `uvm_component_utils(axil_driver)
        function new(string name, uvm_component parent);
            super.new(name, parent);
        endfunction
        function void build_phase(uvm_phase phase);
            if (!uvm_config_db #(virtual axil_if)::get(this, "", "vif", vif)) `uvm_fatal("NOVIF", "axil vif")
            void'(uvm_config_db #(longint unsigned)::get(this, "", "seed", seed));
            rng = new(vip_rng::seed_for(seed, get_full_name()));
        endfunction
        task run_phase(uvm_phase phase);
            vif.awvalid <= 0; vif.wvalid <= 0; vif.bready <= 0; vif.arvalid <= 0; vif.rready <= 0;
            @(posedge vif.clk iff vif.rst_n);
            forever begin
                axil_item t;
                seq_item_port.get_next_item(t);
                repeat (rng.pick('{6, 3, 1})) @(posedge vif.clk);
                if (t.write) do_write(t); else do_read(t);
                seq_item_port.item_done();
            end
        endtask
        task do_write(axil_item t);
            bit aw_done = 0, w_done = 0;
            vif.awaddr <= t.addr; vif.awvalid <= 1;
            vif.wdata <= t.data; vif.wstrb <= t.strb; vif.wvalid <= 1;
            vif.bready <= 1;
            while (!(aw_done && w_done)) begin
                @(posedge vif.clk);
                if (vif.awvalid && vif.awready) begin aw_done = 1; vif.awvalid <= 0; end
                if (vif.wvalid && vif.wready) begin w_done = 1; vif.wvalid <= 0; end
            end
            do @(posedge vif.clk); while (!vif.bvalid);
            t.resp = vif.bresp;
            vif.bready <= 0;
        endtask
        task do_read(axil_item t);
            vif.araddr <= t.addr; vif.arvalid <= 1; vif.rready <= 1;
            do @(posedge vif.clk); while (!vif.arready);
            vif.arvalid <= 0;
            while (!vif.rvalid) @(posedge vif.clk);
            t.data = vif.rdata; t.resp = vif.rresp;
            @(posedge vif.clk);
            vif.rready <= 0;
        endtask
    endclass

    class axil_monitor extends uvm_monitor;
        virtual axil_if vif;
        uvm_analysis_port #(axil_item) ap;
        bit [31:0] aw_q[$], w_q[$], ar_q[$];
        bit [3:0] s_q[$];
        int unsigned n_wr, n_rd;
        `uvm_component_utils(axil_monitor)
        function new(string name, uvm_component parent);
            super.new(name, parent);
            ap = new("ap", this);
        endfunction
        function void build_phase(uvm_phase phase);
            if (!uvm_config_db #(virtual axil_if)::get(this, "", "vif", vif)) `uvm_fatal("NOVIF", "axil vif")
        endfunction
        function void on_b();
            axil_item t = axil_item::type_id::create("mon");
            t.write = 1; t.addr = aw_q.pop_front(); t.data = w_q.pop_front(); t.strb = s_q.pop_front(); t.resp = vif.bresp;
            n_wr++;
            ap.write(t);
        endfunction
        function void on_r();
            axil_item t = axil_item::type_id::create("mon");
            t.write = 0; t.addr = ar_q.pop_front(); t.data = vif.rdata; t.resp = vif.rresp;
            n_rd++;
            ap.write(t);
        endfunction
        task run_phase(uvm_phase phase);
            forever begin
                @(posedge vif.clk);
                if (!vif.rst_n) continue;
                if (vif.awvalid && vif.awready) aw_q.push_back(vif.awaddr);
                if (vif.wvalid && vif.wready) begin w_q.push_back(vif.wdata); s_q.push_back(vif.wstrb); end
                if (vif.bvalid && vif.bready) on_b();
                if (vif.arvalid && vif.arready) ar_q.push_back(vif.araddr);
                if (vif.rvalid && vif.rready) on_r();
            end
        endtask
    endclass

    class axil_agent extends uvm_agent;
        uvm_sequencer #(axil_item) sqr;
        axil_driver drv;
        axil_monitor mon;
        `uvm_component_utils(axil_agent)
        function new(string name, uvm_component parent);
            super.new(name, parent);
        endfunction
        function void build_phase(uvm_phase phase);
            mon = axil_monitor::type_id::create("mon", this);
            sqr = uvm_sequencer#(axil_item)::type_id::create("sqr", this);
            drv = axil_driver::type_id::create("drv", this);
        endfunction
        function void connect_phase(uvm_phase phase);
            drv.seq_item_port.connect(sqr.seq_item_export);
        endfunction
    endclass

    // RAL adapter: register operations <-> AXI4-Lite accesses (the driver fills read data in place).
    class axil_reg_adapter extends uvm_reg_adapter;
        `uvm_object_utils(axil_reg_adapter)
        function new(string name = "axil_reg_adapter");
            super.new(name);
            provides_responses = 0;
            supports_byte_enable = 0;
        endfunction
        virtual function uvm_sequence_item reg2bus(const ref uvm_reg_bus_op rw);
            axil_item t = axil_item::type_id::create("ral");
            t.write = rw.kind == UVM_WRITE;
            t.addr = rw.addr;
            t.data = rw.data;
            return t;
        endfunction
        virtual function void bus2reg(uvm_sequence_item bus_item, ref uvm_reg_bus_op rw);
            axil_item t;
            if (!$cast(t, bus_item)) `uvm_fatal("CAST", "not an axil_item")
            rw.kind = t.write ? UVM_WRITE : UVM_READ;
            rw.addr = t.addr;
            rw.data = t.data;
            rw.status = t.resp == 2'b00 ? UVM_IS_OK : UVM_NOT_OK;
        endfunction
    endclass
endpackage
