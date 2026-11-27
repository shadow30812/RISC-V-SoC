// sdram_sched: the read and write queues and the command selection (docs/design.md 5.3, 5.4).
//
// Three stages, so that a decision fits one 8 ns clock (bug_postmortem.md #8: the first, single-stage
// version chained the timing state, every entry's classification, the selection, the back end's timing
// counters and the queue update into a 78-level path, 35.6 ns on Kintex-7; with two stages, 26 levels and
// 11.1 ns remained):
//  1. classify (registered every cycle): for each queued entry its need (column command / ACT / PRE), whether
//     that command will be allowed two cycles later, when a command chosen in the next cycle is presented
//     (sdram_timing's *_in2 permissions), row hit, live (no
//     dependency), overdue; per bank whether queued entries hit its open row (any / two or more), whether a
//     live hit is queued per class, the tRAS max guard and the page-close candidates.
//  2. select from those registered bits, into the output register. The registered view is exact except for
//     the commands issued since it was taken: last cycle's (last_cmd) and this cycle's (the one in the output
//     register, if it is taken), so their effects are masked (exactly for last cycle's, coarsely for this
//     cycle's; see the masks below). The entry in the output register is not chosen again.
//  3. present the output register's command, checked once more against this cycle's permissions: a
//     selection the masks missed is dropped and chosen again, it never breaks a rule (the back end asserts
//     every command it is given).
// The cost is latency: an entry becomes selectable one cycle after it arrives or becomes live and is
// presented a cycle after it is chosen (the first read's data 2 cycles later than with one stage, in the
// Phase 11 replay); two commands to one bank are at least two cycles apart, three after an ACTIVE,
// PRECHARGE or auto-precharge (tRCD and tRP are 2 or 3 cycles at 125 MHz); a column stream to an open row at
// BL 2 (the reset MODE) keeps one column command every second cycle.
//
// Queues: fixed slots with a valid bit and an age matrix per queue (older[i][j]: slot i arrived before slot
// j), so "the oldest entry with property P" is an AND-OR per slot and nothing is moved when an entry leaves.
// Each entry carries a global arrival number (seq, for FCFS across the two queues), its arrival cycle (born,
// for the age cap), bank / row / column, buffer pointer and byte mask, and a dependency mask: the write
// slots it must wait for (read-after-write, contract 4.1; write-after-write, 4.2), set on arrival to every
// queued write to the same column burst and cleared, everywhere, when that write issues.
//
// Selection rules (unchanged):
//  0. tRAS max guard: a row open for TRAS_MAX - 64 cycles is precharged first.
//  FCFS: the oldest entry of either queue is the only one that may issue (its ACT, PRE or column command).
//  FR-FCFS: (1) the oldest overdue entry (older than AGE_MAX) not held by a dependency; if it exists and
//    cannot issue now, nothing else may; (2) the class served: reads, unless draining writes (write queue
//    reached WM_HI, until WM_LO), or no read is queued, or every queued read is held; then within the class
//    the oldest row hit that can issue, else the oldest entry whose ACT / PRE can issue, a PRE never
//    closing a row that still has a serviceable hit in the class.
//  Page: closed sets auto-precharge on a column command when no other queued entry hits the row and
//    tRAS allows it; otherwise the bank is marked to close as soon as PRE is legal. Adaptive (and the
//    closed-page marks) precharge a bank in a cycle with no other command once it is idle for
//    PAGE_TIMEOUT cycles (or marked) and no queued entry hits its row.
`default_nettype none

module sdram_sched
    import sdram_pkg::*;
#(
    parameter int DQ_WIDTH = 16,
    parameter int RQ_DEPTH = 16,
    parameter int WQ_DEPTH = 16,
    parameter int PTR_W    = 10,
    parameter int TAG_W    = 4,
    parameter int TRAS_MAX = 15000
) (
    input  wire logic                  clk,
    input  wire logic                  rst_n,
    input  wire policy_t               pol,
    input  wire logic [15:0]           now,
    input  wire logic                  hold,
    // front end: column bursts in
    input  wire logic                  rq_push,
    input  wire logic                  wq_push,
    output logic                       rq_full,
    output logic                       wq_full,
    input  wire logic [1:0]            cb_bank [2],
    input  wire logic [12:0]           cb_row [2],
    input  wire logic [8:0]            cb_col [2],
    input  wire logic [PTR_W-1:0]      cb_ptr [2],
    input  wire logic [DQ_WIDTH-1:0]   cb_bmask [2],
    input  wire logic [1:0]            cb_slot,
    input  wire logic                  rtag_avail,
    input  wire logic [TAG_W-1:0]      rtag_next,
    // back end state: now, and two cycles ahead if no command is issued now or next cycle
    input  wire logic [3:0]            bank_open,
    input  wire logic [12:0]           bank_row [4],
    input  wire logic [3:0]            act_ok,
    input  wire logic [3:0]            rw_ok,
    input  wire logic [3:0]            pre_ok,
    input  wire logic [3:0]            ap_rd_ok,
    input  wire logic [3:0]            ap_wr_ok,
    input  wire logic [13:0]           open_age [4],
    input  wire logic [7:0]            idle_age [4],
    input  wire logic                  rd_ok,
    input  wire logic                  wr_ok,
    input  wire logic [3:0]            act_ok_in2,
    input  wire logic [3:0]            rw_ok_in2,
    input  wire logic [3:0]            pre_ok_in2,
    input  wire logic                  rd_ok_in2,
    input  wire logic                  wr_ok_in2,
    input  wire sd_cmd_t               last_cmd,        // the command issued last cycle, by any source
    input  wire logic                  bl_le2,          // BL <= 2: a column command may follow another 2 cycles later
    input  wire logic                  trrd_le2,        // tRRD <= 2 cycles: an ACTIVE may follow another 2 cycles later
    // command to the back end
    output logic                       s_valid,
    output cmd_e                       s_cmd,
    output logic [1:0]                 s_ba,
    output logic [12:0]                s_row,
    output logic [8:0]                 s_col,
    output logic                       s_ap,
    output logic [PTR_W-1:0]           s_ptr,
    output logic [DQ_WIDTH-1:0]        s_bmask,
    output logic [TAG_W-1:0]           s_tag,
    input  wire logic                  s_ready,
    // front end events
    output logic                       iss_wr,
    output logic [1:0]                 iss_wr_slot,
    output logic                       iss_rd,
    // counter events and state
    output logic                       empty,
    output logic                       ev_hit,
    output logic                       ev_empty,
    output logic                       ev_conflict,
    output logic                       ev_age,
    output logic                       ev_raw,
    output logic                       ev_turn
);
    typedef struct packed {
        logic [7:0]          seq;
        logic [15:0]         born;
        logic [1:0]          bank;
        logic [12:0]         row;
        logic [8:0]          col;
        logic [PTR_W-1:0]    ptr;
        logic [DQ_WIDTH-1:0] bmask;
        logic                cls;      // classified (hit / empty / conflict counted)
        logic [1:0]          slot;
    } ent_t;

    localparam int RD = RQ_DEPTH, WD = WQ_DEPTH, NW = $clog2(WQ_DEPTH + 1);

    ent_t rq [RD];
    ent_t wq [WD];
    logic [RD-1:0] r_v;
    logic [WD-1:0] w_v;
    logic [RD-1:0] r_older [RD];          // r_older[i][j]: read slot i arrived before read slot j
    logic [WD-1:0] w_older [WD];
    logic [WD-1:0] r_dep [RD];            // read slot i waits for write slot j
    logic [WD-1:0] w_dep [WD];
    logic [NW-1:0] wq_n;
    logic [7:0] seq_ctr;
    logic drain;
    logic [3:0] close_asap;
    logic last_dir_wr, last_dir_valid;

    assign rq_full = &r_v;
    assign wq_full = &w_v;
    assign empty = !(|r_v) && !(|w_v);

    /* verilator lint_off UNUSEDSIGNAL */
    function automatic logic older(logic [7:0] a, logic [7:0] b);   // a arrived before b
        logic [7:0] d;
        d = a - b;
        return d[7];      // sequence numbers wrap; fewer than 128 entries are ever in flight
    endfunction
    /* verilator lint_on UNUSEDSIGNAL */

    function automatic logic [1:0] need_of(logic [1:0] b, logic [12:0] r);
        if (bank_open[b] && bank_row[b] == r) return 2'd0;
        if (!bank_open[b]) return 2'd1;
        return 2'd2;
    endfunction

    // ================================================================ stage 1: classify, registered
    logic [1:0]    c_rneed [RD], m_rneed [RD];
    logic [1:0]    c_wneed [WD], m_wneed [WD];
    logic [RD-1:0] c_rhit, c_rlive, c_rok, c_rover, m_rhit, m_rlive, m_rok, m_rover;
    logic [WD-1:0] c_whit, c_wlive, c_wok, c_wover, m_whit, m_wlive, m_wok, m_wover;
    logic [3:0]    c_hit_any, c_hit_two, c_rhitb, c_whitb, c_guard, c_close;
    logic [3:0]    m_hit_two, m_rhitb, m_whitb, m_guard, m_close;
    logic [RD-1:0] r_live_now;           // the dependency state of this cycle (counter event)

    always_comb begin
        for (int i = 0; i < RD; i++) begin
            c_rneed[i] = need_of(rq[i].bank, rq[i].row);
            c_rhit[i] = r_v[i] && c_rneed[i] == 2'd0;
            r_live_now[i] = r_v[i] && !(|(r_dep[i] & w_v));
            c_rlive[i] = r_live_now[i];
            // overdue when chosen: (now + 1 - born) > AGE_MAX
            c_rover[i] = r_v[i] && (now - rq[i].born) >= 16'(pol.age_max);
            case (c_rneed[i])
                2'd0: c_rok[i] = rw_ok_in2[rq[i].bank] && rd_ok_in2 && rtag_avail;
                2'd1: c_rok[i] = act_ok_in2[rq[i].bank];
                default: c_rok[i] = pre_ok_in2[rq[i].bank];
            endcase
        end
        for (int i = 0; i < WD; i++) begin
            c_wneed[i] = need_of(wq[i].bank, wq[i].row);
            c_whit[i] = w_v[i] && c_wneed[i] == 2'd0;
            c_wlive[i] = w_v[i] && !(|(w_dep[i] & w_v));
            c_wover[i] = w_v[i] && (now - wq[i].born) >= 16'(pol.age_max);
            case (c_wneed[i])
                2'd0: c_wok[i] = rw_ok_in2[wq[i].bank] && wr_ok_in2;
                2'd1: c_wok[i] = act_ok_in2[wq[i].bank];
                default: c_wok[i] = pre_ok_in2[wq[i].bank];
            endcase
        end
        for (int b = 0; b < 4; b++) begin
            logic [RD+WD-1:0] h;
            c_rhitb[b] = 1'b0;
            c_whitb[b] = 1'b0;
            for (int i = 0; i < RD; i++) begin
                h[i] = c_rhit[i] && rq[i].bank == 2'(b);
                if (h[i] && c_rlive[i]) c_rhitb[b] = 1'b1;
            end
            for (int i = 0; i < WD; i++) begin
                h[RD + i] = c_whit[i] && wq[i].bank == 2'(b);
                if (h[RD + i] && c_wlive[i]) c_whitb[b] = 1'b1;
            end
            c_hit_any[b] = |h;
            c_hit_two[b] = $countones(h) > 1;
            c_guard[b] = bank_open[b] && 15'(open_age[b]) + 15'd1 >= 15'(TRAS_MAX - 64) && pre_ok_in2[b];
            c_close[b] = bank_open[b] && pre_ok_in2[b] && !c_hit_any[b] &&
                         (close_asap[b] || (pol.page == 2'd2 && 9'(idle_age[b]) + 9'd1 >= 9'(pol.page_timeout)));
        end
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            for (int i = 0; i < RD; i++) m_rneed[i] <= '0;
            for (int i = 0; i < WD; i++) m_wneed[i] <= '0;
            m_rhit <= '0; m_rlive <= '0; m_rok <= '0; m_rover <= '0;
            m_whit <= '0; m_wlive <= '0; m_wok <= '0; m_wover <= '0;
            m_hit_two <= '0; m_rhitb <= '0; m_whitb <= '0; m_guard <= '0; m_close <= '0;
        end else begin
            m_rneed <= c_rneed; m_wneed <= c_wneed;
            m_rhit <= c_rhit; m_rlive <= c_rlive; m_rok <= c_rok; m_rover <= c_rover;
            m_whit <= c_whit; m_wlive <= c_wlive; m_wok <= c_wok; m_wover <= c_wover;
            m_hit_two <= c_hit_two; m_rhitb <= c_rhitb; m_whitb <= c_whitb;
            m_guard <= c_guard; m_close <= c_close;
        end
    end

    // ================================================================ stage 2: select
    // the output register (stage 3): the command presented this cycle
    // (the slot, not its contents: a queued entry's fields do not change while it waits, except cls; p_r and
    // p_w are 0 when nothing is presented)
    logic          p_v, p_q, p_own, p_over;
    logic [RD-1:0] p_r;
    logic [WD-1:0] p_w;
    logic [1:0]    p_bank, p_need;

    // what last cycle's command and this cycle's presented one change, which the registered view does not know.
    // A command chosen now is presented next cycle, two cycles after last cycle's command: the masks for that
    // command follow the rules exactly (sdram_timing.sv), as a column stream at BL 2 needs a column command
    // every second cycle. The presented one is masked whether or not it is taken (deciding on "taken" would put
    // the back end's arbitration back into this path), and more coarsely: whatever it is, nothing else to its
    // bank, and no second column command or ACTIVE right after it.
    //   last READ / WRITE: the next READ 2 cycles later needs BL <= 2 (READ and WRITE wait BL), the next WRITE
    //     after a WRITE also, after a READ never (CL + BL + 1); its bank stays open with the same row unless
    //     it auto-precharged, so only a PRECHARGE there is affected (tRAS / tWR)
    //   last ACTIVE: its bank (now open); another ACTIVE needs tRRD <= 2
    //   last PRECHARGE: its bank; ALL, AUTO REFRESH, LOAD MODE: everything
    logic blk_all, blk_rd, blk_wr, blk_act;
    logic [3:0] blk_bank, blk_pre;
    always_comb begin
        logic l_rd, l_wr, l_ap;
        l_rd = last_cmd.cmd == CMD_RD;
        l_wr = last_cmd.cmd == CMD_WR;
        l_ap = (l_rd || l_wr) && last_cmd.a[10];
        blk_all = last_cmd.cmd == CMD_REF || last_cmd.cmd == CMD_LMR || (last_cmd.cmd == CMD_PRE && last_cmd.a[10]);
        blk_rd = ((l_rd || l_wr) && !bl_le2) || (p_v && !p_own && p_need == 2'd0);
        blk_wr = l_rd || (l_wr && !bl_le2) || (p_v && !p_own && p_need == 2'd0);
        blk_act = (last_cmd.cmd == CMD_ACT && !trrd_le2) || (p_v && !p_own && p_need == 2'd1);
        blk_bank = '0;
        blk_pre = '0;
        if (last_cmd.cmd == CMD_ACT || last_cmd.cmd == CMD_PRE || l_ap) blk_bank[last_cmd.ba] = 1'b1;
        if (l_rd || l_wr) blk_pre[last_cmd.ba] = 1'b1;
        if (p_v) blk_bank[p_bank] = 1'b1;
        if (blk_all) blk_bank = 4'hF;
        blk_pre |= blk_bank;
    end

    // per slot: valid now (an entry that left last cycle is gone; one that arrived has no stage-1 bits yet)
    logic [RD-1:0] r_live, r_hit, r_over, r_can;
    logic [WD-1:0] w_live, w_hit, w_over, w_can;
    always_comb begin
        for (int i = 0; i < RD; i++) begin
            r_live[i] = r_v[i] && m_rlive[i];
            r_hit[i]  = r_v[i] && m_rhit[i];
            r_over[i] = r_v[i] && m_rover[i];
            r_can[i]  = r_v[i] && m_rok[i] && !p_r[i] && !blk_bank[rq[i].bank] && !(blk_rd && m_rneed[i] == 2'd0) &&
                        !(blk_act && m_rneed[i] == 2'd1) && !(blk_pre[rq[i].bank] && m_rneed[i] == 2'd2);
        end
        for (int i = 0; i < WD; i++) begin
            w_live[i] = w_v[i] && m_wlive[i];
            w_hit[i]  = w_v[i] && m_whit[i];
            w_over[i] = w_v[i] && m_wover[i];
            w_can[i]  = w_v[i] && m_wok[i] && !p_w[i] && !blk_bank[wq[i].bank] && !(blk_wr && m_wneed[i] == 2'd0) &&
                        !(blk_act && m_wneed[i] == 2'd1) && !(blk_pre[wq[i].bank] && m_wneed[i] == 2'd2);
        end
    end

    // the oldest slot of a mask (one-hot, or 0)
    function automatic logic [RD-1:0] r_oldest(logic [RD-1:0] m);
        for (int i = 0; i < RD; i++) begin
            logic o;
            o = 1'b0;
            for (int j = 0; j < RD; j++) o |= m[j] && r_older[j][i];
            r_oldest[i] = m[i] && !o;
        end
    endfunction
    function automatic logic [WD-1:0] w_oldest(logic [WD-1:0] m);
        for (int i = 0; i < WD; i++) begin
            logic o;
            o = 1'b0;
            for (int j = 0; j < WD; j++) o |= m[j] && w_older[j][i];
            w_oldest[i] = m[i] && !o;
        end
    endfunction
    function automatic logic [7:0] r_seq(logic [RD-1:0] oh);
        r_seq = '0;
        for (int i = 0; i < RD; i++) if (oh[i]) r_seq |= rq[i].seq;
    endfunction
    function automatic logic [7:0] w_seq(logic [WD-1:0] oh);
        w_seq = '0;
        for (int i = 0; i < WD; i++) if (oh[i]) w_seq |= wq[i].seq;
    endfunction

    logic          sel;                  // a command is chosen
    logic          sel_q;                // 0: read queue, 1: write queue
    logic [RD-1:0] sel_r;                // the chosen slot (one-hot)
    logic [WD-1:0] sel_w;
    logic          sel_own;              // PRE not for an entry (guard / adaptive / close_asap)
    logic [1:0]    sel_bank;
    logic [1:0]    sel_need;
    logic          sel_over;
    logic [RD-1:0] oldest_r;
    logic [WD-1:0] oldest_w;

    // a candidate's bank and need ({bank, need}), taken from each candidate in parallel with the choice
    // between them rather than from the final choice (the multiplexer after it was the last two levels of
    // the longest path)
    function automatic logic [3:0] r_bn(logic [RD-1:0] oh);
        r_bn = '0;
        for (int i = 0; i < RD; i++) if (oh[i]) r_bn |= {rq[i].bank, m_rneed[i]};
    endfunction
    function automatic logic [3:0] w_bn(logic [WD-1:0] oh);
        w_bn = '0;
        for (int i = 0; i < WD; i++) if (oh[i]) w_bn |= {wq[i].bank, m_wneed[i]};
    endfunction

    always_comb begin
        logic [RD-1:0] fr, rh, rf, rv;
        logic [WD-1:0] fw, wh, wf, wv;
        logic pick_w, done, use_f;
        sel = 1'b0; sel_q = 1'b0; sel_r = '0; sel_w = '0; sel_own = 1'b0; sel_bank = '0; sel_over = 1'b0;
        sel_need = 2'd0; fr = '0; fw = '0; rh = '0; wh = '0; rf = '0; wf = '0; rv = '0; wv = '0;
        done = 1'b0; pick_w = 1'b0; use_f = 1'b0;
        oldest_r = r_oldest(r_v);
        oldest_w = w_oldest(w_v);
        // 0. tRAS max guard
        for (int b = 0; b < 4; b++)
            if (!done && m_guard[b] && !blk_pre[b]) begin
                sel = 1'b1; sel_own = 1'b1; sel_bank = 2'(b); sel_need = 2'd2; done = 1'b1;
            end
        if (!done && !pol.frfcfs) begin
            // FCFS: the oldest entry of both queues
            if (|r_v || |w_v) begin
                pick_w = !(|r_v) || (|w_v && older(w_seq(oldest_w), r_seq(oldest_r)));
                if (pick_w ? |(oldest_w & w_live & w_can) : |(oldest_r & r_live & r_can)) begin
                    sel = 1'b1; sel_q = pick_w;
                    sel_r = pick_w ? '0 : oldest_r;
                    sel_w = pick_w ? oldest_w : '0;
                    {sel_bank, sel_need} = pick_w ? w_bn(oldest_w) : r_bn(oldest_r);
                end
                done = 1'b1;          // the oldest waits for its timing: nobody else may go
            end
        end else if (!done) begin
            // 1. age cap: the oldest overdue live entry
            fr = r_oldest(r_over & r_live);
            fw = w_oldest(w_over & w_live);
            if (|fr || |fw) begin
                pick_w = !(|fr) || (|fw && older(w_seq(fw), r_seq(fr)));
                if (pick_w ? |(fw & w_can) : |(fr & r_can)) begin
                    sel = 1'b1; sel_q = pick_w; sel_over = 1'b1;
                    sel_r = pick_w ? '0 : fr;
                    sel_w = pick_w ? fw : '0;
                    {sel_bank, sel_need} = pick_w ? w_bn(fw) : r_bn(fr);
                end
                done = 1'b1;
            end
            if (!done) begin
                // 2. class: reads unless draining, no reads, or every read held
                pick_w = drain ? |w_live || !(|r_live) : !(|r_live);
                if (pick_w ? |w_live : |r_live) begin
                    // hits that can issue now, else the oldest live entry whose ACT / PRE can issue (PRE guard)
                    rh = r_oldest(r_live & r_hit & r_can);
                    wh = w_oldest(w_live & w_hit & w_can);
                    for (int i = 0; i < RD; i++)
                        rv[i] = r_live[i] && r_can[i] && !(m_rneed[i] == 2'd2 && m_rhitb[rq[i].bank]);
                    for (int i = 0; i < WD; i++)
                        wv[i] = w_live[i] && w_can[i] && !(m_wneed[i] == 2'd2 && m_whitb[wq[i].bank]);
                    rf = r_oldest(rv);
                    wf = w_oldest(wv);
                    use_f = pick_w ? !(|wh) : !(|rh);
                    fr = use_f ? rf : rh;
                    fw = use_f ? wf : wh;
                    if (pick_w ? |fw : |fr) begin
                        sel = 1'b1; sel_q = pick_w;
                        sel_r = pick_w ? '0 : fr;
                        sel_w = pick_w ? fw : '0;
                        {sel_bank, sel_need} = pick_w ? (use_f ? w_bn(wf) : w_bn(wh)) : (use_f ? r_bn(rf) : r_bn(rh));
                    end
                end
            end
        end
        // 3. a cycle with no other command: close marked / idle rows with no queued hit
        if (!sel)
            for (int b = 0; b < 4; b++)
                if (!sel && m_close[b] && !blk_pre[b]) begin
                    sel = 1'b1; sel_own = 1'b1; sel_bank = 2'(b); sel_need = 2'd2;
                end
    end

    // ---------------------------------------------------------------- stage 3: the output register

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            p_v <= 1'b0; p_q <= 1'b0; p_own <= 1'b0; p_over <= 1'b0;
            p_r <= '0; p_w <= '0; p_bank <= '0; p_need <= '0;
        end else begin
            // reloaded every cycle: a presented command not taken is dropped (and chosen again)
            p_v <= sel; p_q <= sel_q; p_own <= sel_own; p_over <= sel_over;
            p_r <= sel_r; p_w <= sel_w; p_bank <= sel_bank; p_need <= sel_need;
        end
    end

    // the presented entry (one-hot multiplexer after the register)
    ent_t pe;
    always_comb begin
        pe = '0;
        for (int i = 0; i < RD; i++) if (p_r[i]) pe |= rq[i];
        for (int i = 0; i < WD; i++) if (p_w[i]) pe |= wq[i];
    end

    // closed page: auto-precharge unless another queued entry hits the row (the classification of the
    // previous cycle, where the presented entry is still counted)
    logic want_ap, ap_now, legal;
    always_comb begin
        want_ap = (pol.page == 2'd1) && !m_hit_two[p_bank];
        ap_now = want_ap && (p_q ? ap_wr_ok[p_bank] : ap_rd_ok[p_bank]);
        // the last check against this cycle's permissions
        case (p_need)
            2'd0: legal = rw_ok[p_bank] && (p_q ? wr_ok : rd_ok && rtag_avail);
            2'd1: legal = act_ok[p_bank];
            default: legal = pre_ok[p_bank];
        endcase
        s_valid = p_v && legal && !hold;
        s_ba = p_bank;
        s_row = pe.row;
        s_col = pe.col;
        s_ptr = pe.ptr;
        s_bmask = pe.bmask;
        s_tag = rtag_next;
        s_ap = 1'b0;
        if (p_own) s_cmd = CMD_PRE;
        else case (p_need)
            2'd0: begin s_cmd = p_q ? CMD_WR : CMD_RD; s_ap = ap_now; end
            2'd1: s_cmd = CMD_ACT;
            default: s_cmd = CMD_PRE;
        endcase
    end

    wire fire = s_valid && s_ready;
    wire fire_col = fire && !p_own && p_need == 2'd0;
    wire fire_wr = fire_col && p_q;
    wire fire_rd = fire_col && !p_q;
    assign iss_wr = fire_wr;
    assign iss_wr_slot = pe.slot;
    assign iss_rd = fire_rd;

    // counter events
    assign ev_hit = fire && !p_own && !pe.cls && p_need == 2'd0;
    assign ev_empty = fire && !p_own && !pe.cls && p_need == 2'd1;
    assign ev_conflict = fire && !p_own && !pe.cls && p_need == 2'd2;
    assign ev_age = fire && p_over;
    assign ev_raw = |(oldest_r & ~r_live_now);          // the oldest queued read is held by a write
    assign ev_turn = fire_col && last_dir_valid && (last_dir_wr != p_q);

    // ================================================================ queue update
    // block identity: bank / row / block-aligned column
    function automatic logic same_blk(logic [1:0] ab, logic [12:0] ar, logic [8:0] ac,
                                      logic [1:0] b, logic [12:0] r, logic [8:0] c);
        return ab == b && ar == r && ac == c;
    endfunction

    // a free slot for each queue (the lowest); the front end pushes only when the queue is not full
    function automatic logic [RD-1:0] r_free_slot(logic [RD-1:0] v);
        r_free_slot = '0;
        for (int i = RD - 1; i >= 0; i--) if (!v[i]) r_free_slot = RD'(1) << i;
    endfunction
    function automatic logic [WD-1:0] w_free_slot(logic [WD-1:0] v);
        w_free_slot = '0;
        for (int i = WD - 1; i >= 0; i--) if (!v[i]) w_free_slot = WD'(1) << i;
    endfunction

    logic [RD-1:0] r_new;
    logic [WD-1:0] w_new, w_gone;
    logic [WD-1:0] dep_new [2];          // the queued writes an arriving entry waits for
    always_comb begin
        r_new = rq_push ? r_free_slot(r_v) : '0;
        w_new = wq_push ? w_free_slot(w_v) : '0;
        w_gone = fire_wr ? p_w : '0;
        for (int q = 0; q < 2; q++)
            for (int j = 0; j < WD; j++)
                dep_new[q][j] = w_v[j] && !w_gone[j] &&
                                same_blk(wq[j].bank, wq[j].row, wq[j].col, cb_bank[q], cb_row[q], cb_col[q]);
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            r_v <= '0; w_v <= '0; wq_n <= '0; seq_ctr <= '0; drain <= 1'b0; close_asap <= '0;
            last_dir_wr <= 1'b0; last_dir_valid <= 1'b0;
            for (int i = 0; i < RD; i++) begin rq[i] <= '0; r_older[i] <= '0; r_dep[i] <= '0; end
            for (int i = 0; i < WD; i++) begin wq[i] <= '0; w_older[i] <= '0; w_dep[i] <= '0; end
        end else begin
            logic [NW-1:0] wn;
            // every per-slot register is written once per cycle (exclusive branches; see bug_postmortem.md #7)
            for (int i = 0; i < RD; i++) begin
                if (r_new[i]) begin
                    // an arrival: younger than every slot valid now, waiting for the matching queued writes
                    rq[i] <= '{seq: seq_ctr, born: now, bank: cb_bank[0], row: cb_row[0], col: cb_col[0],
                               ptr: cb_ptr[0], bmask: cb_bmask[0], cls: 1'b0, slot: 2'b00};
                    r_dep[i] <= dep_new[0];
                    r_older[i] <= '0;
                end else begin
                    // an issued write is no longer waited for; a valid slot is older than this cycle's arrival
                    r_dep[i] <= r_dep[i] & ~w_gone;
                    r_older[i] <= (r_older[i] & ~r_new) | (r_v[i] ? r_new : '0);
                    // the first command of an entry classifies it
                    if (fire && !p_own && p_r[i]) rq[i].cls <= 1'b1;
                end
            end
            for (int i = 0; i < WD; i++) begin
                if (w_new[i]) begin
                    wq[i] <= '{seq: seq_ctr + 8'(rq_push), born: now, bank: cb_bank[1], row: cb_row[1], col: cb_col[1],
                               ptr: cb_ptr[1], bmask: cb_bmask[1], cls: 1'b0, slot: cb_slot};
                    w_dep[i] <= dep_new[1];
                    w_older[i] <= '0;
                end else begin
                    w_dep[i] <= w_dep[i] & ~w_gone;
                    w_older[i] <= (w_older[i] & ~w_new) | (w_v[i] ? w_new : '0);
                    if (fire && !p_own && p_w[i]) wq[i].cls <= 1'b1;
                end
            end
            r_v <= (r_v & ~(fire_rd ? p_r : '0)) | r_new;
            w_v <= (w_v & ~w_gone) | w_new;
            seq_ctr <= seq_ctr + 8'(rq_push) + 8'(wq_push);
            // write drain hysteresis (FR-FCFS)
            wn = wq_n - NW'(fire_wr) + NW'(wq_push);
            wq_n <= wn;
            if (32'(wn) >= 32'(pol.wm_hi)) drain <= 1'b1;
            else if (32'(wn) <= 32'(pol.wm_lo)) drain <= 1'b0;
            // closed page: a column command that wanted auto-precharge but could not have it marks its bank
            for (int b = 0; b < 4; b++) begin
                if (fire && s_cmd == CMD_PRE && p_bank == 2'(b)) close_asap[b] <= 1'b0;
                if (fire_col && p_bank == 2'(b) && want_ap && !ap_now) close_asap[b] <= 1'b1;
            end
            if (fire_col) begin
                last_dir_wr <= p_q;
                last_dir_valid <= 1'b1;
            end
        end
    end

    // the refresh postponement and the address map are used elsewhere; seq and born of the served entry are
    // not outputs
    wire unused_pol = ^{pol.ref_postpone, pol.amap, pe.seq, pe.born, last_cmd.a[12:11], last_cmd.a[9:0]};

`ifndef SYNTHESIS
    // white-box taps for the controller testbench's coverage (dv/ctrl_env/tb_sdram_ctrl.sv): the read queue's
    // occupancy, and a column command served out of arrival order (another entry of its queue is older, or
    // the other queue's oldest entry arrived first)
    /* verilator lint_off UNUSEDSIGNAL */
    wire [5:0] tap_rq_n = 6'($countones(r_v));
    wire tap_reorder = fire_col && (p_q ? (p_w != oldest_w || (|r_v && older(r_seq(oldest_r), w_seq(oldest_w))))
                                        : (p_r != oldest_r || (|w_v && older(w_seq(oldest_w), r_seq(oldest_r)))));
    /* verilator lint_on UNUSEDSIGNAL */

    // bounded liveness (plan 4.6): under FR-FCFS no queued column burst waits more than AGE_MAX plus
    // AGE_SLACK cycles. Once overdue, the oldest overdue entry has priority and waits only for its own
    // timing, older overdue entries (at most the queue depth, each a few tens of cycles) and a forced
    // refresh episode (at most REF_POSTPONE + 1 refreshes), well under AGE_SLACK.
    // The check fires once per overdue entry, in the cycle its age first exceeds the bound (an age passes
    // through each value once; 16-bit, as now wraps): checked every cycle after that, one starved entry
    // printed millions of lines in a mutant run (a 961 MB log until the run's memory limit killed it).
    localparam int AGE_SLACK = 2048;
    always @(posedge clk) if (rst_n && pol.frfcfs) begin
        for (int i = 0; i < RD; i++)
            if (r_v[i]) assert (32'(16'(now - rq[i].born)) != 32'(pol.age_max) + AGE_SLACK + 1)
                else $error("[ASSERT] sched: read entry %0d waited %0d cycles (AGE_MAX %0d)", i, now - rq[i].born, pol.age_max);
        for (int i = 0; i < WD; i++)
            if (w_v[i]) assert (32'(16'(now - wq[i].born)) != 32'(pol.age_max) + AGE_SLACK + 1)
                else $error("[ASSERT] sched: write entry %0d waited %0d cycles (AGE_MAX %0d)", i, now - wq[i].born, pol.age_max);
    end
    // a column command's row is open (the selection only picks hits for column commands)
    always @(posedge clk) if (rst_n && fire_col)
        assert (bank_open[p_bank] && bank_row[p_bank] == pe.row) else $error("[ASSERT] sched: column command to a closed row");
    // a presented command is exactly the stage-1 view of its entry: need and bank agree with this cycle's state
    always @(posedge clk) if (rst_n && s_valid && !p_own)
        assert (p_need == need_of(p_bank, pe.row)) else $error("[ASSERT] sched: stale need for bank %0d", p_bank);
    // one slot chosen at most; the queues never overflow; the age matrix is consistent
    always @(posedge clk) if (rst_n) begin
        assert ($onehot0({sel_r, sel_w})) else $error("[ASSERT] sched: two slots selected");
        // the presented entry is still queued (it can leave only by being taken)
        assert (!p_v || p_own || |(p_r & r_v) || |(p_w & w_v)) else $error("[ASSERT] sched: presented entry not queued");
        assert (p_v || (p_r == '0 && p_w == '0)) else $error("[ASSERT] sched: slot without a presented command");
        assert (!(rq_push && rq_full)) else $error("[ASSERT] sched: read queue overflow");
        assert (!(wq_push && wq_full)) else $error("[ASSERT] sched: write queue overflow");
        assert (!(|r_v) || $onehot(oldest_r)) else $error("[ASSERT] sched: no single oldest read");
        assert (!(|w_v) || $onehot(oldest_w)) else $error("[ASSERT] sched: no single oldest write");
    end
`endif
endmodule

`default_nettype wire
