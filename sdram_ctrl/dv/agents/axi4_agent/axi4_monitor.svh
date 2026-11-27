// axi4_monitor: rebuilds AXI4 transactions from channel handshakes (passive; AXI4 spec only).
//
//   ap_req   an AW or AR handshake: a new transaction object (t_req set). The same object is
//            updated afterwards as W beats arrive (w_seen, data, strb) and when it completes,
//            so a subscriber may keep the handle and look at it later (the scoreboard does).
//   ap_done  the transaction's last R beat or its B (t_first, t_last, resp, data).
// Matching follows the AXI rules: W beats belong to bursts in AW order (no interleaving), and may
// arrive before their AW; a B or an R beat belongs to the oldest open transaction with its ID.
class axi4_monitor extends uvm_monitor;
    virtual axi4_if vif;
    uvm_analysis_port #(axi4_item) ap_req;
    uvm_analysis_port #(axi4_item) ap_done;
    typedef axi4_item item_q_t[$];
    item_q_t wr_open;           // AW seen, not all W beats
    item_q_t wr_wait_b;         // AW and all W seen, waiting for B
    item_q_t rd_open;           // AR seen, R not finished
    bit [31:0] w_early_data[$];
    bit [3:0]  w_early_strb[$];
    bit        w_early_last[$];
    int unsigned aw_wait, ar_wait;
    int unsigned n_reads, n_writes, n_beats;

    `uvm_component_utils(axi4_monitor)
    function new(string name, uvm_component parent);
        super.new(name, parent);
        ap_req = new("ap_req", this);
        ap_done = new("ap_done", this);
    endfunction

    function void build_phase(uvm_phase phase);
        if (!uvm_config_db #(virtual axi4_if)::get(this, "", "vif", vif)) `uvm_fatal("NOVIF", "axi4 vif")
    endfunction

    function int unsigned outstanding();
        return wr_open.size() + wr_wait_b.size() + rd_open.size();
    endfunction

    function void take_w(axi4_item t, bit [31:0] d, bit [3:0] s, bit last);
        if (t.w_seen == 0) t.t_w_first = vif.cycle;
        t.data[t.w_seen] = d;
        t.strb[t.w_seen] = s;
        if (last != (t.w_seen == t.len))
            `uvm_error("MON_WLAST", $sformatf("WLAST %0b on beat %0d of %s", last, t.w_seen, t.convert2string()))
        t.w_seen++;
        if (t.w_seen == t.beats()) begin
            t.t_w_last = vif.cycle;
            wr_open.delete(0);
            wr_wait_b.push_back(t);
        end
    endfunction

    // Each channel event is handled in its own function with its locals declared first and plain
    // index loops (conservative style for xsim 2026.1; docs/uvm_qualification.md, notes).
    // by value: a `ref` to a class-member queue crashed the xsim 2026.1 kernel (uvm_qualification.md, notes)
    function int find_id(item_q_t q, bit [7:0] id);
        int k;
        k = -1;
        for (int i = 0; i < q.size(); i++)
            if (k < 0 && q[i].id == id) k = i;
        return k;
    endfunction

    function void on_aw();
        axi4_item t;
        t = axi4_item::type_id::create("mon_wr");
        t.dir = AXI_WRITE; t.id = vif.awid; t.addr = vif.awaddr; t.len = vif.awlen;
        t.size = vif.awsize; t.burst = axi_burst_e'(vif.awburst); t.t_req = vif.cycle;
        t.data = new[t.beats()]; t.strb = new[t.beats()]; t.resp = new[1];
        t.outstanding = outstanding(); t.req_wait = aw_wait; aw_wait = 0;
        wr_open.push_back(t);
        ap_req.write(t);
        while (w_early_data.size() > 0 && wr_open.size() > 0)
            take_w(wr_open[0], w_early_data.pop_front(), w_early_strb.pop_front(), w_early_last.pop_front());
    endfunction

    function void on_w();
        n_beats++;
        if (wr_open.size() > 0) take_w(wr_open[0], vif.wdata, vif.wstrb, vif.wlast);
        else begin
            w_early_data.push_back(vif.wdata); w_early_strb.push_back(vif.wstrb); w_early_last.push_back(vif.wlast);
        end
    endfunction

    function void on_b();
        int k;
        axi4_item t;
        k = find_id(wr_wait_b, vif.bid);
        if (k < 0) begin
            `uvm_error("MON_B", $sformatf("B id %0d %s", vif.bid, find_id(wr_open, vif.bid) >= 0 ?
                                          "before the last W beat of its burst" : "with no outstanding write"))
            return;
        end
        t = wr_wait_b[k];
        wr_wait_b.delete(k);
        t.resp[0] = axi_resp_e'(vif.bresp);
        t.t_first = vif.cycle; t.t_last = vif.cycle; t.complete = 1;
        n_writes++;
        ap_done.write(t);
    endfunction

    function void on_ar();
        axi4_item t;
        t = axi4_item::type_id::create("mon_rd");
        t.dir = AXI_READ; t.id = vif.arid; t.addr = vif.araddr; t.len = vif.arlen;
        t.size = vif.arsize; t.burst = axi_burst_e'(vif.arburst); t.t_req = vif.cycle;
        t.data = new[t.beats()]; t.resp = new[t.beats()];
        t.outstanding = outstanding(); t.req_wait = ar_wait; ar_wait = 0;
        rd_open.push_back(t);
        ap_req.write(t);
    endfunction

    function void on_r();
        int k;
        axi4_item t;
        n_beats++;
        k = find_id(rd_open, vif.rid);
        if (k < 0) begin
            `uvm_error("MON_R", $sformatf("R beat id %0d with no outstanding read", vif.rid))
            return;
        end
        t = rd_open[k];
        if (t.w_seen == 0) t.t_first = vif.cycle;
        t.data[t.w_seen] = vif.rdata;
        t.resp[t.w_seen] = axi_resp_e'(vif.rresp);
        if (vif.rlast != (t.w_seen == t.len))
            `uvm_error("MON_RLAST", $sformatf("RLAST %0b on beat %0d of %s", vif.rlast, t.w_seen, t.convert2string()))
        t.w_seen++;                         // for reads: R beats seen
        if (t.w_seen == t.beats()) begin
            t.t_last = vif.cycle; t.complete = 1;
            rd_open.delete(k);
            n_reads++;
            ap_done.write(t);
        end
    endfunction

    task run_phase(uvm_phase phase);
        forever begin
            @(posedge vif.clk);
            if (!vif.rst_n) begin
                wr_open.delete(); wr_wait_b.delete(); rd_open.delete();
                w_early_data.delete(); w_early_strb.delete(); w_early_last.delete();
            end else begin
                if (vif.awvalid && !vif.awready) aw_wait++;
                if (vif.arvalid && !vif.arready) ar_wait++;
                if (vif.awvalid && vif.awready) on_aw();
                if (vif.wvalid && vif.wready) on_w();
                if (vif.bvalid && vif.bready) on_b();
                if (vif.arvalid && vif.arready) on_ar();
                if (vif.rvalid && vif.rready) on_r();
            end
        end
    endtask

    function void report_phase(uvm_phase phase);
        if (outstanding() || w_early_data.size())
            `uvm_error("MON_END", $sformatf("%0d transactions still open and %0d W beats unclaimed at the end",
                                            outstanding(), w_early_data.size()))
    endfunction
endclass
