// sdram_backend: command arbitration, the command pipeline, write-data streaming and read capture
// (docs/design.md 5.5, 5.6, 7). Everything device-facing that is not a scheduling decision.
//
//  - Arbitration, one command per cycle: init_seq (power-up, mode reload) > refresh_ctrl > scheduler.
//    The scheduler is held (sched_hold) while initialisation or a reload owns the bus, a refresh is
//    forced, or a refresh has issued its PRECHARGE ALL and not yet its AUTO REFRESH (committed); it only
//    presents commands that sdram_timing allows (checked by assertions here).
//  - Pipeline: the chosen command is registered in stage 1 (edge E), stage 2 (E + 1), and the PHY's
//    output registers (E + 2).
//  - Write data: a WRITE in stage 1 starts the streamer, which presents the write buffer address of
//    beat k in cycle k after E (the BRAM reads it at the next edge); the beat's half-word select and its
//    burst mask are registered alongside, so beat k reaches the PHY together with the command for k = 0
//    and on the following edges after it. Positions are in DQ beats: x16 beat k is half (p + k)[0] of word
//    (p + k) >> 1, x32 beat k is word p + k. A byte is masked (DQM high) if it is outside the request or
//    its WSTRB bit, stored with the word in the buffer, is 0.
//  - Read capture: the device registers a READ one edge after the PHY registers it (E + 3), and beat k
//    is valid at device edge E + 3 + CL + k (data sheet p. 50); the PHY samples DQ at that edge and the
//    sample is readable in the following cycle. A timing wheel, loaded when the READ is in stage 1,
//    marks the cycle in which beat 0's sample is readable (3 + CL + RD_EXTRA cycles after the cycle
//    stage 1 holds the READ); the beat generator then labels BL samples with the read's tag and beat.
`default_nettype none

module sdram_backend
    import sdram_pkg::*;
#(
    parameter int DQ_WIDTH  = 16,
    parameter int INIT_WAIT = 12500,
    parameter int WB_AW     = 9,          // write buffer word address bits
    localparam int WP_W     = WB_AW + (DQ_WIDTH == 16 ? 1 : 0),   // write pointer in DQ beats
    parameter int TAG_W     = 9,          // read tag width (the front end's reorder-buffer index)
    parameter int RD_EXTRA  = 0           // extra capture delay (board round trip), cycles
) (
    input  wire logic                  clk,
    input  wire logic                  rst_n,
    input  wire timing_t               tm,
    input  wire mode_t                 mode,            // MODE register (loaded by the next LMR)
    output mode_t                      mode_active,     // what the device was last loaded with
    input  wire logic [3:0]            ref_postpone,
    input  wire logic                  reload_req,
    input  wire logic                  idle,            // front end: nothing queued, split or in flight
    // scheduler command (presented only when legal)
    input  wire logic                  s_valid,
    input  wire cmd_e                  s_cmd,           // CMD_ACT, CMD_PRE, CMD_RD, CMD_WR
    input  wire logic [1:0]            s_ba,
    input  wire logic [12:0]           s_row,
    input  wire logic [8:0]            s_col,
    input  wire logic                  s_ap,
    input  wire logic [WP_W-1:0]       s_wptr,          // write: buffer position (DQ beats) of the block's first beat
    input  wire logic [DQ_WIDTH-1:0]   s_bmask,         // byte enables of the block (bit per byte)
    input  wire logic [TAG_W-1:0]      s_tag,           // read: returned with every beat
    output logic                       s_ready,         // the command was taken this cycle
    output logic                       sched_hold,
    // timing state for the scheduler
    output logic [3:0]                 bank_open,
    output logic [12:0]                bank_row [4],
    output logic [3:0]                 act_ok,
    output logic [3:0]                 rw_ok,
    output logic [3:0]                 pre_ok,
    output logic [3:0]                 ap_rd_ok,
    output logic [3:0]                 ap_wr_ok,
    output logic [13:0]                open_age [4],
    output logic [7:0]                 idle_age [4],
    output logic                       rd_ok,
    output logic                       wr_ok,
    output logic [3:0]                 act_ok_in2,       // the permissions two cycles ahead (sdram_timing)
    output logic [3:0]                 rw_ok_in2,
    output logic [3:0]                 pre_ok_in2,
    output logic                       rd_ok_in2,
    output logic                       wr_ok_in2,
    output sd_cmd_t                    last_cmd,        // the command issued last cycle, by any source (stage 1)
    // write buffer read port (1-cycle BRAM)
    output logic [WB_AW-1:0]           wb_raddr,
    input  wire logic [35:0]           wb_rdata,        // {WSTRB, data}
    // read beats
    output logic                       rd_valid,
    output logic [TAG_W-1:0]           rd_tag,
    output logic [2:0]                 rd_beat,
    output logic [DQ_WIDTH-1:0]        rd_data,
    // status and counter events
    output logic                       init_done,
    output logic                       reload_pending,
    output logic                       ref_forcing,
    output logic [4:0]                 ref_max_owed,
    output logic [4:0]                 ref_owed,
    output logic                       ev_cmd,          // a command was issued (stage 1 loaded)
    output cmd_e                       ev_cmd_kind,
    output logic                       ev_ap,
    output logic                       ev_all,
    output logic                       ev_init,         // issued by init_seq (not counted as traffic)
    output logic [1:0]                 ev_data,         // {read beat captured, write beat launched}: one DQ cycle each
    // pins
    output logic                       sdram_clk,
    output logic                       sdram_cke,
    output logic                       sdram_cs_n,
    output logic                       sdram_ras_n,
    output logic                       sdram_cas_n,
    output logic                       sdram_we_n,
    output logic [1:0]                 sdram_ba,
    output logic [12:0]                sdram_a,
    output logic [DQ_WIDTH/8-1:0]      sdram_dqm,
    inout  wire  [DQ_WIDTH-1:0]        sdram_dq
);
    localparam int BPB = DQ_WIDTH / 8;                    // bytes per beat

    // ---------------------------------------------------------------- timing engine
    logic in_req, in_taken, in_own;
    cmd_e in_cmd;
    logic iss_valid, iss_ap, iss_all;
    cmd_e iss_cmd;
    logic [1:0] iss_ba;
    logic [12:0] iss_a;
    logic bus_ok, all_closed, prea_ok;

    // The device's mode changes only when a LOAD MODE REGISTER is issued; until then the timing, the write
    // streamer and the read capture keep using the mode the device actually has.
    mode_t mode_q;
    assign mode_active = mode_q;
    always_ff @(posedge clk or negedge rst_n)
        if (!rst_n) mode_q <= mode;
        else if (in_req && in_cmd == CMD_LMR) mode_q <= mode;

    sdram_timing u_timing (
        .clk, .rst_n, .tm, .mode(mode_q),
        .iss_valid, .iss_cmd, .iss_ba, .iss_row(iss_a), .iss_ap, .iss_all,
        .bank_open, .bank_row, .act_ok, .rw_ok, .pre_ok, .ap_rd_ok, .ap_wr_ok, .open_age, .idle_age,
        .rd_ok, .wr_ok, .bus_ok, .all_closed, .prea_ok, .act_ok_in2, .rw_ok_in2, .pre_ok_in2, .rd_ok_in2, .wr_ok_in2);

    // ---------------------------------------------------------------- init and refresh
    logic [12:0] in_a;
    logic rf_req, rf_taken;
    cmd_e rf_cmd;
    logic [12:0] rf_a;

    init_seq #(.INIT_WAIT(INIT_WAIT)) u_init (
        .clk, .rst_n, .mode, .reload_req, .idle, .prea_ok, .all_closed, .bus_ok,
        .req(in_req), .req_cmd(in_cmd), .req_a(in_a), .req_taken(in_taken), .init_done, .reload_pending,
        .own_bus(in_own));

    refresh_ctrl u_ref (
        .clk, .rst_n, .enable(init_done), .trefi(tm.trefi), .postpone(ref_postpone), .idle,
        .bank_open, .prea_ok, .all_closed,
        .req(rf_req), .req_cmd(rf_cmd), .req_a(rf_a), .req_taken(rf_taken), .forcing(ref_forcing), .commit(ref_commit),
        .owed(ref_owed), .max_owed(ref_max_owed));

    // ---------------------------------------------------------------- arbitration
    logic ref_commit;
    assign sched_hold = in_own || ref_forcing || ref_commit;
    assign in_taken = in_req;
    assign rf_taken = rf_req && !in_req;
    assign s_ready = s_valid && !in_req && !rf_req && !sched_hold;

    always_comb begin
        iss_valid = 1'b0; iss_cmd = CMD_NOP; iss_ba = '0; iss_a = '0; iss_ap = 1'b0; iss_all = 1'b0;
        if (in_req) begin
            iss_valid = 1'b1; iss_cmd = in_cmd; iss_a = in_a; iss_all = (in_cmd == CMD_PRE);
        end else if (rf_req) begin
            iss_valid = 1'b1; iss_cmd = rf_cmd; iss_a = rf_a; iss_all = (rf_cmd == CMD_PRE);
        end else if (s_ready) begin
            iss_valid = 1'b1; iss_cmd = s_cmd; iss_ba = s_ba; iss_ap = s_ap;
            iss_a = (s_cmd == CMD_ACT) ? s_row : {2'b00, s_ap, 1'b0, s_col};   // A10 = auto-precharge
        end
    end

    // ---------------------------------------------------------------- command pipeline
    sd_cmd_t s1, s2;
    logic s1_wr, s1_rd;
    logic [WP_W-1:0] s1_wptr;
    logic [DQ_WIDTH-1:0] s1_bmask;
    logic [TAG_W-1:0] s1_tag;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            s1 <= '{cmd: CMD_NOP, ba: '0, a: '0};
            s2 <= '{cmd: CMD_NOP, ba: '0, a: '0};
            s1_wr <= 1'b0; s1_rd <= 1'b0; s1_wptr <= '0; s1_bmask <= '0; s1_tag <= '0;
        end else begin
            s1 <= iss_valid ? sd_cmd_t'{cmd: iss_cmd, ba: iss_ba, a: iss_a} : sd_cmd_t'{cmd: CMD_NOP, ba: '0, a: '0};
            s1_wr <= iss_valid && iss_cmd == CMD_WR;
            s1_rd <= iss_valid && iss_cmd == CMD_RD;
            s1_wptr <= s_wptr;
            s1_bmask <= s_bmask;
            s1_tag <= s_tag;
            s2 <= s1;
        end
    end

    assign last_cmd = s1;
    assign ev_cmd = iss_valid;
    assign ev_cmd_kind = iss_cmd;
    assign ev_ap = iss_ap;
    assign ev_all = iss_all;
    assign ev_init = in_req;

    // ---------------------------------------------------------------- write data streamer
    logic [3:0] bl;
    assign bl = bl_beats(mode_q.bl_code);

    logic st_active;
    logic [2:0] st_k;
    logic [WP_W-1:0] st_wptr;
    logic [DQ_WIDTH-1:0] st_bmask;
    logic beat_now;
    logic [2:0] k_now;
    logic [WP_W-1:0] ptr_now;
    logic [WP_W-1:0] unit_now;
    logic [DQ_WIDTH-1:0] mask_now;

    assign beat_now = s1_wr || st_active;
    assign k_now    = s1_wr ? 3'd0 : st_k;
    assign ptr_now  = s1_wr ? s1_wptr : st_wptr;
    assign mask_now = s1_wr ? s1_bmask : st_bmask;
    assign unit_now = ptr_now + WP_W'(k_now);
    generate
        if (DQ_WIDTH == 16) begin : g_ra16
            assign wb_raddr = unit_now[WP_W-1:1];
        end else begin : g_ra32
            assign wb_raddr = unit_now;
        end
    endgenerate

    logic b_valid, b_half;
    logic [BPB-1:0] b_dqm;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            st_active <= 1'b0; st_k <= '0; st_wptr <= '0; st_bmask <= '0;
            b_valid <= 1'b0; b_half <= 1'b0; b_dqm <= '1;
        end else begin
            if (s1_wr) begin
                st_active <= (bl > 4'd1);
                st_k <= 3'd1;
                st_wptr <= s1_wptr;
                st_bmask <= s1_bmask;
            end else if (st_active) begin
                st_k <= st_k + 3'd1;
                if (4'(st_k) == bl - 4'd1) st_active <= 1'b0;
            end
            b_valid <= beat_now;
            b_half <= unit_now[0];
            b_dqm <= ~mask_now[BPB * k_now +: BPB];
        end
    end

    logic [DQ_WIDTH-1:0] wr_data;
    logic [BPB-1:0] wr_dqm;
    generate
        if (DQ_WIDTH == 16) begin : g_x16
            assign wr_data = b_half ? wb_rdata[31:16] : wb_rdata[15:0];
            assign wr_dqm = b_dqm | ~(b_half ? wb_rdata[35:34] : wb_rdata[33:32]);
        end else begin : g_x32
            assign wr_data = wb_rdata[31:0];
            assign wr_dqm = b_dqm | ~wb_rdata[35:32];
            wire unused_half = b_half;
        end
    endgenerate

    // ---------------------------------------------------------------- PHY
    logic [DQ_WIDTH-1:0] rd_sample;

    sdram_phy #(.DQ_WIDTH(DQ_WIDTH)) u_phy (
        .clk, .rst_n, .cmd(s2), .wr_beat(b_valid), .wr_data, .wr_dqm, .rd_sample,
        .sdram_clk, .sdram_cke, .sdram_cs_n, .sdram_ras_n, .sdram_cas_n, .sdram_we_n, .sdram_ba, .sdram_a,
        .sdram_dqm, .sdram_dq);

    // ---------------------------------------------------------------- read capture
    localparam int WHEEL = 16;
    logic [WHEEL-1:0] wh_v;
    logic [TAG_W-1:0] wh_tag [WHEEL];
    logic [4:0] rd_delay;
    logic gen_active;
    logic [2:0] gen_k;
    logic [TAG_W-1:0] gen_tag;

    // stage 1 holds the READ in cycle c1 (from edge E); the PHY registers it at E + 2, the device at E + 3,
    // beat 0 is sampled at E + 3 + CL and readable in cycle c1 + 3 + CL (+ RD_EXTRA). An entry written at
    // index d - 1 when stage 1 holds the READ reaches index 0 in cycle c1 + d.
    assign rd_delay = 5'(cl_cycles(mode_q.cl)) + 5'd3 + 5'(RD_EXTRA);
    wire [3:0] rd_slot = 4'(rd_delay - 5'd1);

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            wh_v <= '0;
            gen_active <= 1'b0; gen_k <= '0; gen_tag <= '0;
            for (int i = 0; i < WHEEL; i++) wh_tag[i] <= '0;
        end else begin
            for (int i = 0; i < WHEEL - 1; i++) begin
                wh_v[i] <= wh_v[i + 1];
                wh_tag[i] <= wh_tag[i + 1];
            end
            wh_v[WHEEL - 1] <= 1'b0;
            if (s1_rd) begin
                wh_v[rd_slot] <= 1'b1;
                wh_tag[rd_slot] <= s1_tag;
            end
            // beat generator: BL consecutive samples per READ
            if (wh_v[0]) begin
                gen_active <= (bl > 4'd1);
                gen_k <= 3'd1;
                gen_tag <= wh_tag[0];
            end else if (gen_active) begin
                gen_k <= gen_k + 3'd1;
                if (4'(gen_k) == bl - 4'd1) gen_active <= 1'b0;
            end
        end
    end

    assign rd_valid = wh_v[0] || gen_active;
    assign rd_tag   = wh_v[0] ? wh_tag[0] : gen_tag;
    assign rd_beat  = wh_v[0] ? 3'd0 : gen_k;
    assign rd_data  = rd_sample;
    assign ev_data  = {rd_valid, b_valid};   // never both on the pins, but they can coincide in here

`ifndef SYNTHESIS
    // one command per cycle: init, refresh and scheduler never win together
    always @(posedge clk) if (rst_n)
        assert ($onehot0({in_req, rf_taken, s_ready})) else $error("[ASSERT] backend: two command sources in one cycle");
    // the scheduler only presents legal commands
    always @(posedge clk) if (rst_n && s_ready) begin
        case (s_cmd)
            CMD_ACT: assert (act_ok[s_ba]) else $error("[ASSERT] backend: ACT to bank %0d not allowed", s_ba);
            CMD_PRE: assert (pre_ok[s_ba]) else $error("[ASSERT] backend: PRE to bank %0d not allowed", s_ba);
            CMD_RD:  assert (rw_ok[s_ba] && rd_ok && bank_row[s_ba] == s_row && (!s_ap || ap_rd_ok[s_ba]))
                     else $error("[ASSERT] backend: READ bank %0d not allowed", s_ba);
            CMD_WR:  assert (rw_ok[s_ba] && wr_ok && bank_row[s_ba] == s_row && (!s_ap || ap_wr_ok[s_ba]))
                     else $error("[ASSERT] backend: WRITE bank %0d not allowed", s_ba);
            default: assert (0) else $error("[ASSERT] backend: scheduler command %0d", s_cmd);
        endcase
    end
    // a refresh's PRECHARGE ALL is followed by its AUTO REFRESH before any ACT (postmortem #7: an abandoned
    // opportunistic refresh closed every row and left the credit owed, so the next idle cycle did it again)
    logic ref_pre_seen;
    always @(posedge clk or negedge rst_n)
        if (!rst_n) ref_pre_seen <= 1'b0;
        else if (rf_taken && rf_cmd == CMD_PRE) ref_pre_seen <= 1'b1;
        else if (rf_taken && rf_cmd == CMD_REF) ref_pre_seen <= 1'b0;
    always @(posedge clk) if (rst_n && ref_pre_seen && iss_valid)
        assert (iss_cmd != CMD_ACT) else $error("[ASSERT] backend: ACT between a refresh's PRECHARGE ALL and its AUTO REFRESH");
    // the wheel slot for a new READ is free (reads are BL apart)
    always @(posedge clk) if (rst_n && s1_rd)
        assert (rd_slot == 4'hF || !wh_v[rd_slot + 4'd1]) else $error("[ASSERT] backend: read capture wheel collision");
`endif
endmodule

`default_nettype wire
