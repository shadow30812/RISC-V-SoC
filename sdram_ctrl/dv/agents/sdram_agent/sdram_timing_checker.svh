// sdram_timing_checker: checks every command on the SDRAM pins against the data sheet (Micron 256Mb
// SDR, Rev. W 05/15) and the controller's interface contract (docs/interface.md 4). It keeps its own
// state per bank and shares nothing with the RTL. Each rule has an ID; a violation is a uvm_error
// with that ID, and counts[ID] records it (the self-test, tests/checker_selftest, uses the counts).
//
// Rules (cycles are device clock edges; tX = data sheet ns converted with sdram_part::cyc):
//   INIT_WAIT   no command but NOP / INHIBIT in the first 100 us                         (p. 44)
//   INIT_SEQ    PRECHARGE ALL, >= 2 AUTO REFRESH and LOAD MODE REGISTER before any ACTIVE   (p. 44-46)
//   CMD_X       X or Z on CS#, RAS#, CAS#, WE#, CKE, or on BA / A of a command             (Table 14)
//   CKE_LOW     CKE low (power-down / self-refresh are not used by this controller)        (contract)
//   ACT_OPEN    ACTIVE to a bank that is active                                            (p. 51)
//   TRP         ACTIVE before tRP after PRECHARGE (explicit or auto)                       (Table 12)
//   TRC         ACTIVE before tRC after the bank's last ACTIVE                             (Table 12)
//   TRRD        ACTIVE before tRRD after an ACTIVE to another bank                         (Table 12)
//   TRCD        READ / WRITE before tRCD after ACTIVE                                      (Table 12)
//   COL_CLOSED  READ / WRITE to an idle bank                                               (p. 51)
//   TRAS        PRECHARGE (explicit or auto) before tRAS after ACTIVE                      (Table 12)
//   TRAS_MAX    a row open longer than tRAS max (120 us)                                   (Table 12)
//   RD_TRUNC    a READ burst cut short by READ, WRITE, BURST TERMINATE or PRECHARGE        (contract)
//   WR_TRUNC    a WRITE burst cut short by READ, WRITE, BURST TERMINATE or PRECHARGE       (contract)
//   TURNAROUND  WRITE less than CL + BL + 1 edges after a READ (one idle DQ cycle)        (p. 54, contract)
//   TWR         PRECHARGE less than tWR after the last write data of that bank            (p. 62)
//   AP_PRE      PRECHARGE (bank or ALL) reaching a bank whose auto-precharge has not begun: the device still
//               holds the bank active until then, and Micron's model reports tWR (RTL bug #9, T19)
//   TRFC        any command but NOP during tRFC after AUTO REFRESH                         (Table 12)
//   REF_OPEN    AUTO REFRESH with a bank active or within tRP of a PRECHARGE (at power-up,
//               of PRECHARGE ALL for every bank, whose state is unknown)                   (p. 44)
//   TMRD        any command but NOP within tMRD after LOAD MODE REGISTER                   (Table 13)
//   LMR_OPEN    LOAD MODE REGISTER with a bank active                                      (p. 46)
//   LMR_MODE    burst type interleaved, write burst mode single, or a reserved CL / BL     (p. 47-50)
//   CL_TCK      CAS latency 2 programmed at a clock faster than tCK(2) min, or 3 below tCK(3) (Table 12)
//   REF_GAP     two AUTO REFRESH (after initialisation) more than max_ref_gap cycles apart (contract)
//   BST         BURST TERMINATE (never used by the controller)                            (contract)
//   SELF        SELF REFRESH entry                                                         (contract)
//   DQ_X        X or Z on DQ during a write data beat (unmasked byte), or during a read data beat in a
//               byte lane that was written (contract: one driver). A cell never written reads unknown on a
//               real device and in Micron's model, so X there is not a violation (found on x32, T17)
class sdram_timing_checker extends uvm_subscriber #(sdram_cmd);
    sdram_part part;
    real tck = 8.0;                              // device clock period, ns
    longint unsigned max_ref_gap = 0;            // 0: rule off (set by the environment)
    int unsigned counts[string];
    int unsigned n_cmds;
    bit report_errors = 1;                       // the self-test counts instead of reporting
    // Muted: violations are counted separately and not reported. Only the register test sets it, while
    // UVM's bit-bash and access sequences write deliberately illegal TIMING values (refresh keeps
    // running with them); the window and its count are printed (TIMINGSTATS muted=).
    bit mute = 0;
    int unsigned n_muted;
    // state
    bit        open[4];
    bit        ras_max_flagged[4];          // TRAS_MAX is reported once per open row
    bit [12:0] open_row[4];
    longint    t_act[4], t_pre[4], t_rd_end[4], t_wr_last[4];
    longint    t_act_any = -1000000, t_ref = -1000000, t_lmr = -1000000;
    longint    t_rd = -1000000, t_wr = -1000000, last_ref_after_init = -1;
    longint    rd_burst_end = -1000000, wr_burst_end = -1000000;  // last data edge of the current burst
    int        bl = 0, cl = 0;
    int        n_prea_init = 0, n_ref_init = 0;
    bit        lmr_seen = 0, init_done = 0;
    // derived cycle counts
    int c_rcd, c_rp, c_ras, c_ras_max, c_rc, c_rrd, c_wr, c_rfc;
    longint c_init;

    `uvm_component_utils(sdram_timing_checker)
    function new(string name, uvm_component parent);
        super.new(name, parent);
    endfunction

    function void build_phase(uvm_phase phase);
        if (part == null) begin
            part = sdram_part::type_id::create("part");
            void'(uvm_config_db #(sdram_part)::get(this, "", "part", part));
        end
        void'(uvm_config_db #(real)::get(this, "", "tck", tck));
        void'(uvm_config_db #(longint unsigned)::get(this, "", "max_ref_gap", max_ref_gap));
        derive();
        reset_state();
    endfunction

    // Forget everything seen (the self-test starts each case from power-up).
    function void reset_state();
        counts.delete();
        written.delete();
        n_cmds = 0;
        foreach (open[b]) begin
            open[b] = 0; t_act[b] = -1000000; t_pre[b] = -1000000; t_rd_end[b] = -1000000; t_wr_last[b] = -1000000;
        end
        t_act_any = -1000000; t_ref = -1000000; t_lmr = -1000000; t_rd = -1000000; t_wr = -1000000;
        last_ref_after_init = -1; rd_burst_end = -1000000; wr_burst_end = -1000000;
        bl = 0; cl = 0; n_prea_init = 0; n_ref_init = 0; lmr_seen = 0; init_done = 0;
    endfunction

    function void derive();
        c_rcd = sdram_part::cyc(part.tRCD, tck); c_rp = sdram_part::cyc(part.tRP, tck);
        c_ras = sdram_part::cyc(part.tRAS, tck); c_ras_max = int'(part.tRAS_MAX / tck);
        c_rc = sdram_part::cyc(part.tRC, tck); c_rrd = sdram_part::cyc(part.tRRD, tck);
        c_wr = sdram_part::cyc(part.tWR, tck); c_rfc = sdram_part::cyc(part.tRFC, tck);
        c_init = longint'($ceil(part.INIT_US * 1000.0 / tck));
    endfunction

    bit [3:0] written[bit [23:0]];               // {bank, row, column} -> byte lanes ever written


    function void bad(string rule, sdram_cmd c, string why);
        if (mute) begin n_muted++; return; end
        counts[rule]++;
        if (report_errors) `uvm_error({"SDRAM_", rule}, $sformatf("%s: %s", c.convert2string(), why))
    endfunction

    function void write(sdram_cmd c);
        longint t = longint'(c.cycle);
        if (c.kind == SD_WDATA || c.kind == SD_RDATA) begin
            bit [23:0] key = {c.bank, open_row[c.bank], c.col};   // the monitor gives each beat its own column
            if (c.kind == SD_WDATA) begin
                if (c.x_seen) bad("DQ_X", c, "X or Z on an unmasked byte of a write data beat");
                written[key] = (written.exists(key) ? written[key] : 4'b0) | ~c.dqm;
            end else if (c.x_lanes & (written.exists(key) ? written[key] : 4'b0))
                bad("DQ_X", c, $sformatf("X or Z on byte lanes %b of a read beat; lanes %b of that column were written",
                                          c.x_lanes, written[key]));
            return;
        end
        n_cmds++;
        check_open_time(c, t);
        if (c.x_seen) bad("CMD_X", c, "X or Z on a command pin");
        if (c.kind == SD_ILLEGAL) return;
        if (t < c_init) bad("INIT_WAIT", c, $sformatf("command before the 100 us power-up wait (%0d cycles)", c_init));
        if (t < t_ref + c_rfc) bad("TRFC", c, $sformatf("command %0d cycles after AUTO REFRESH (tRFC %0d)", t - t_ref, c_rfc));
        if (t < t_lmr + part.tMRD_CK) bad("TMRD", c, $sformatf("command %0d cycles after LMR (tMRD %0d)", t - t_lmr, part.tMRD_CK));
        case (c.kind)
            SD_ACT:   on_act(c, t);
            SD_READ, SD_WRITE: on_col(c, t);
            SD_PRE:   on_pre(c, t, c.bank);
            SD_PREA:  begin
                for (int b = 0; b < 4; b++) on_pre(c, t, b);     // idle banks too: AP_PRE
                // During power-up the device's banks are in an unknown state, so PRECHARGE ALL starts tRP for
                // every bank (data sheet p. 44: wait tRP before the first AUTO REFRESH). Missed until Micron's
                // model flagged the controller's first refresh 8 ns after it (postmortem #6, T16).
                if (!init_done) begin
                    n_prea_init++;
                    for (int b = 0; b < 4; b++) t_pre[b] = t;
                end
            end
            SD_REF:   on_ref(c, t);
            SD_LMR:   on_lmr(c, t);
            SD_BST:   bad("BST", c, "BURST TERMINATE is never used by the controller");
            SD_SELF:  bad("SELF", c, "SELF REFRESH is not used");
            default: ;
        endcase
    endfunction

    function void check_open_time(sdram_cmd c, longint t);
        for (int b = 0; b < 4; b++)
            if (open[b] && t - t_act[b] > c_ras_max && !ras_max_flagged[b]) begin
                ras_max_flagged[b] = 1;
                bad("TRAS_MAX", c, $sformatf("bank %0d open for %0d cycles (tRAS max %0d)", b, t - t_act[b], c_ras_max));
            end
    endfunction

    function void on_act(sdram_cmd c, longint t);
        int b = c.bank;
        if (!init_done) begin
            if (n_prea_init < 1 || n_ref_init < 2 || !lmr_seen)
                bad("INIT_SEQ", c, $sformatf("ACTIVE before initialisation (PREA %0d, REF %0d, LMR %0d)",
                                             n_prea_init, n_ref_init, lmr_seen));
            init_done = 1;
        end
        if (open[b]) bad("ACT_OPEN", c, $sformatf("bank %0d already has row %0d open", b, open_row[b]));
        if (t < t_pre[b] + c_rp) bad("TRP", c, $sformatf("%0d cycles after the bank's precharge (tRP %0d)", t - t_pre[b], c_rp));
        if (t < t_act[b] + c_rc) bad("TRC", c, $sformatf("%0d cycles after the bank's last ACTIVE (tRC %0d)", t - t_act[b], c_rc));
        if (t < t_act_any + c_rrd) bad("TRRD", c, $sformatf("%0d cycles after an ACTIVE (tRRD %0d)", t - t_act_any, c_rrd));
        open[b] = 1; open_row[b] = c.row; t_act[b] = t; t_act_any = t; ras_max_flagged[b] = 0;
    endfunction

    function void on_col(sdram_cmd c, longint t);
        int b = c.bank;
        bit rd = c.kind == SD_READ;
        if (!open[b]) bad("COL_CLOSED", c, $sformatf("%s to idle bank %0d", rd ? "READ" : "WRITE", b));
        else if (t < t_act[b] + c_rcd) bad("TRCD", c, $sformatf("%0d cycles after ACTIVE (tRCD %0d)", t - t_act[b], c_rcd));
        // a burst still in progress is cut short
        if (t <= wr_burst_end) bad("WR_TRUNC", c, "WRITE burst cut short");
        if (rd && t + cl <= rd_burst_end) bad("RD_TRUNC", c, "READ burst cut short by a READ");
        if (!rd && t <= rd_burst_end) bad("RD_TRUNC", c, "READ burst cut short by a WRITE");
        if (!rd && t < t_rd + cl + bl + 1)
            bad("TURNAROUND", c, $sformatf("WRITE %0d cycles after a READ (needs CL + BL + 1 = %0d)", t - t_rd, cl + bl + 1));
        if (rd) begin
            t_rd = t;
            rd_burst_end = t + cl + bl - 1;
            t_rd_end[b] = t + cl + bl - 1;
        end else begin
            t_wr = t;
            wr_burst_end = t + bl - 1;
            t_wr_last[b] = t + bl - 1;
        end
        if (c.ap && open[b]) begin
            // auto-precharge starts at the earliest legal PRECHARGE time (p. 69): READ: last data - (CL - 1),
            // i.e. t + BL; WRITE: tWR after the last data-in. tRAS must already be met then.
            longint p = rd ? t + bl : t + bl - 1 + c_wr;
            if (p < t_act[b] + c_ras)
                bad("TRAS", c, $sformatf("auto-precharge at %0d cycles after ACTIVE (tRAS %0d)", p - t_act[b], c_ras));
            open[b] = 0;
            t_pre[b] = p;
        end
    endfunction

    function void on_pre(sdram_cmd c, longint t, int b);
        if (!open[b]) begin
            // PRECHARGE of an idle bank is a NOP for the device (p. 64), but a bank closed by auto-precharge is
            // idle only once that precharge has begun (t_pre holds its start, which may lie ahead)
            if (t < t_pre[b]) bad("AP_PRE", c, $sformatf("PRECHARGE reaches bank %0d %0d cycles before its auto-precharge begins",
                                                          b, t_pre[b] - t));
            return;
        end
        if (t < t_act[b] + c_ras) bad("TRAS", c, $sformatf("bank %0d precharged %0d cycles after ACTIVE (tRAS %0d)",
                                                          b, t - t_act[b], c_ras));
        if (t + cl <= t_rd_end[b]) bad("RD_TRUNC", c, $sformatf("PRECHARGE of bank %0d cuts its READ burst", b));
        if (t <= t_wr_last[b]) bad("WR_TRUNC", c, $sformatf("PRECHARGE of bank %0d cuts its WRITE burst", b));
        else if (t < t_wr_last[b] + c_wr) bad("TWR", c, $sformatf("bank %0d precharged %0d cycles after its last write data (tWR %0d)",
                                                                 b, t - t_wr_last[b], c_wr));
        open[b] = 0;
        t_pre[b] = t;
    endfunction

    function void on_ref(sdram_cmd c, longint t);
        for (int b = 0; b < 4; b++) begin
            if (open[b]) bad("REF_OPEN", c, $sformatf("AUTO REFRESH with bank %0d active", b));
            else if (t < t_pre[b] + c_rp) bad("REF_OPEN", c, $sformatf("AUTO REFRESH %0d cycles after bank %0d's precharge (tRP %0d)",
                                                                      t - t_pre[b], b, c_rp));
        end
        if (!init_done) n_ref_init++;
        else begin
            if (max_ref_gap != 0 && last_ref_after_init >= 0 && t - last_ref_after_init > longint'(max_ref_gap))
                bad("REF_GAP", c, $sformatf("%0d cycles since the last AUTO REFRESH (limit %0d)", t - last_ref_after_init, max_ref_gap));
            last_ref_after_init = t;
        end
        t_ref = t;
    endfunction

    function void on_lmr(sdram_cmd c, longint t);
        int nbl, ncl;
        for (int b = 0; b < 4; b++)
            if (open[b]) bad("LMR_OPEN", c, $sformatf("LOAD MODE REGISTER with bank %0d active", b));
        case (c.a[2:0]) 3'd0: nbl = 1; 3'd1: nbl = 2; 3'd2: nbl = 4; 3'd3: nbl = 8; default: nbl = -1; endcase
        ncl = c.a[6:4];
        if (nbl < 0 || c.a[3] || c.a[9] || c.a[8:7] != 0 || !(ncl inside {2, 3}) || c.a[12:10] != 0)
            bad("LMR_MODE", c, $sformatf("mode %h: BL code %0d, type %0b, CL %0d, op %0d, write burst %0b",
                                        c.a, c.a[2:0], c.a[3], ncl, c.a[8:7], c.a[9]));
        if ((ncl == 2 && tck < part.tCK2_MIN - 1e-6) || (ncl == 3 && tck < part.tCK3_MIN - 1e-6))
            bad("CL_TCK", c, $sformatf("CL %0d needs tCK >= %0.2f ns (part %s); tCK is %0.2f ns", ncl,
                                      ncl == 2 ? part.tCK2_MIN : part.tCK3_MIN, part.grade, tck));
        bl = nbl > 0 ? nbl : 1;
        cl = ncl;
        lmr_seen = 1;
        t_lmr = t;
    endfunction

    function int unsigned total();
        int unsigned n = 0;
        foreach (counts[k]) n += counts[k];
        return n;
    endfunction

    function void report_phase(uvm_phase phase);
        string s = "";
        foreach (counts[k]) s = {s, $sformatf(" %s=%0d", k, counts[k])};
        $display("TIMINGSTATS commands=%0d violations=%0d muted=%0d%s", n_cmds, total(), n_muted, s);
    endfunction
endclass
