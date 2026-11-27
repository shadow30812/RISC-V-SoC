// axi_sb_pkg: the AXI4 memory scoreboard, written from docs/interface.md and the AXI4 spec only.
//
// It subscribes to one axi4_monitor (ap_req and ap_done) and checks:
//  1. responses: OKAY for legal bursts, SLVERR for FIXED / WRAP, AxSIZE != 2 or any beat outside
//     [base, base + size) (interface.md 2); error reads return data 0;
//  2. order: B in AW order; R in AR acceptance order (order_mode "accept") or per ID ("per_id");
//  3. data: every read byte is checked against the SET of values the contract allows
//     (interface.md 3): the value the byte had when the read was accepted; the value of every
//     write to that byte whose B came while the read was in flight; and the value of any write
//     accepted before the read finished whose W data for that byte was already seen (a posted
//     write may reach memory before its B). A byte with no known value (never written and not
//     preloaded) is not checked and is counted separately.
// The reference memory is updated when a B is seen: that is when interface.md 3.4 makes the
// write visible. Nothing here models how a controller schedules; that is why a legal value SET.
`timescale 1ns/1ps
package axi_sb_pkg;
    import uvm_pkg::*;
    `include "uvm_macros.svh"
    import axi4_pkg::*;

    `uvm_analysis_imp_decl(_req)
    `uvm_analysis_imp_decl(_done)

    class wr_rec;
        longint unsigned aw_t, b_t;
        bit [7:0] old_v[bit [31:0]];
        bit       old_known[bit [31:0]];
        bit [7:0] new_v[bit [31:0]];
    endclass

    class axi_mem_sb extends uvm_component;
        uvm_analysis_imp_req #(axi4_item, axi_mem_sb) req_imp;
        uvm_analysis_imp_done #(axi4_item, axi_mem_sb) done_imp;
        // configuration
        bit [31:0] base = 0;
        bit [31:0] size = 32'h1000_0000;
        string order_mode = "accept";
        bit unknown_is_zero = 0;         // a reactive slave model starts at zero; an SDRAM does not
        // state
        bit [7:0] ref_mem[bit [31:0]];
        wr_rec touch[bit [31:0]][$];     // byte -> writes (in B order) still inside the read window
        axi4_item rd_out[$];             // accepted reads, acceptance order
        axi4_item wr_out[$];             // accepted writes, AW order (no B yet)
        // statistics
        longint unsigned n_rd, n_wr, n_beats, n_bytes_checked, n_bytes_unknown, n_bytes_alt;
        longint unsigned n_mismatch, n_order_err, n_resp_err;
        int unsigned max_report = 20;

        `uvm_component_utils(axi_mem_sb)
        function new(string name, uvm_component parent);
            super.new(name, parent);
            req_imp = new("req_imp", this);
            done_imp = new("done_imp", this);
        endfunction

        function axi_resp_e expected_resp(axi4_item t);
            bit [32:0] last = 33'(t.addr) + 33'(t.beats() * 4) - 1;
            if (t.burst != AXI_INCR || t.size != 3'd2) return AXI_SLVERR;
            if (t.addr < base || last >= 33'(base) + 33'(size)) return AXI_SLVERR;
            return AXI_OKAY;
        endfunction

        // Preload a byte as known (back-door preload of the memory under test).
        function void preload(bit [31:0] a, bit [7:0] v);
            ref_mem[a] = v;
        endfunction

        function void write_req(axi4_item t);
            if (t.dir == AXI_READ) rd_out.push_back(t);
            else wr_out.push_back(t);
        endfunction

        function void err(string id, string msg, ref longint unsigned ctr);
            ctr++;
            if (ctr <= max_report) `uvm_error(id, msg)
        endfunction

        function void write_done(axi4_item t);
            if (t.dir == AXI_WRITE) done_write(t);
            else done_read(t);
            prune();
        endfunction

        function void done_write(axi4_item t);
            axi_resp_e exp = expected_resp(t);
            int k = -1;
            n_wr++;
            foreach (wr_out[i]) if (wr_out[i] == t) begin k = i; break; end
            if (k != 0) err("SB_B_ORDER", $sformatf("B for a write that is not the oldest (position %0d): %s", k,
                                                   t.convert2string()), n_order_err);
            if (k >= 0) wr_out.delete(k);
            if (t.resp[0] != exp)
                err("SB_B_RESP", $sformatf("B %s, expected %s: %s", t.resp[0].name(), exp.name(), t.convert2string()),
                    n_resp_err);
            if (exp != AXI_OKAY || t.resp[0] != AXI_OKAY) return;
            begin
                wr_rec r = new();
                r.aw_t = t.t_req;
                r.b_t = t.t_last;
                foreach (t.data[i])
                    for (int b = 0; b < 4; b++)
                        if (t.strb[i][b]) begin
                            bit [31:0] a = t.beat_addr(i) + b;
                            r.old_known[a] = ref_mem.exists(a) || unknown_is_zero;
                            r.old_v[a] = ref_mem.exists(a) ? ref_mem[a] : 8'h00;
                            r.new_v[a] = t.data[i][8 * b +: 8];
                            ref_mem[a] = r.new_v[a];
                            if (rd_out.size() > 0) touch[a].push_back(r);
                        end
            end
        endfunction

        function void done_read(axi4_item t);
            axi_resp_e exp = expected_resp(t);
            int k = -1;
            n_rd++;
            foreach (rd_out[i]) if (rd_out[i] == t) begin k = i; break; end
            if (order_mode == "accept" && k != 0)
                err("SB_R_ORDER", $sformatf("R for a read accepted at position %0d, not the oldest: %s", k,
                                           t.convert2string()), n_order_err);
            if (order_mode == "per_id")
                for (int i = 0; i < k; i++)
                    if (rd_out[i].id == t.id)
                        err("SB_R_ORDER", $sformatf("R overtook an older read with ID %0d: %s", t.id, t.convert2string()),
                            n_order_err);
            if (k >= 0) rd_out.delete(k);
            foreach (t.resp[i])
                if (t.resp[i] != exp) begin
                    err("SB_R_RESP", $sformatf("R beat %0d %s, expected %s: %s", i, t.resp[i].name(), exp.name(),
                                               t.convert2string()), n_resp_err);
                    break;
                end
            n_beats += t.beats();
            if (exp != AXI_OKAY) begin
                foreach (t.data[i]) if (t.data[i] != 0)
                    err("SB_R_ERRDATA", $sformatf("error read beat %0d data %08h, expected 0", i, t.data[i]), n_mismatch);
                return;
            end
            foreach (t.data[i])
                for (int b = 0; b < 4; b++)
                    check_byte(t, t.beat_addr(i) + b, t.data[i][8 * b +: 8]);
        endfunction

        // The contract's set of legal values for one byte of a completed read t.
        function void check_byte(axi4_item t, bit [31:0] a, bit [7:0] got);
            bit known;
            bit [7:0] at_accept;
            bit in_window = 0;
            // value when the read was accepted: the old value saved by the first write B'd after it
            known = ref_mem.exists(a) || unknown_is_zero;
            at_accept = ref_mem.exists(a) ? ref_mem[a] : 8'h00;
            if (touch.exists(a))
                for (int j = 0; j < touch[a].size(); j++)
                    if (touch[a][j].b_t >= t.t_req) begin
                        known = touch[a][j].old_known[a];
                        at_accept = touch[a][j].old_v[a];
                        in_window = 1;
                        break;
                    end
            if (!known) begin
                n_bytes_unknown++;
                return;
            end
            n_bytes_checked++;
            if (got == at_accept) return;
            // writes that completed while the read was in flight
            if (in_window)
                for (int j = 0; j < touch[a].size(); j++)
                    if (touch[a][j].b_t >= t.t_req && touch[a][j].new_v[a] == got) begin
                        n_bytes_alt++;
                        return;
                    end
            // posted writes accepted before the read finished, without a B yet
            foreach (wr_out[w])
                if (wr_out[w].t_req <= t.t_last)
                    for (int i = 0; i < wr_out[w].w_seen; i++)
                        if (a >= wr_out[w].beat_addr(i) && a < wr_out[w].beat_addr(i) + 4 &&
                            wr_out[w].strb[i][a - wr_out[w].beat_addr(i)] &&
                            wr_out[w].data[i][8 * (a - wr_out[w].beat_addr(i)) +: 8] == got) begin
                            n_bytes_alt++;
                            return;
                        end
            err("SB_DATA", $sformatf("byte %08h read %02h, expected %02h (or a value of a write in flight): %s",
                                     a, got, at_accept, t.convert2string()), n_mismatch);
        endfunction

        // Forget everything known about memory (used when the slave's address map is changed on purpose:
        // the same AXI address then names a different location). Call only with nothing in flight.
        function void forget();
            if (rd_out.size() || wr_out.size()) `uvm_error("SB", "forget() with transactions in flight")
            ref_mem.delete();
            touch.delete();
        endfunction

        // Forget write records that no outstanding read can still need.
        function void prune();
            longint unsigned oldest = rd_out.size() ? rd_out[0].t_req : 64'hFFFF_FFFF_FFFF_FFFF;
            foreach (rd_out[i]) if (rd_out[i].t_req < oldest) oldest = rd_out[i].t_req;
            if (touch.num() > 4096 || rd_out.size() == 0) begin
                bit [31:0] dead[$];
                foreach (touch[a]) begin
                    while (touch[a].size() && touch[a][0].b_t < oldest) void'(touch[a].pop_front());
                    if (touch[a].size() == 0) dead.push_back(a);
                end
                foreach (dead[i]) touch.delete(dead[i]);
            end
        endfunction

        function void report_phase(uvm_phase phase);
            `uvm_info("SB", $sformatf("reads %0d writes %0d beats %0d bytes checked %0d (%0d matched an in-flight write) unknown %0d | mismatches %0d order errors %0d response errors %0d | open reads %0d writes %0d",
                                      n_rd, n_wr, n_beats, n_bytes_checked, n_bytes_alt, n_bytes_unknown, n_mismatch,
                                      n_order_err, n_resp_err, rd_out.size(), wr_out.size()), UVM_NONE)
            $display("SBSTATS reads=%0d writes=%0d beats=%0d bytes_checked=%0d bytes_alt=%0d bytes_unknown=%0d mismatches=%0d order_errors=%0d resp_errors=%0d",
                     n_rd, n_wr, n_beats, n_bytes_checked, n_bytes_alt, n_bytes_unknown, n_mismatch, n_order_err, n_resp_err);
            if (rd_out.size() || wr_out.size())
                `uvm_error("SB_OPEN", $sformatf("%0d reads and %0d writes never completed", rd_out.size(), wr_out.size()))
        endfunction
    endclass
endpackage
