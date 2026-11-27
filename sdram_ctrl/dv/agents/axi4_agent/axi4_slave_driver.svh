// axi4_slave_driver: a reactive, memory-backed AXI4 slave (written from the AXI4 spec).
//
// Used where the DUT is a master or an interconnect (the crossbar environment). It accepts
// AW, W and AR with random READY delays, keeps a byte memory, and answers after a random
// latency. Same-ID responses stay in order; with cfg.slave_r_ooo, reads with different IDs
// may finish in any order and their R beats are never interleaved within a burst.
// Responses: OKAY; DECERR outside [slave_base, slave_base + slave_size); SLVERR for a random
// cfg.slave_slverr_pct per cent of bursts (as a slave such as sdram_ctrl may answer) and for FIXED,
// WRAP or narrow bursts. A callback (axi4_slave_cb) may change any response before it is sent,
// which is how the error-path tests inject faults without a second slave model (factory or
// callback, docs/uvm_architecture.md).
typedef class axi4_slave_driver;

class axi4_slave_cb extends uvm_callback;
    `uvm_object_utils(axi4_slave_cb)
    function new(string name = "axi4_slave_cb");
        super.new(name);
    endfunction
    // Called once per burst before its response; may modify t.resp.
    virtual function void pre_resp(axi4_slave_driver drv, axi4_item t);
    endfunction
endclass

class axi4_slave_driver extends uvm_driver #(axi4_item);
    virtual axi4_if vif;
    axi4_cfg cfg;
    vip_rng rng;
    bit [7:0] mem[bit [31:0]];
    axi4_item aw_pend[$];               // AW accepted, waiting for W data
    axi4_item b_pend[$];                // write complete, B scheduled at .t_first
    axi4_item r_pend[$];                // read accepted, R scheduled from .t_first
    int unsigned n_reads, n_writes;

    `uvm_component_utils(axi4_slave_driver)
    `uvm_register_cb(axi4_slave_driver, axi4_slave_cb)

    function new(string name, uvm_component parent);
        super.new(name, parent);
    endfunction

    function void build_phase(uvm_phase phase);
        if (!uvm_config_db #(virtual axi4_if)::get(this, "", "vif", vif)) `uvm_fatal("NOVIF", "axi4 vif")
        if (!uvm_config_db #(axi4_cfg)::get(this, "", "cfg", cfg)) `uvm_fatal("NOCFG", "axi4 cfg")
        rng = new(vip_rng::seed_for(cfg.seed, get_full_name()));
    endfunction

    task run_phase(uvm_phase phase);
        vif.awready <= 0; vif.wready <= 0; vif.arready <= 0;
        vif.bvalid <= 0; vif.bid <= 0; vif.bresp <= 0;
        vif.rvalid <= 0; vif.rid <= 0; vif.rdata <= 0; vif.rresp <= 0; vif.rlast <= 0;
        @(posedge vif.clk iff vif.rst_n);
        fork
            aw_thread(); w_thread(); b_thread(); ar_thread(); r_thread();
        join_none
    endtask

    function axi_resp_e resp_for(axi4_item t);
        bit [31:0] last = t.addr + 32'(t.beats() * 4) - 1;
        if (t.addr < cfg.slave_base || last >= cfg.slave_base + cfg.slave_size || last < t.addr) return AXI_DECERR;
        if (t.burst != AXI_INCR || t.size != 3'd2) return AXI_SLVERR;
        // (the generator is drawn only when the option is on, so other benches' random streams are unchanged)
        if (cfg.slave_slverr_pct != 0 && rng.range(0, 99) < int'(cfg.slave_slverr_pct)) return AXI_SLVERR;
        return AXI_OKAY;
    endfunction

    function int unsigned lat();
        return rng.range(cfg.slave_lat_min, cfg.slave_lat_max);
    endfunction

    task aw_thread();
        forever begin
            repeat (cfg.delay(rng, cfg.ready_delay_w)) @(posedge vif.clk);
            vif.awready <= 1;
            @(posedge vif.clk iff vif.awvalid);
            vif.awready <= 0;
            begin
                axi4_item t = axi4_item::type_id::create("s_wr");
                t.dir = AXI_WRITE; t.id = vif.awid; t.addr = vif.awaddr; t.len = vif.awlen;
                t.size = vif.awsize; t.burst = axi_burst_e'(vif.awburst); t.t_req = vif.cycle;
                t.data = new[t.beats()]; t.strb = new[t.beats()]; t.resp = new[1];
                aw_pend.push_back(t);
            end
        end
    endtask

    task w_thread();
        forever begin
            axi4_item t;
            wait (aw_pend.size() > 0);
            t = aw_pend[0];
            for (int i = 0; i < t.beats(); i++) begin
                repeat (cfg.delay(rng, cfg.ready_delay_w)) @(posedge vif.clk);
                vif.wready <= 1;
                @(posedge vif.clk iff vif.wvalid);
                vif.wready <= 0;
                t.data[i] = vif.wdata; t.strb[i] = vif.wstrb;
                if (vif.wlast != (i == t.len))
                    `uvm_error("AXI_WLAST", $sformatf("WLAST %0b on beat %0d of %s", vif.wlast, i, t.convert2string()))
            end
            void'(aw_pend.pop_front());
            t.resp[0] = resp_for(t);
            if (t.resp[0] == AXI_OKAY)
                foreach (t.data[i])
                    for (int b = 0; b < 4; b++)
                        if (t.strb[i][b]) mem[t.beat_addr(i) + b] = t.data[i][8 * b +: 8];
            `uvm_do_callbacks(axi4_slave_driver, axi4_slave_cb, pre_resp(this, t))
            t.t_first = vif.cycle + lat();
            b_pend.push_back(t);
            n_writes++;
        end
    endtask

    task b_thread();
        forever begin
            axi4_item t;
            wait (b_pend.size() > 0);
            t = b_pend[0];
            while (vif.cycle < t.t_first) @(posedge vif.clk);
            vif.bid <= t.id; vif.bresp <= t.resp[0]; vif.bvalid <= 1;
            @(posedge vif.clk iff vif.bready);
            vif.bvalid <= 0;
            void'(b_pend.pop_front());
        end
    endtask

    task ar_thread();
        forever begin
            repeat (cfg.delay(rng, cfg.ready_delay_w)) @(posedge vif.clk);
            vif.arready <= 1;
            @(posedge vif.clk iff vif.arvalid);
            vif.arready <= 0;
            begin
                axi4_item t = axi4_item::type_id::create("s_rd");
                axi_resp_e r;
                t.dir = AXI_READ; t.id = vif.arid; t.addr = vif.araddr; t.len = vif.arlen;
                t.size = vif.arsize; t.burst = axi_burst_e'(vif.arburst); t.t_req = vif.cycle;
                t.data = new[t.beats()]; t.resp = new[t.beats()];
                r = resp_for(t);
                foreach (t.data[i]) begin
                    t.resp[i] = r;
                    t.data[i] = 0;
                    if (r == AXI_OKAY)
                        for (int b = 0; b < 4; b++)
                            t.data[i][8 * b +: 8] = mem.exists(t.beat_addr(i) + b) ? mem[t.beat_addr(i) + b] : 8'h00;
                end
                `uvm_do_callbacks(axi4_slave_driver, axi4_slave_cb, pre_resp(this, t))
                t.t_first = vif.cycle + lat();
                r_pend.push_back(t);
                n_reads++;
            end
        end
    endtask

    task r_thread();
        forever begin
            int k;
            axi4_item t;
            wait (r_pend.size() > 0);
            // choose the next burst: the oldest, or (out of order) any whose ID has no older pending read
            k = 0;
            if (cfg.slave_r_ooo) begin
                int cand[$];
                foreach (r_pend[i]) begin
                    bit older_same = 0;
                    for (int j = 0; j < i; j++) if (r_pend[j].id == r_pend[i].id) older_same = 1;
                    if (!older_same && r_pend[i].t_first <= vif.cycle) cand.push_back(i);
                end
                if (cand.size() > 0) k = cand[rng.range(0, cand.size() - 1)];
            end
            t = r_pend[k];
            while (vif.cycle < t.t_first) @(posedge vif.clk);
            r_pend.delete(k);
            for (int i = 0; i < t.beats(); i++) begin
                vif.rid <= t.id; vif.rdata <= t.data[i]; vif.rresp <= t.resp[i]; vif.rlast <= (i == t.len);
                vif.rvalid <= 1;
                @(posedge vif.clk iff vif.rready);
                vif.rvalid <= 0; vif.rlast <= 0;
                if (i != t.len) repeat (cfg.delay(rng, cfg.valid_delay_w)) @(posedge vif.clk);
            end
        end
    endtask
endclass
