// sdram_timing: the per-bank state machines and the global timing counters (docs/design.md 5.1, 5.2).
//
// Every rule is a down-counter: a command is allowed when its counter is 0. When a command is issued in
// cycle t with a rule "next command >= t + X", the counter is loaded with X - 1 at that clock edge (it
// is then 0 in cycle t + X), or kept if it already waits longer. All rules are in scheduler cycles; the
// command pipeline after this point delays every command equally.
//
//   per bank b:   open, row                       ACTIVE ... PRECHARGE (explicit, ALL, or auto)
//                 act_cnt   ACT allowed            tRP after a precharge, tRC after ACT, tRFC after REF
//                 rw_cnt    READ / WRITE allowed   tRCD after ACT
//                 pre_cnt   PRECHARGE allowed      tRAS after ACT; BL after READ; BL - 1 + tWR after WRITE
//                 open_age  cycles since ACT       (tRAS max guard), idle_age cycles since last access
//   global:       rd_cnt    READ allowed           BL after READ or WRITE (no truncation, tCDL)
//                 wr_cnt    WRITE allowed          BL after WRITE; CL + BL + 1 after READ (turnaround)
//                 rrd_cnt   ACT allowed            tRRD after any ACT
//                 busy_cnt  any command allowed    tRFC after REF, tMRD after LMR
// Auto-precharge (ap with READ / WRITE) closes the bank now and makes its next ACT wait until the
// precharge time (READ: BL, WRITE: BL - 1 + tWR) + tRP; the scheduler only sets it when that time meets
// tRAS (ap_ok), as the data sheet gives no tRAS lockout (docs/design.md 5.2).
`default_nettype none

module sdram_timing
    import sdram_pkg::*;
(
    input  wire logic        clk,
    input  wire logic        rst_n,
    input  wire timing_t     tm,
    input  wire mode_t       mode,
    // the command issued this cycle (from the arbiter)
    input  wire logic        iss_valid,
    input  wire cmd_e        iss_cmd,
    input  wire logic [1:0]  iss_ba,
    input  wire logic [12:0] iss_row,
    input  wire logic        iss_ap,          // READ / WRITE with auto-precharge
    input  wire logic        iss_all,         // PRECHARGE ALL
    // state and permissions for the next command
    output logic [3:0]       bank_open,
    output logic [12:0]      bank_row [4],
    output logic [3:0]       act_ok,
    output logic [3:0]       rw_ok,
    output logic [3:0]       pre_ok,
    output logic [3:0]       ap_rd_ok,        // a READ with auto-precharge now would meet tRAS
    output logic [3:0]       ap_wr_ok,        // a WRITE with auto-precharge now would meet tRAS
    output logic [13:0]      open_age [4],    // saturating
    output logic [7:0]       idle_age [4],    // saturating
    output logic             rd_ok,
    output logic             wr_ok,
    output logic             bus_ok,          // no tRFC / tMRD window
    output logic             all_closed,      // every bank idle with tRP met (REF / LMR allowed)
    output logic             prea_ok,         // PRECHARGE ALL allowed (refresh, mode reload)
    // the same permissions two cycles ahead, if no command is issued in this cycle or the next: the scheduler
    // classifies its entries with these in one cycle and chooses in the next, and its choice is presented in
    // the cycle after that; it masks whatever the commands issued in between change (sdram_sched.sv)
    output logic [3:0]       act_ok_in2,
    output logic [3:0]       rw_ok_in2,
    output logic [3:0]       pre_ok_in2,
    output logic             rd_ok_in2,
    output logic             wr_ok_in2
);
    logic [3:0]  open_q;
    logic [12:0] row_q [4];
    logic [13:0] oage_q [4];
    logic [7:0]  iage_q [4];

    logic [5:0] act_cnt [4], rw_cnt [4], pre_cnt [4];
    logic [5:0] rd_cnt, wr_cnt, rrd_cnt, busy_cnt;
    logic [5:0] bl, cl;

    assign bl = 6'(bl_beats(mode.bl_code));
    assign cl = 6'(cl_cycles(mode.cl));
    wire unused_trefi = ^tm.trefi;          // refresh_ctrl uses TREFI

    function automatic logic [5:0] dec(logic [5:0] c);
        return (c == 0) ? 6'd0 : c - 6'd1;
    endfunction

    // load "wait X cycles from now": counter = X - 1, kept if already larger after this cycle's decrement
    function automatic logic [5:0] wait_for(logic [5:0] c, logic [6:0] x);
        logic [5:0] d = dec(c);
        logic [6:0] w = (x == 0) ? 7'd0 : x - 7'd1;
        return (7'(d) > w) ? d : w[5:0];
    endfunction

    // ap_ok: the implied precharge (READ: now + BL, WRITE: now + BL - 1 + tWR) is at least ACT + tRAS,
    // i.e. pre_cnt (cycles still needed for tRAS) is not more than that delay
    always_comb
        for (int b = 0; b < 4; b++) begin
            bank_row[b] = row_q[b];
            act_ok[b] = (act_cnt[b] == 0) && !open_q[b] && (rrd_cnt == 0) && (busy_cnt == 0);
            rw_ok[b]  = (rw_cnt[b] == 0) && open_q[b] && (busy_cnt == 0);
            pre_ok[b] = (pre_cnt[b] == 0) && open_q[b] && (busy_cnt == 0);
            ap_rd_ok[b] = 7'(pre_cnt[b]) <= 7'(bl);
            ap_wr_ok[b] = 7'(pre_cnt[b]) <= 7'(bl) - 7'd1 + 7'(tm.twr);
        end

    // a counter at 2 or less is 0 two cycles later
    function automatic logic le2(logic [5:0] c);
        return c <= 6'd2;
    endfunction
    always_comb
        for (int b = 0; b < 4; b++) begin
            act_ok_in2[b] = le2(act_cnt[b]) && !open_q[b] && le2(rrd_cnt) && le2(busy_cnt);
            rw_ok_in2[b]  = le2(rw_cnt[b]) && open_q[b] && le2(busy_cnt);
            pre_ok_in2[b] = le2(pre_cnt[b]) && open_q[b] && le2(busy_cnt);
        end
    assign rd_ok_in2 = le2(rd_cnt) && le2(busy_cnt);
    assign wr_ok_in2 = le2(wr_cnt) && le2(busy_cnt);

    assign bank_open  = open_q;
    assign open_age   = oage_q;
    assign idle_age   = iage_q;
    assign rd_ok      = (rd_cnt == 0) && (busy_cnt == 0);
    assign wr_ok      = (wr_cnt == 0) && (busy_cnt == 0);
    assign bus_ok     = (busy_cnt == 0);
    // PRECHARGE ALL: every open bank may be precharged, and every bank closed by an auto-precharge has begun
    // that precharge. The device keeps such a bank active until then (a WRITE's precharge starts tWR after its
    // last data), so a PRECHARGE ALL in between precharges it early: Micron's model reported tWR violations
    // when the first check here only looked at open banks (postmortem #9). A closed bank's precharge has begun
    // once its ACTIVE wait is within tRP (counted from the precharge's start, sdram_timing loads it so).
    always_comb begin
        prea_ok = (busy_cnt == 0);
        for (int b = 0; b < 4; b++)
            if (open_q[b] ? (pre_cnt[b] != 0) : (7'(act_cnt[b]) >= 7'(tm.trp))) prea_ok = 1'b0;
    end
    assign all_closed = (open_q == 4'b0) && (act_cnt[0] == 0) && (act_cnt[1] == 0) && (act_cnt[2] == 0) &&
                        (act_cnt[3] == 0) && (busy_cnt == 0);

    wire is_act = iss_valid && iss_cmd == CMD_ACT;
    wire is_rd  = iss_valid && iss_cmd == CMD_RD;
    wire is_wr  = iss_valid && iss_cmd == CMD_WR;
    wire is_pre = iss_valid && iss_cmd == CMD_PRE;
    wire is_ref = iss_valid && iss_cmd == CMD_REF;
    wire is_lmr = iss_valid && iss_cmd == CMD_LMR;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            for (int b = 0; b < 4; b++) begin
                open_q[b] <= 1'b0; row_q[b] <= '0; act_cnt[b] <= '0; rw_cnt[b] <= '0; pre_cnt[b] <= '0;
                oage_q[b] <= '0; iage_q[b] <= '0;
            end
            rd_cnt <= '0; wr_cnt <= '0; rrd_cnt <= '0; busy_cnt <= '0;
        end else begin
            // global counters
            rrd_cnt <= is_act ? wait_for(rrd_cnt, 7'(tm.trrd)) : dec(rrd_cnt);
            busy_cnt <= is_ref ? wait_for(busy_cnt, 7'(tm.trfc)) :
                        is_lmr ? wait_for(busy_cnt, 7'(tm.tmrd)) : dec(busy_cnt);
            rd_cnt <= (is_rd || is_wr) ? wait_for(rd_cnt, 7'(bl)) : dec(rd_cnt);
            wr_cnt <= is_wr ? wait_for(wr_cnt, 7'(bl)) :
                      is_rd ? wait_for(wr_cnt, 7'(cl) + 7'(bl) + 7'd1) : dec(wr_cnt);
            // banks
            for (int b = 0; b < 4; b++) begin
                logic hit;
                hit = (iss_ba == 2'(b));
                act_cnt[b] <= dec(act_cnt[b]);
                rw_cnt[b]  <= dec(rw_cnt[b]);
                pre_cnt[b] <= dec(pre_cnt[b]);
                // the two ages are each written once per cycle (an ACT / access clears them, else they count up
                // and saturate): written as a count followed by a clearing assignment, Verilator 5.030 kept the
                // count, so the tRAS max guard fired on every row once 15,000 cycles had passed (postmortem #7)
                oage_q[b]  <= (is_act && hit) ? 14'd0 : (oage_q[b] == '1) ? oage_q[b] : oage_q[b] + 14'd1;
                iage_q[b]  <= ((is_act || is_rd || is_wr) && hit) ? 8'd0 : (iage_q[b] == '1) ? iage_q[b] : iage_q[b] + 8'd1;
                if (is_act && hit) begin
                    open_q[b]  <= 1'b1;
                    row_q[b]   <= iss_row;
                    rw_cnt[b]  <= wait_for(rw_cnt[b], 7'(tm.trcd));
                    pre_cnt[b] <= wait_for(pre_cnt[b], 7'(tm.tras));
                    act_cnt[b] <= wait_for(act_cnt[b], 7'(tm.trc));
                end
                if ((is_rd || is_wr) && hit) begin
                    if (iss_ap) begin
                        // closed now; ACT waits for the implied precharge + tRP
                        open_q[b]  <= 1'b0;
                        act_cnt[b] <= wait_for(act_cnt[b], is_rd ? 7'(bl) + 7'(tm.trp)
                                                                 : 7'(bl) - 7'd1 + 7'(tm.twr) + 7'(tm.trp));
                    end else
                        pre_cnt[b] <= wait_for(pre_cnt[b], is_rd ? 7'(bl) : 7'(bl) - 7'd1 + 7'(tm.twr));
                end
                // tRP follows every PRECHARGE of a bank, open or not: at power-up the device's banks are in an
                // unknown state, and the data sheet's initialisation requires tRP after PRECHARGE ALL before the
                // first AUTO REFRESH. Found by Micron's model (postmortem #6); in normal operation only
                // PRECHARGE ALL reaches closed banks, and the open ones in it wait tRP anyway.
                if (is_pre && (hit || iss_all)) begin
                    open_q[b]  <= 1'b0;
                    act_cnt[b] <= wait_for(act_cnt[b], 7'(tm.trp));
                end
                if (is_ref)
                    act_cnt[b] <= wait_for(act_cnt[b], 7'(tm.trfc));
            end
        end
    end
endmodule

`default_nettype wire
