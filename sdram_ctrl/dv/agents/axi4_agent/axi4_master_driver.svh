// axi4_master_driver: drives AXI4 requests with many in flight, written from the AXI4 spec.
//
// Five independent threads (AW, W, AR, R, B), so channels progress as AXI allows:
//  - AW and AR are issued in item order per direction; W beats follow AW order (AXI4 has no
//    write interleaving), and a burst's W may start before its AW (cfg.w_before_aw_pct).
//  - VALID is raised after a random delay class and held until the handshake (AXI: a source may
//    not withdraw VALID); RREADY and BREADY toggle with their own random delays.
//  - Responses are matched by ID: an R beat or a B belongs to the oldest outstanding request with
//    that ID (AXI orders same-ID responses); different IDs may complete in any order.
// item_done() is called as soon as the request is queued; the item's `done` event fires when its
// response is complete, so sequences can either stream requests or wait for each one.
typedef class axi4_master_driver;

class axi4_master_driver extends uvm_driver #(axi4_item);
    virtual axi4_if vif;
    axi4_cfg cfg;
    vip_rng rng;
    axi4_item aw_q[$], w_q[$], ar_q[$];
    axi4_item rd_out[$], wr_out[$];          // outstanding, in issue order
    int unsigned in_flight;
    int unsigned n_reads, n_writes;

    `uvm_component_utils(axi4_master_driver)
    function new(string name, uvm_component parent);
        super.new(name, parent);
    endfunction

    function void build_phase(uvm_phase phase);
        if (!uvm_config_db #(virtual axi4_if)::get(this, "", "vif", vif)) `uvm_fatal("NOVIF", "axi4 vif")
        if (!uvm_config_db #(axi4_cfg)::get(this, "", "cfg", cfg)) `uvm_fatal("NOCFG", "axi4 cfg")
        rng = new(vip_rng::seed_for(cfg.seed, get_full_name()));
    endfunction

    task reset_signals();
        vif.awvalid <= 0; vif.wvalid <= 0; vif.arvalid <= 0; vif.rready <= 0; vif.bready <= 0;
        vif.awid <= 0; vif.awaddr <= 0; vif.awlen <= 0; vif.awsize <= 0; vif.awburst <= 0;
        vif.wdata <= 0; vif.wstrb <= 0; vif.wlast <= 0;
        vif.arid <= 0; vif.araddr <= 0; vif.arlen <= 0; vif.arsize <= 0; vif.arburst <= 0;
    endtask

    task run_phase(uvm_phase phase);
        reset_signals();
        @(posedge vif.clk iff vif.rst_n);
        fork
            get_items();
            aw_thread();
            w_thread();
            ar_thread();
            r_thread();
            b_thread();
        join_none
    endtask

    task get_items();
        forever begin
            axi4_item t;
            wait (in_flight < cfg.max_outstanding);
            seq_item_port.get_next_item(t);
            in_flight++;
            t.resp = new[t.dir == AXI_READ ? t.beats() : 1];
            if (t.dir == AXI_READ) begin
                t.data = new[t.beats()];
                ar_q.push_back(t);
            end else begin
                aw_q.push_back(t);
                w_q.push_back(t);
            end
            seq_item_port.item_done();
        end
    endtask

    task wait_cycles(int unsigned n);
        repeat (n) @(posedge vif.clk);
    endtask

    task aw_thread();
        forever begin
            axi4_item t;
            wait (aw_q.size() > 0);
            t = aw_q.pop_front();
            wait_cycles(cfg.delay(rng, cfg.valid_delay_w));
            vif.awid <= t.id; vif.awaddr <= t.addr; vif.awlen <= t.len; vif.awsize <= t.size;
            vif.awburst <= t.burst; vif.awvalid <= 1;
            @(posedge vif.clk iff vif.awready);
            vif.awvalid <= 0;
            t.t_req = vif.cycle;
            wr_out.push_back(t);
        end
    endtask

    task w_thread();
        forever begin
            axi4_item t;
            wait (w_q.size() > 0);
            t = w_q[0];
            // W normally waits for its own AW to be sent; sometimes it leads (AXI allows either)
            if (!rng.chance(cfg.w_before_aw_pct, 100)) wait (t.t_req != 0 || aw_q.size() == 0 || aw_q[0] != t);
            for (int i = 0; i < t.beats(); i++) begin
                wait_cycles(cfg.delay(rng, cfg.valid_delay_w));
                vif.wdata <= t.data[i]; vif.wstrb <= t.strb[i]; vif.wlast <= (i == t.len); vif.wvalid <= 1;
                @(posedge vif.clk iff vif.wready);
                vif.wvalid <= 0; vif.wlast <= 0;
            end
            void'(w_q.pop_front());
        end
    endtask

    task ar_thread();
        forever begin
            axi4_item t;
            wait (ar_q.size() > 0);
            t = ar_q.pop_front();
            wait_cycles(cfg.delay(rng, cfg.valid_delay_w));
            vif.arid <= t.id; vif.araddr <= t.addr; vif.arlen <= t.len; vif.arsize <= t.size;
            vif.arburst <= t.burst; vif.arvalid <= 1;
            rd_out.push_back(t);                 // before the handshake: R cannot come earlier anyway
            @(posedge vif.clk iff vif.arready);
            vif.arvalid <= 0;
            t.t_req = vif.cycle;
        end
    endtask

    task r_thread();
        int beat[axi4_item];
        forever begin
            vif.rready <= 0;
            wait_cycles(cfg.delay(rng, cfg.ready_delay_w));
            vif.rready <= 1;
            @(posedge vif.clk iff vif.rvalid);
            begin
                int k = -1;
                axi4_item t;
                foreach (rd_out[i]) if (rd_out[i].id == vif.rid && rd_out[i].t_req != 0) begin k = i; break; end
                if (k < 0) begin
                    `uvm_error("AXI_R", $sformatf("R beat with ID %0d and no outstanding read", vif.rid))
                    continue;
                end
                t = rd_out[k];
                if (!beat.exists(t)) begin beat[t] = 0; t.t_first = vif.cycle; end
                t.data[beat[t]] = vif.rdata;
                t.resp[beat[t]] = axi_resp_e'(vif.rresp);
                if (vif.rlast != (beat[t] == t.len))
                    `uvm_error("AXI_RLAST", $sformatf("RLAST %0b on beat %0d of %s", vif.rlast, beat[t], t.convert2string()))
                beat[t]++;
                if (vif.rlast || beat[t] == t.beats()) begin
                    t.t_last = vif.cycle;
                    t.complete = 1;
                    beat.delete(t);
                    rd_out.delete(k);
                    in_flight--;
                    n_reads++;
                    t.done.trigger();
                end
            end
        end
    endtask

    task b_thread();
        forever begin
            vif.bready <= 0;
            wait_cycles(cfg.delay(rng, cfg.ready_delay_w));
            vif.bready <= 1;
            @(posedge vif.clk iff vif.bvalid);
            begin
                int k = -1;
                foreach (wr_out[i]) if (wr_out[i].id == vif.bid) begin k = i; break; end
                if (k < 0) begin
                    `uvm_error("AXI_B", $sformatf("B with ID %0d and no outstanding write", vif.bid))
                    continue;
                end
                wr_out[k].resp[0] = axi_resp_e'(vif.bresp);
                wr_out[k].t_first = vif.cycle;
                wr_out[k].t_last = vif.cycle;
                wr_out[k].complete = 1;
                wr_out[k].done.trigger();
                wr_out.delete(k);
                in_flight--;
                n_writes++;
            end
        end
    endtask

    function bit idle();
        return in_flight == 0 && aw_q.size() == 0 && ar_q.size() == 0 && w_q.size() == 0;
    endfunction
endclass
