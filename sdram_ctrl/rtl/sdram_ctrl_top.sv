// sdram_ctrl_top: AXI4 SDR SDRAM controller for the MT48LC16M16A2 (docs/design.md, docs/interface.md).
//
//   AXI4 ──> sdram_front ──column bursts──> sdram_sched ──one command / cycle──> sdram_backend ──> pins
//              │  ^ R / B                     ^ timing state                       │ init, refresh,
//              │  └──── read beats (tagged) ──┼───────────────────────────────────┘ pipeline, PHY
//   AXI4-Lite ─> sdram_csr ──policy, mode, timing──> all; <── status, counters (perf_counters)
//
// The front end accepts new AXI requests only when the controller is initialised and enabled and no
// mode reload or forced refresh is in progress; requests already accepted always finish.
`default_nettype none

module sdram_ctrl_top
    import sdram_pkg::*;
#(
    parameter int          DQ_WIDTH   = 16,
    parameter int          ID_W       = 4,
    parameter int          RQ_DEPTH   = (DQ_WIDTH == 32) ? 8 : 16,
    parameter int          WQ_DEPTH   = (DQ_WIDTH == 32) ? 8 : 16,
    parameter int          ROB_WORDS  = 512,
    parameter int          WBUF_WORDS = 512,
    parameter logic [31:0] BASE       = 32'h9000_0000,
    parameter int          INIT_WAIT  = 12500,
    parameter int          TRAS_MAX   = 15000,
    parameter int          RD_EXTRA   = 0,
    parameter timing_t     TIMING_RST = TIMING_6A_125   // reset TIMING: must be legal for the fitted part
) (
    input  wire logic                  clk,
    input  wire logic                  rst_n,
    // AXI4 slave
    input  wire logic [ID_W-1:0]       s_axi_awid,
    input  wire logic [31:0]           s_axi_awaddr,
    input  wire logic [7:0]            s_axi_awlen,
    input  wire logic [2:0]            s_axi_awsize,
    input  wire logic [1:0]            s_axi_awburst,
    input  wire logic                  s_axi_awvalid,
    output logic                       s_axi_awready,
    input  wire logic [31:0]           s_axi_wdata,
    input  wire logic [3:0]            s_axi_wstrb,
    input  wire logic                  s_axi_wlast,
    input  wire logic                  s_axi_wvalid,
    output logic                       s_axi_wready,
    output logic [ID_W-1:0]            s_axi_bid,
    output logic [1:0]                 s_axi_bresp,
    output logic                       s_axi_bvalid,
    input  wire logic                  s_axi_bready,
    input  wire logic [ID_W-1:0]       s_axi_arid,
    input  wire logic [31:0]           s_axi_araddr,
    input  wire logic [7:0]            s_axi_arlen,
    input  wire logic [2:0]            s_axi_arsize,
    input  wire logic [1:0]            s_axi_arburst,
    input  wire logic                  s_axi_arvalid,
    output logic                       s_axi_arready,
    output logic [ID_W-1:0]            s_axi_rid,
    output logic [31:0]                s_axi_rdata,
    output logic [1:0]                 s_axi_rresp,
    output logic                       s_axi_rlast,
    output logic                       s_axi_rvalid,
    input  wire logic                  s_axi_rready,
    // AXI4-Lite slave (registers)
    input  wire logic [7:0]            s_axil_awaddr,
    input  wire logic                  s_axil_awvalid,
    output logic                       s_axil_awready,
    input  wire logic [31:0]           s_axil_wdata,
    input  wire logic [3:0]            s_axil_wstrb,
    input  wire logic                  s_axil_wvalid,
    output logic                       s_axil_wready,
    output logic [1:0]                 s_axil_bresp,
    output logic                       s_axil_bvalid,
    input  wire logic                  s_axil_bready,
    input  wire logic [7:0]            s_axil_araddr,
    input  wire logic                  s_axil_arvalid,
    output logic                       s_axil_arready,
    output logic [31:0]                s_axil_rdata,
    output logic [1:0]                 s_axil_rresp,
    output logic                       s_axil_rvalid,
    input  wire logic                  s_axil_rready,
    // SDRAM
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
    localparam int UNIT_W = (DQ_WIDTH == 16) ? 1 : 2;
    localparam int ROB_AW = $clog2(ROB_WORDS);
    localparam int WB_AW  = $clog2(WBUF_WORDS);
    localparam int RP_W   = ROB_AW + 2 - UNIT_W;
    localparam int WP_W   = WB_AW + 2 - UNIT_W;
    localparam int PW     = (RP_W > WP_W) ? RP_W : WP_W;
    localparam int NTAG   = 16;
    localparam int TAG_W  = $clog2(NTAG);

    // ---------------------------------------------------------------- free-running cycle count
    logic [15:0] now;
    always_ff @(posedge clk or negedge rst_n)
        if (!rst_n) now <= '0;
        else now <= now + 16'd1;

    // ---------------------------------------------------------------- registers
    logic enable, reload_pulse, snapshot_pulse, clear_pulse;
    policy_t pol;
    mode_t mode, mode_active;
    timing_t tm;
    logic init_done, reload_pending, ref_forcing;
    logic front_busy, sched_empty;
    logic ev_err_burst, ev_err_range, ev_slverr;
    logic [31:0] ctr [16];

    sdram_csr #(.DQ_WIDTH(DQ_WIDTH), .RQ_DEPTH(RQ_DEPTH), .WQ_DEPTH(WQ_DEPTH), .TIMING_RST(TIMING_RST)) u_csr (
        .clk, .rst_n,
        .s_axil_awaddr, .s_axil_awvalid, .s_axil_awready, .s_axil_wdata, .s_axil_wstrb, .s_axil_wvalid,
        .s_axil_wready, .s_axil_bresp, .s_axil_bvalid, .s_axil_bready, .s_axil_araddr, .s_axil_arvalid,
        .s_axil_arready, .s_axil_rdata, .s_axil_rresp, .s_axil_rvalid, .s_axil_rready,
        .enable, .pol, .mode, .tm, .reload_pulse, .snapshot_pulse, .clear_pulse,
        .init_done, .busy(front_busy || !sched_empty), .reload_pending,
        .set_err_slverr(ev_slverr), .set_err_burst(ev_err_burst), .set_err_range(ev_err_range), .ctr);

    // ---------------------------------------------------------------- front end
    logic rq_push, wq_push, rq_full, wq_full;
    logic [1:0] cb_bank [2];
    logic [12:0] cb_row [2];
    logic [8:0] cb_col [2];
    logic [PW-1:0] cb_ptr [2];
    logic [DQ_WIDTH-1:0] cb_bmask [2];
    logic [1:0] cb_slot;
    logic iss_wr, iss_rd;
    logic [1:0] iss_wr_slot;
    logic rtag_avail;
    logic [TAG_W-1:0] rtag_next;
    logic rd_valid;
    logic [TAG_W-1:0] rd_tag;
    logic [2:0] rd_beat;
    logic [DQ_WIDTH-1:0] rd_data;
    logic [WB_AW-1:0] wb_raddr;
    logic [35:0] wb_rdata;
    logic ev_rd_done, ev_wr_done, ev_rlat;
    logic [15:0] ev_rlat_cycles;
    logic accept_ok;

    // the scheduler's command (also the front end's issue events)
    logic s_valid, s_ap, s_ready, sched_hold;
    cmd_e s_cmd;
    logic [1:0] s_ba;
    logic [12:0] s_row;
    logic [8:0] s_col;
    logic [PW-1:0] s_ptr;
    logic [DQ_WIDTH-1:0] s_bmask;
    logic [TAG_W-1:0] s_tag;

    assign accept_ok = init_done && enable && !reload_pending && !ref_forcing;

    sdram_front #(.DQ_WIDTH(DQ_WIDTH), .ID_W(ID_W), .ROB_AW(ROB_AW), .WB_AW(WB_AW), .BASE(BASE), .NTAG(NTAG)) u_front (
        .clk, .rst_n, .accept_ok, .bl_code(mode_active.bl_code), .amap(pol.amap), .now,
        .s_axi_awid, .s_axi_awaddr, .s_axi_awlen, .s_axi_awsize, .s_axi_awburst, .s_axi_awvalid, .s_axi_awready,
        .s_axi_wdata, .s_axi_wstrb, .s_axi_wlast, .s_axi_wvalid, .s_axi_wready,
        .s_axi_bid, .s_axi_bresp, .s_axi_bvalid, .s_axi_bready,
        .s_axi_arid, .s_axi_araddr, .s_axi_arlen, .s_axi_arsize, .s_axi_arburst, .s_axi_arvalid, .s_axi_arready,
        .s_axi_rid, .s_axi_rdata, .s_axi_rresp, .s_axi_rlast, .s_axi_rvalid, .s_axi_rready,
        .rq_push, .wq_push, .rq_full, .wq_full, .cb_bank, .cb_row, .cb_col, .cb_ptr, .cb_bmask, .cb_slot,
        .iss_wr, .iss_wr_slot, .iss_rd, .iss_rd_ptr(s_ptr[RP_W-1:0]), .iss_rd_bmask(s_bmask),
        .rtag_avail, .rtag_next,
        .rd_valid, .rd_tag, .rd_beat, .rd_data, .wb_raddr, .wb_rdata,
        .busy(front_busy), .ev_err_burst, .ev_err_range, .ev_slverr, .ev_rd_done, .ev_wr_done, .ev_rlat,
        .ev_rlat_cycles);

    // ---------------------------------------------------------------- scheduler
    logic [3:0] bank_open, act_ok, rw_ok, pre_ok, ap_rd_ok, ap_wr_ok;
    logic [12:0] bank_row [4];
    logic [13:0] open_age [4];
    logic [7:0] idle_age [4];
    logic rd_ok, wr_ok;
    logic [3:0] act_ok_in2, rw_ok_in2, pre_ok_in2;
    logic rd_ok_in2, wr_ok_in2;
    sd_cmd_t last_cmd;
    logic ev_hit, ev_empty, ev_conflict, ev_age, ev_raw, ev_turn;

    sdram_sched #(.DQ_WIDTH(DQ_WIDTH), .RQ_DEPTH(RQ_DEPTH), .WQ_DEPTH(WQ_DEPTH), .PTR_W(PW), .TAG_W(TAG_W),
                  .TRAS_MAX(TRAS_MAX)) u_sched (
        .clk, .rst_n, .pol, .now, .hold(sched_hold),
        .rq_push, .wq_push, .rq_full, .wq_full, .cb_bank, .cb_row, .cb_col, .cb_ptr, .cb_bmask, .cb_slot,
        .rtag_avail, .rtag_next,
        .bank_open, .bank_row, .act_ok, .rw_ok, .pre_ok, .ap_rd_ok, .ap_wr_ok, .open_age, .idle_age, .rd_ok, .wr_ok,
        .act_ok_in2, .rw_ok_in2, .pre_ok_in2, .rd_ok_in2, .wr_ok_in2, .last_cmd,
        .bl_le2(mode_active.bl_code <= 2'd1), .trrd_le2(tm.trrd <= 4'd2),
        .s_valid, .s_cmd, .s_ba, .s_row, .s_col, .s_ap, .s_ptr, .s_bmask, .s_tag, .s_ready,
        .iss_wr, .iss_wr_slot, .iss_rd,
        .empty(sched_empty), .ev_hit, .ev_empty, .ev_conflict, .ev_age, .ev_raw, .ev_turn);

    // ---------------------------------------------------------------- back end
    logic ev_cmd, ev_ap, ev_all, ev_init;
    logic [1:0] ev_data;
    cmd_e ev_cmd_kind;
    logic [4:0] ref_owed, ref_max_owed;

    sdram_backend #(.DQ_WIDTH(DQ_WIDTH), .INIT_WAIT(INIT_WAIT), .WB_AW(WB_AW), .TAG_W(TAG_W),
                    .RD_EXTRA(RD_EXTRA)) u_backend (
        .clk, .rst_n, .tm, .mode, .mode_active, .ref_postpone(pol.ref_postpone), .reload_req(reload_pulse),
        .idle(!front_busy && sched_empty),
        .s_valid, .s_cmd, .s_ba, .s_row, .s_col, .s_ap, .s_wptr(s_ptr[WP_W-1:0]), .s_bmask, .s_tag, .s_ready,
        .sched_hold,
        .bank_open, .bank_row, .act_ok, .rw_ok, .pre_ok, .ap_rd_ok, .ap_wr_ok, .open_age, .idle_age, .rd_ok, .wr_ok,
        .act_ok_in2, .rw_ok_in2, .pre_ok_in2, .rd_ok_in2, .wr_ok_in2, .last_cmd,
        .wb_raddr, .wb_rdata, .rd_valid, .rd_tag, .rd_beat, .rd_data,
        .init_done, .reload_pending, .ref_forcing, .ref_max_owed, .ref_owed,
        .ev_cmd, .ev_cmd_kind, .ev_ap, .ev_all, .ev_init, .ev_data,
        .sdram_clk, .sdram_cke, .sdram_cs_n, .sdram_ras_n, .sdram_cas_n, .sdram_we_n, .sdram_ba, .sdram_a,
        .sdram_dqm, .sdram_dq);

    // ---------------------------------------------------------------- counters
    perf_counters u_perf (
        .clk, .rst_n, .snapshot(snapshot_pulse), .clear(clear_pulse), .en_cycle(enable && init_done),
        .rd_done(ev_rd_done), .wr_done(ev_wr_done), .hit(ev_hit), .empty(ev_empty), .conflict(ev_conflict),
        .cmd(ev_cmd && !ev_init), .cmd_kind(ev_cmd_kind), .cmd_ap(ev_ap), .ref_owed, .data(ev_data),
        .turn(ev_turn), .raw(ev_raw), .age(ev_age), .rlat(ev_rlat), .rlat_cycles(ev_rlat_cycles), .shadow(ctr));

    // ref_max_owed is the back end's own record; REF_MAXOWED is kept by perf_counters (clearable)
    wire unused_top = ^{ref_max_owed, ev_all, mode_active.cl};   // CL: the back end uses its own copy
endmodule

`default_nettype wire
