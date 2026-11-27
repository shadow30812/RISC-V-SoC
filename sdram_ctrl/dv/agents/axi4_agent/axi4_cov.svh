// axi4_cov: AXI4 functional coverage of one port (plan section 4.5, "AXI" group).
//
// Bins (named so scripts/coverage_report.py can merge them across runs, cov_bins.svh):
//   len    burst length class x direction: 1, 2-15, 16, 17-255, 256
//   resp   response x direction: OKAY, SLVERR, DECERR
//   strb   write-beat strobe pattern: full, partial, none
//   out    requests in flight when accepted: 0, 1, 2-3, 4-7, 8+
//   wait   cycles AxVALID waited for AxREADY x direction: 0, 1-3, 4+
//   id     the ID's low two bits (up to four ID classes; only those the port's ID width can carry)
//   cross  len x out (direction ignored)
// The covergroup samples the same class values; check_vs_covergroup() compares the two models'
// hit-bin counts for the run (they must agree, which validates the bin model each run).
class axi4_cov extends uvm_subscriber #(axi4_item);
    cov_bins cb;
    int len_c, dir_c, out_c, wait_c, resp_c, id_c;
    int cg_cov, cg_tot;            // class members: xsim crashes on automatic get_coverage() arguments
    static const string LEN[5] = '{"1", "2_15", "16", "17_255", "256"};
    static const string OUT[5] = '{"0", "1", "2_3", "4_7", "8p"};
    static const string WAIT[3] = '{"0", "1_3", "4p"};
    static const string DIR[2] = '{"rd", "wr"};
    static const string RESP[4] = '{"okay", "exokay", "slverr", "decerr"};
    bit allow_decerr = 0;          // only an interconnect can answer DECERR (axi4_cfg.allow_decerr)
    int unsigned n_id = 4;         // ID classes this port can carry: 2**min(axi4_cfg.id_bits, 2)
    int unsigned id_bits = 4;
    static const int LEN_MIN[5] = '{1, 2, 16, 17, 256};   // fewest beats in each len class
    static const int OUT_MIN[5] = '{0, 1, 2, 4, 8};
    int unsigned max_beats = 256, max_out = 1 << 30;
    string limit_why = "";
    // xsim's get_coverage() on a class covergroup is type coverage, and for a cross it counts each instance's
    // bins separately (four agents: "40 of 40"). The comparison is therefore with the sum over instances.
    static int unsigned sum_hit, n_inst;

    covergroup cg;
        cp_len : coverpoint len_c { bins b[] = {[0:4]}; }
        cp_dir : coverpoint dir_c { bins b[] = {[0:1]}; }
        cp_out : coverpoint out_c { bins b[] = {[0:4]}; }
        cp_wait : coverpoint wait_c { bins b[] = {[0:2]}; }
        x_len_dir : cross cp_len, cp_dir;
        x_len_out : cross cp_len, cp_out;
        x_wait_dir : cross cp_wait, cp_dir;
    endgroup

    `uvm_component_utils(axi4_cov)
    function new(string name, uvm_component parent);
        super.new(name, parent);
        cg = new();
    endfunction

    function void build_phase(uvm_phase phase);
        axi4_cfg c;
        cb = new({"axi4:", get_parent().get_name()});
        if (uvm_config_db #(axi4_cfg)::get(this, "", "cfg", c)) begin
            allow_decerr = c.allow_decerr;
            id_bits = c.id_bits;
            n_id = c.id_bits >= 2 ? 4 : 1 << c.id_bits;
            max_beats = c.cov_max_beats;
            max_out = c.cov_max_out;
            limit_why = c.cov_limit_why;
        end
        foreach (LEN[l]) foreach (DIR[d])
            if (LEN_MIN[l] > int'(max_beats)) cb.exclude({"len_", LEN[l], "_", DIR[d]}, limit_why);
            else cb.define({"len_", LEN[l], "_", DIR[d]});
        foreach (DIR[d]) begin
            cb.define({"resp_okay_", DIR[d]});
            cb.define({"resp_slverr_", DIR[d]});
            if (allow_decerr) cb.define({"resp_decerr_", DIR[d]});
        end
        cb.define("strb_full"); cb.define("strb_partial"); cb.define("strb_none");
        foreach (OUT[o])
            if (OUT_MIN[o] > int'(max_out)) cb.exclude({"out_", OUT[o]}, limit_why);
            else cb.define({"out_", OUT[o]});
        foreach (WAIT[w]) foreach (DIR[d]) cb.define({"wait_", WAIT[w], "_", DIR[d]});
        for (int i = 0; i < 4; i++)
            if (i < int'(n_id)) cb.define($sformatf("id_%0d", i));
            else if (id_bits == 0) cb.exclude($sformatf("id_%0d", i), "the port's master only uses ID 0");
            else cb.exclude($sformatf("id_%0d", i), $sformatf("the port's ID is %0d bit wide", id_bits));
        foreach (LEN[l]) foreach (OUT[o])
            if (LEN_MIN[l] > int'(max_beats) || OUT_MIN[o] > int'(max_out))
                cb.exclude({"x_len_", LEN[l], "_out_", OUT[o]}, limit_why);
            else cb.define({"x_len_", LEN[l], "_out_", OUT[o]});
    endfunction

    static function int len_class(int beats);
        return beats == 1 ? 0 : beats < 16 ? 1 : beats == 16 ? 2 : beats < 256 ? 3 : 4;
    endfunction

    static function int out_class(int n);
        return n == 0 ? 0 : n == 1 ? 1 : n < 4 ? 2 : n < 8 ? 3 : 4;
    endfunction

    function void write(axi4_item t);
        dir_c = t.dir == AXI_WRITE;
        len_c = len_class(t.beats());
        out_c = out_class(t.outstanding);
        wait_c = t.req_wait == 0 ? 0 : t.req_wait < 4 ? 1 : 2;
        resp_c = t.worst_resp();
        cg.sample();
        cb.hit({"len_", LEN[len_c], "_", DIR[dir_c]});
        cb.hit({"resp_", RESP[resp_c], "_", DIR[dir_c]});
        cb.hit({"out_", OUT[out_c]});
        cb.hit({"wait_", WAIT[wait_c], "_", DIR[dir_c]});
        cb.hit($sformatf("id_%0d", t.id[1:0]));
        cb.hit({"x_len_", LEN[len_c], "_out_", OUT[out_c]});
        // (if / else, not a ternary of string literals of different lengths: that crashed the xsim
        // 2026.1 kernel; docs/uvm_qualification.md, notes)
        if (t.dir == AXI_WRITE)
            foreach (t.strb[i]) begin
                string k;
                if (t.strb[i] == 4'hF) k = "strb_full";
                else if (t.strb[i] == 0) k = "strb_none";
                else k = "strb_partial";
                cb.hit(k);
            end
    endfunction

    function int unsigned len_dir_hit();
        int unsigned n = 0;
        foreach (LEN[l]) foreach (DIR[d]) if (cb.count[{"len_", LEN[l], "_", DIR[d]}] > 0) n++;
        return n;
    endfunction

    // every instance adds its own hit count before any of them compares (extract runs before report)
    function void extract_phase(uvm_phase phase);
        sum_hit += len_dir_hit();
        n_inst++;
    endfunction

    // The bin model and the covergroup must agree on how many len x dir bins were hit (found when the crossbar
    // environment put four agents together: with one agent, type and instance coverage are the same).
    // xsim 2026.1's elaborator crashes on get_inst_coverage(covered, total).
    function bit check_vs_covergroup();
        void'(cg.x_len_dir.get_coverage(cg_cov, cg_tot));
        if (cg_cov != int'(sum_hit) || cg_tot != int'(n_inst) * 10)
            `uvm_error("COV_XCHK", $sformatf("len x dir: covergroup %0d of %0d bins, bin models of %0d instance(s) %0d",
                                             cg_cov, cg_tot, n_inst, sum_hit))
        return cg_cov == int'(sum_hit);
    endfunction

    function void report_phase(uvm_phase phase);
        void'(check_vs_covergroup());
        cb.dump();
    endfunction
endclass
