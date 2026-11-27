// sdram_front: the AXI4 front end (docs/design.md 3, 4).
//
//  Writes: AW is accepted when the write table has a slot and the write buffer can hold the whole burst
//  (or at once for an illegal burst, which takes no buffer). W beats fill the buffer in AW order with
//  their strobes (36-bit words: data and WSTRB). When a burst's last beat is in, the write splitter cuts
//  it into column bursts, one per cycle, into the scheduler's write queue. B is sent, in AW order, once
//  the whole burst is buffered AND split (so any later read sees its column bursts in the write queue:
//  docs/design.md 3.3 and 4). Buffer space returns in AW order once every column burst of the oldest
//  write has been issued and its data has left the buffer (a short settle count after the last issue).
//  Reads: AR is accepted when the read table has a slot and the reorder buffer can hold the whole burst
//  (illegal bursts take none). The read splitter feeds the read queue in AR order. A READ issued by the
//  scheduler takes a tag; its beats come back from the back end with that tag and are written into the
//  reorder buffer at the tag's position (half-words on x16). R beats leave in acceptance order through a
//  2-entry output FIFO, as soon as each word is present; illegal reads return zeros with SLVERR.
//  Pointers into the buffers are in DQ beats ("units": half-words on x16, words on x32), so a column
//  burst of any size and alignment maps to buffer positions the same way.
`default_nettype none

module sdram_front
    import sdram_pkg::*;
#(
    parameter int          DQ_WIDTH = 16,
    parameter int          ID_W     = 4,
    parameter int          ROB_AW   = 9,           // 512 words
    parameter int          WB_AW    = 9,
    parameter logic [31:0] BASE     = 32'h9000_0000,
    parameter int          NTAG     = 16,
    localparam int         UNIT_W   = (DQ_WIDTH == 16) ? 1 : 2,          // log2 bytes per unit
    localparam int         RP_W     = ROB_AW + 2 - UNIT_W,               // unit pointer widths
    localparam int         WP_W     = WB_AW + 2 - UNIT_W,
    localparam int         PW       = (RP_W > WP_W) ? RP_W : WP_W,      // queue entry pointer width
    localparam int         TAG_W    = $clog2(NTAG),
    localparam int         DEV_LOG2 = (DQ_WIDTH == 16) ? 25 : 26
) (
    input  wire logic                clk,
    input  wire logic                rst_n,
    input  wire logic                accept_ok,      // INIT_DONE, ENABLE, no reload / forced refresh
    input  wire logic [1:0]          bl_code,
    input  wire logic [1:0]          amap,
    input  wire logic [15:0]         now,            // free-running cycle count (queue ages)
    // AXI4 slave
    input  wire logic [ID_W-1:0]     s_axi_awid,
    input  wire logic [31:0]         s_axi_awaddr,
    input  wire logic [7:0]          s_axi_awlen,
    input  wire logic [2:0]          s_axi_awsize,
    input  wire logic [1:0]          s_axi_awburst,
    input  wire logic                s_axi_awvalid,
    output logic                     s_axi_awready,
    input  wire logic [31:0]         s_axi_wdata,
    input  wire logic [3:0]          s_axi_wstrb,
    input  wire logic                s_axi_wlast,
    input  wire logic                s_axi_wvalid,
    output logic                     s_axi_wready,
    output logic [ID_W-1:0]          s_axi_bid,
    output logic [1:0]               s_axi_bresp,
    output logic                     s_axi_bvalid,
    input  wire logic                s_axi_bready,
    input  wire logic [ID_W-1:0]     s_axi_arid,
    input  wire logic [31:0]         s_axi_araddr,
    input  wire logic [7:0]          s_axi_arlen,
    input  wire logic [2:0]          s_axi_arsize,
    input  wire logic [1:0]          s_axi_arburst,
    input  wire logic                s_axi_arvalid,
    output logic                     s_axi_arready,
    output logic [ID_W-1:0]          s_axi_rid,
    output logic [31:0]              s_axi_rdata,
    output logic [1:0]               s_axi_rresp,
    output logic                     s_axi_rlast,
    output logic                     s_axi_rvalid,
    input  wire logic                s_axi_rready,
    // column bursts to the scheduler's queues
    output logic                     rq_push,
    output logic                     wq_push,
    input  wire logic                rq_full,
    input  wire logic                wq_full,
    output logic [1:0]               cb_bank [2],    // [0] read, [1] write
    output logic [12:0]              cb_row [2],
    output logic [8:0]               cb_col [2],
    output logic [PW-1:0]            cb_ptr [2],     // unit pointer of the block's first beat (ROB / write buffer)
    output logic [DQ_WIDTH-1:0]      cb_bmask [2],   // bytes of the block that belong to the request
    output logic [1:0]               cb_slot,        // write: write-table slot (chunk accounting)
    // scheduler events
    input  wire logic                iss_wr,         // a WRITE column command was issued
    input  wire logic [1:0]          iss_wr_slot,
    input  wire logic                iss_rd,         // a READ was issued with tag rtag_next
    input  wire logic [RP_W-1:0]     iss_rd_ptr,
    input  wire logic [DQ_WIDTH-1:0] iss_rd_bmask,
    output logic                     rtag_avail,
    output logic [TAG_W-1:0]         rtag_next,
    // read beats from the back end
    input  wire logic                rd_valid,
    input  wire logic [TAG_W-1:0]    rd_tag,
    input  wire logic [2:0]          rd_beat,
    input  wire logic [DQ_WIDTH-1:0] rd_data,
    // write buffer read port for the back end's streamer (unit address -> word)
    input  wire logic [WB_AW-1:0]    wb_raddr,
    output logic [35:0]              wb_rdata,       // {strobes, data}
    // status and counter events
    output logic                     busy,           // anything accepted and not finished
    output logic                     ev_err_burst,
    output logic                     ev_err_range,
    output logic                     ev_slverr,
    output logic                     ev_rd_done,
    output logic                     ev_wr_done,
    output logic                     ev_rlat,
    output logic [15:0]              ev_rlat_cycles
);
    localparam int BPB = DQ_WIDTH / 8;
    localparam int NRD = 8, NWR = 4;
    localparam int ROB_N = 1 << ROB_AW, WB_N = 1 << WB_AW;

    logic [2:0] cb_log2;                               // column-burst size in bytes, log2
    assign cb_log2 = 3'(bl_code) + 3'(UNIT_W);

    function automatic logic legal_burst(logic [2:0] size, logic [1:0] burst);
        return size == 3'd2 && burst == 2'b01;
    endfunction

    function automatic logic in_range(logic [31:0] addr, logic [7:0] len);
        logic [32:0] off = 33'(addr) - 33'(BASE);
        logic [33:0] last = 34'(off) + 34'({len, 2'b00}) + 34'd3;
        return (addr >= BASE) && (last < 34'(1) << DEV_LOG2);
    endfunction

    // ================================================================= write side
    typedef struct packed {
        logic [ID_W-1:0]   id;
        logic [WB_AW-1:0]  ptr;          // buffer word of beat 0
        logic [25:0]       off;          // byte offset in the device
        logic [7:0]        len;
        logic              err;
        logic [8:0]        chunks;       // column bursts queued and not yet issued
        logic [8:0]        wcnt;         // W beats received
        logic              wdone;
        logic              split;
        logic              bsent;
        logic [3:0]        settle;
    } wr_t;
    wr_t wt [NWR];
    logic [1:0] w_head, w_tail, w_cur, w_spl, w_b;    // free, accept, W fill, split, B order
    logic [2:0] w_cnt;
    logic [WB_AW:0] wb_used;
    logic [WB_AW-1:0] wb_tail;

    logic aw_legal, aw_inr, aw_take;
    assign aw_legal = legal_burst(s_axi_awsize, s_axi_awburst);
    assign aw_inr = in_range(s_axi_awaddr, s_axi_awlen);
    assign s_axi_awready = accept_ok && (w_cnt < 3'(NWR)) &&
                           (!(aw_legal && aw_inr) || (WB_AW + 1)'(WB_N) - wb_used >= (WB_AW + 1)'(s_axi_awlen) + 1);
    assign aw_take = s_axi_awvalid && s_axi_awready;

    // W fills the oldest burst not yet complete
    logic w_have;
    assign w_have = (w_cur != w_tail) || (w_cnt == 3'(NWR) && !wt[w_cur].wdone);
    assign s_axi_wready = w_have && !wt[w_cur].wdone;

    logic [35:0] wbuf [WB_N];
    always_ff @(posedge clk) begin
        if (s_axi_wvalid && s_axi_wready && !wt[w_cur].err)
            wbuf[wt[w_cur].ptr + WB_AW'(wt[w_cur].wcnt)] <= {s_axi_wstrb, s_axi_wdata};
        wb_rdata <= wbuf[wb_raddr];
    end

    // write splitter: oldest complete burst not yet split
    logic ws_active;
    // Splitter positions are byte offsets one bit wider than the device (27 bits): the end of the last
    // column burst of the device is 2**26 on x32 and must not wrap to 0.
    logic [26:0] ws_cur, ws_end, w_stop;
    logic ws_go;
    assign ws_go = (w_spl != w_tail || w_cnt == 3'(NWR)) && wt[w_spl].wdone && !wt[w_spl].split && !wt[w_spl].err;

    // one splitter step: the block containing cur
    function automatic void block_of(input logic [26:0] cur, input logic [26:0] stop, input logic [2:0] lg,
                                     output logic [26:0] blk, output logic [26:0] nxt,
                                     output logic [DQ_WIDTH-1:0] bmask);
        logic [26:0] size = 27'd1 << lg;
        logic [26:0] blk_end;
        blk = cur & ~(size - 27'd1);
        blk_end = blk + size;
        nxt = (stop < blk_end) ? stop : blk_end;
        for (int i = 0; i < DQ_WIDTH; i++)
            bmask[i] = (27'(i) < size) && (blk + 27'(i) >= cur) && (blk + 27'(i) < nxt);
    endfunction

    logic [26:0] w_blk, w_nxt;
    logic [DQ_WIDTH-1:0] w_bm;
    logic [26:0] w_from;
    assign w_from = ws_active ? ws_cur : 27'(wt[w_spl].off);
    assign w_stop = ws_active ? ws_end : 27'(wt[w_spl].off) + 27'({wt[w_spl].len, 2'b00}) + 27'd4;
    always_comb block_of(w_from, w_stop, cb_log2, w_blk, w_nxt, w_bm);

    logic [1:0] w_bank; logic [12:0] w_row; logic [8:0] w_col;
    addr_map #(.DQ_WIDTH(DQ_WIDTH)) u_wmap (.off(w_blk[25:0]), .map(amap), .bank(w_bank), .row(w_row), .col(w_col));

    assign wq_push = ws_go && !wq_full;
    assign cb_bank[1] = w_bank;
    assign cb_row[1] = w_row;
    assign cb_col[1] = w_col;
    assign cb_bmask[1] = w_bm;
    // unit pointer of the block start: buffer position of beat 0 plus (block start - burst start) in units
    assign cb_ptr[1] = PW'(WP_W'({wt[w_spl].ptr, {(2 - UNIT_W){1'b0}}}) +
                           WP_W'(signed'(w_blk - 27'(wt[w_spl].off)) >>> UNIT_W));
    assign cb_slot = w_spl;

    // B in AW order
    assign s_axi_bvalid = (w_b != w_tail || w_cnt == 3'(NWR)) && !wt[w_b].bsent && wt[w_b].wdone &&
                          (wt[w_b].err || wt[w_b].split);
    assign s_axi_bid = wt[w_b].id;
    assign s_axi_bresp = wt[w_b].err ? 2'b10 : 2'b00;

    // free in AW order
    logic w_free;
    assign w_free = (w_cnt != 0) && wt[w_head].bsent && wt[w_head].chunks == 0 && wt[w_head].settle == 0;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            w_head <= '0; w_tail <= '0; w_cur <= '0; w_spl <= '0; w_b <= '0; w_cnt <= '0;
            wb_used <= '0; wb_tail <= '0;
            ws_active <= 1'b0; ws_cur <= '0; ws_end <= '0;
            for (int i = 0; i < NWR; i++) wt[i] <= '0;
        end else begin
            // accept
            if (aw_take) begin
                wt[w_tail] <= '{id: s_axi_awid, ptr: wb_tail, off: 26'(s_axi_awaddr - BASE), len: s_axi_awlen,
                                err: !(aw_legal && aw_inr), chunks: '0, wcnt: '0, wdone: 1'b0, split: 1'b0,
                                bsent: 1'b0, settle: '0};
                w_tail <= w_tail + 2'd1;
                if (aw_legal && aw_inr) wb_tail <= wb_tail + WB_AW'(s_axi_awlen) + WB_AW'(1);
            end
            // W beats
            if (s_axi_wvalid && s_axi_wready) begin
                wt[w_cur].wcnt <= wt[w_cur].wcnt + 9'd1;
                if (wt[w_cur].wcnt == 9'(wt[w_cur].len)) begin
                    wt[w_cur].wdone <= 1'b1;
                    w_cur <= w_cur + 2'd1;
                end
            end
            // split
            if (wq_push) begin
                wt[w_spl].chunks <= wt[w_spl].chunks + 9'd1 - 9'(iss_wr && iss_wr_slot == w_spl);
                if (w_nxt == w_stop) begin
                    ws_active <= 1'b0;
                    wt[w_spl].split <= 1'b1;
                    w_spl <= w_spl + 2'd1;
                end else begin
                    if (!ws_active) ws_end <= w_stop;
                    ws_active <= 1'b1;
                    ws_cur <= w_nxt;
                end
            end else if ((w_spl != w_tail || w_cnt == 3'(NWR)) && wt[w_spl].wdone && wt[w_spl].err && !wt[w_spl].split) begin
                wt[w_spl].split <= 1'b1;            // illegal bursts are "split" into nothing
                w_spl <= w_spl + 2'd1;
            end
            // issued column bursts
            for (int i = 0; i < NWR; i++) begin
                if (wt[i].settle != 0) wt[i].settle <= wt[i].settle - 4'd1;
                if (iss_wr && iss_wr_slot == 2'(i)) begin
                    if (!(wq_push && w_spl == 2'(i))) wt[i].chunks <= wt[i].chunks - 9'd1;
                    wt[i].settle <= 4'd12;          // the streamer reads its data for up to BL + 2 cycles
                end
            end
            // B
            if (s_axi_bvalid && s_axi_bready) begin
                wt[w_b].bsent <= 1'b1;
                w_b <= w_b + 2'd1;
            end
            // free
            if (w_free) w_head <= w_head + 2'd1;
            w_cnt <= w_cnt + 3'(aw_take) - 3'(w_free);
            wb_used <= wb_used + ((aw_take && aw_legal && aw_inr) ? (WB_AW + 1)'(s_axi_awlen) + 1 : '0)
                               - ((w_free && !wt[w_head].err) ? (WB_AW + 1)'(wt[w_head].len) + 1 : '0);
        end
    end

    // ================================================================= read side
    typedef struct packed {
        logic [ID_W-1:0]   id;
        logic [ROB_AW-1:0] ptr;
        logic [25:0]       off;
        logic [7:0]        len;
        logic              err;
        logic              split;
        logic [15:0]       t_acc;
    } rd_t;
    rd_t rt [NRD];
    logic [2:0] r_head, r_tail, r_spl;
    logic [3:0] r_cnt;
    logic [ROB_AW:0] rob_used;
    logic [ROB_AW-1:0] rob_tail;

    logic ar_legal, ar_inr, ar_take;
    assign ar_legal = legal_burst(s_axi_arsize, s_axi_arburst);
    assign ar_inr = in_range(s_axi_araddr, s_axi_arlen);
    assign s_axi_arready = accept_ok && (r_cnt < 4'(NRD)) &&
                           (!(ar_legal && ar_inr) || (ROB_AW + 1)'(ROB_N) - rob_used >= (ROB_AW + 1)'(s_axi_arlen) + 1);
    assign ar_take = s_axi_arvalid && s_axi_arready;

    // read splitter
    logic rs_active;
    logic [26:0] rs_cur, rs_end;
    logic rs_go;
    assign rs_go = (r_spl != r_tail || r_cnt == 4'(NRD)) && !rt[r_spl].split && !rt[r_spl].err;
    logic [26:0] r_blk, r_nxt, r_stop;
    logic [DQ_WIDTH-1:0] r_bm;
    assign r_stop = rs_active ? rs_end : 27'(rt[r_spl].off) + 27'({rt[r_spl].len, 2'b00}) + 27'd4;
    always_comb block_of(rs_active ? rs_cur : 27'(rt[r_spl].off), r_stop, cb_log2, r_blk, r_nxt, r_bm);
    logic [1:0] r_bank; logic [12:0] r_row; logic [8:0] r_col;
    addr_map #(.DQ_WIDTH(DQ_WIDTH)) u_rmap (.off(r_blk[25:0]), .map(amap), .bank(r_bank), .row(r_row), .col(r_col));

    assign rq_push = rs_go && !rq_full;
    assign cb_bank[0] = r_bank;
    assign cb_row[0] = r_row;
    assign cb_col[0] = r_col;
    assign cb_bmask[0] = r_bm;
    assign cb_ptr[0] = PW'(RP_W'({rt[r_spl].ptr, {(2 - UNIT_W){1'b0}}}) +
                             RP_W'(signed'(r_blk - 27'(rt[r_spl].off)) >>> UNIT_W));

    // tag table: READs in flight between issue and their last beat
    logic [NTAG-1:0] tag_busy;
    logic [RP_W-1:0] tag_ptr [NTAG];
    logic [DQ_WIDTH-1:0] tag_bm [NTAG];
    logic [3:0] bl;
    assign bl = bl_beats(bl_code);
    always_comb begin
        rtag_avail = 1'b0;
        rtag_next = '0;
        for (int i = NTAG - 1; i >= 0; i--)
            if (!tag_busy[i]) begin rtag_avail = 1'b1; rtag_next = TAG_W'(i); end
    end

    // reorder buffer: data (BRAM, byte writes) and per-word presence of each half (x16) / the word (x32)
    logic [31:0] rob [ROB_N];
    logic [1:0] present [ROB_N];
    logic [RP_W-1:0] rb_unit;
    logic [ROB_AW-1:0] rb_word;
    logic [3:0] rb_be;
    logic [31:0] rb_d;
    logic [BPB-1:0] rb_bm;
    assign rb_unit = tag_ptr[rd_tag] + RP_W'(rd_beat);
    assign rb_bm = tag_bm[rd_tag][BPB * rd_beat +: BPB];
    generate
        if (DQ_WIDTH == 16) begin : g_rb16
            assign rb_word = rb_unit[RP_W-1:1];
            assign rb_be = rb_unit[0] ? {rb_bm, 2'b00} : {2'b00, rb_bm};
            assign rb_d = {rd_data, rd_data};
        end else begin : g_rb32
            assign rb_word = rb_unit;
            assign rb_be = rb_bm;
            assign rb_d = rd_data;
        end
    endgenerate

    // R path: fetch present words in acceptance order into a 2-entry FIFO
    logic [2:0] f_ent;                      // read-table entry being fetched (== r_head)
    logic [8:0] f_beat;
    logic f_pipe;                           // BRAM read in flight this cycle
    logic [ID_W-1:0] f_id_q;
    logic f_last_q, f_err_q, f_first_q;
    logic [15:0] f_tacc_q;
    logic [31:0] rob_q;
    typedef struct packed { logic [ID_W-1:0] id; logic [31:0] data; logic err; logic last; logic first;
                            logic [15:0] t_acc; } rbeat_t;
    rbeat_t ofifo [2];
    logic [1:0] o_cnt;
    logic o_rd, o_wr;
    logic [ROB_AW-1:0] f_word;
    logic f_ok, f_go;
    assign f_word = rt[f_ent].ptr + ROB_AW'(f_beat);
    assign f_ok = (r_cnt != 0) && (rt[f_ent].err || present[f_word] == 2'b11);
    assign f_go = f_ok && (32'(o_cnt) + 32'(f_pipe) < 2 || (o_rd && 32'(o_cnt) + 32'(f_pipe) < 3));

    assign s_axi_rvalid = (o_cnt != 0);
    assign s_axi_rid = ofifo[0].id;
    assign s_axi_rdata = ofifo[0].err ? 32'h0 : ofifo[0].data;
    assign s_axi_rresp = ofifo[0].err ? 2'b10 : 2'b00;
    assign s_axi_rlast = ofifo[0].last;
    assign o_rd = s_axi_rvalid && s_axi_rready;
    assign o_wr = f_pipe;

    always_ff @(posedge clk) begin
        if (rd_valid && rb_bm != 0)
            for (int b = 0; b < 4; b++) if (rb_be[b]) rob[rb_word][8 * b +: 8] <= rb_d[8 * b +: 8];
        rob_q <= rob[f_word];
    end

    logic r_pop;
    assign r_pop = f_go && f_beat == 9'(rt[f_ent].len);

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            r_head <= '0; r_tail <= '0; r_spl <= '0; r_cnt <= '0; rob_used <= '0; rob_tail <= '0;
            rs_active <= 1'b0; rs_cur <= '0; rs_end <= '0;
            tag_busy <= '0;
            for (int i = 0; i < NRD; i++) rt[i] <= '0;
            for (int i = 0; i < NTAG; i++) begin tag_ptr[i] <= '0; tag_bm[i] <= '0; end
            for (int i = 0; i < ROB_N; i++) present[i] <= 2'b00;
            f_ent <= '0; f_beat <= '0; f_pipe <= 1'b0; f_id_q <= '0; f_last_q <= 1'b0; f_err_q <= 1'b0;
            f_first_q <= 1'b0; f_tacc_q <= '0;
            o_cnt <= '0;
            for (int i = 0; i < 2; i++) ofifo[i] <= '0;
        end else begin
            if (ar_take) begin
                rt[r_tail] <= '{id: s_axi_arid, ptr: rob_tail, off: 26'(s_axi_araddr - BASE), len: s_axi_arlen,
                                err: !(ar_legal && ar_inr), split: 1'b0, t_acc: now};
                r_tail <= r_tail + 3'd1;
                if (ar_legal && ar_inr) rob_tail <= rob_tail + ROB_AW'(s_axi_arlen) + ROB_AW'(1);
            end
            // split
            if (rq_push) begin
                if (r_nxt == r_stop) begin
                    rs_active <= 1'b0;
                    rt[r_spl].split <= 1'b1;
                    r_spl <= r_spl + 3'd1;
                end else begin
                    if (!rs_active) rs_end <= r_stop;
                    rs_active <= 1'b1;
                    rs_cur <= r_nxt;
                end
            end else if ((r_spl != r_tail || r_cnt == 4'(NRD)) && !rt[r_spl].split && rt[r_spl].err) begin
                rt[r_spl].split <= 1'b1;
                r_spl <= r_spl + 3'd1;
            end
            // tags
            if (iss_rd) begin
                tag_busy[rtag_next] <= 1'b1;
                tag_ptr[rtag_next] <= iss_rd_ptr;
                tag_bm[rtag_next] <= iss_rd_bmask;
            end
            if (rd_valid && 4'(rd_beat) == bl - 4'd1) tag_busy[rd_tag] <= 1'b0;
            // presence: a beat with requested bytes marks its half (x16) or its word (x32) present
            if (rd_valid && rb_bm != 0) begin
                if (DQ_WIDTH == 16) present[rb_word][rb_unit[0]] <= 1'b1;
                else present[rb_word] <= 2'b11;
            end
            // fetch
            f_pipe <= f_go;
            if (f_go) begin
                if (!rt[f_ent].err) present[f_word] <= 2'b00;
                f_id_q <= rt[f_ent].id;
                f_last_q <= (f_beat == 9'(rt[f_ent].len));
                f_err_q <= rt[f_ent].err;
                f_first_q <= (f_beat == 0);
                f_tacc_q <= rt[f_ent].t_acc;
                if (r_pop) begin
                    f_beat <= '0;
                    f_ent <= f_ent + 3'd1;
                    r_head <= r_head + 3'd1;
                end else
                    f_beat <= f_beat + 9'd1;
            end
            // output FIFO
            if (o_rd) ofifo[0] <= ofifo[1];
            if (o_wr) begin
                logic slot;
                slot = 1'(o_cnt - 2'(o_rd));       // 0 or 1: f_go leaves room
                ofifo[slot] <= '{id: f_id_q, data: rob_q, err: f_err_q, last: f_last_q, first: f_first_q,
                                 t_acc: f_tacc_q};
            end
            o_cnt <= o_cnt + 2'(o_wr) - 2'(o_rd);
            r_cnt <= r_cnt + 4'(ar_take) - 4'(r_pop);
            rob_used <= rob_used + ((ar_take && ar_legal && ar_inr) ? (ROB_AW + 1)'(s_axi_arlen) + 1 : '0)
                                 - ((o_rd && !ofifo[0].err) ? (ROB_AW + 1)'(1) : '0);
        end
    end

    // ================================================================= status and events
    assign busy = (w_cnt != 0) || (r_cnt != 0) || (o_cnt != 0) || f_pipe || (tag_busy != 0);
    assign ev_err_burst = (aw_take && !aw_legal) || (ar_take && !ar_legal);
    assign ev_err_range = (aw_take && aw_legal && !aw_inr) || (ar_take && ar_legal && !ar_inr);
    assign ev_slverr = (s_axi_bvalid && s_axi_bready && wt[w_b].err) || (o_rd && ofifo[0].err && ofifo[0].last);
    assign ev_rd_done = o_rd && ofifo[0].last;
    assign ev_wr_done = s_axi_bvalid && s_axi_bready;
    assign ev_rlat = o_rd && ofifo[0].first;
    assign ev_rlat_cycles = now - ofifo[0].t_acc;

`ifndef SYNTHESIS
    // WLAST is not needed (the beat count comes from AWLEN) but must agree with it (AXI4 A3.4.1)
    always @(posedge clk) if (rst_n && s_axi_wvalid && s_axi_wready)
        assert (s_axi_wlast == (wt[w_cur].wcnt == 9'(wt[w_cur].len)))
        else $error("[ASSERT] front: WLAST does not match AWLEN");
    // the reorder buffer is never overwritten before it is read: a returning beat's half-word (x16) or
    // word (x32) is not already present
    always @(posedge clk) if (rst_n && rd_valid && rb_bm != 0)
        assert (DQ_WIDTH == 16 ? !present[rb_word][rb_unit[0]] : present[rb_word] == 2'b00)
        else $error("[ASSERT] front: reorder buffer word %0d overwritten before it was read", rb_word);
    // the output FIFO never holds more than two beats
    always @(posedge clk) if (rst_n) assert (o_cnt <= 2'd2) else $error("[ASSERT] front: R FIFO overflow");
`endif
endmodule

`default_nettype wire
