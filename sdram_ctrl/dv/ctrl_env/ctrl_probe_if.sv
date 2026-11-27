// ctrl_probe_if: white-box taps on sdram_ctrl_top's internal decisions, for functional coverage only
// (ctrl_pkg::ctrl_cov). Nothing here is checked: the checks use the pins, the AXI ports and the RAL.
// The scheduler's row classification, queue states, write drain, age-cap escalations, read-after-write
// holds and the refresh controller's credits are not visible on the pins, but the plan's coverage model
// (section 4.5) names them, so they are sampled here. Connected by hierarchical names in tb_sdram_ctrl.
`timescale 1ns/1ps
interface ctrl_probe_if (input logic clk);
    logic        fire_col;          // a READ / WRITE for a queue entry issued this cycle
    logic        col_wr;            // ... from the write queue
    logic [1:0]  col_bank;
    logic        ev_hit, ev_empty, ev_conflict, ev_age, ev_raw;
    logic        reorder;           // the issued column command is not for the oldest queued entry
    logic        drain;
    logic        rq_full, wq_full;
    logic [5:0]  rq_n, wq_n;
    logic [3:0]  bank_open;
    logic        ref_issue;         // AUTO REFRESH issued by refresh_ctrl
    logic [4:0]  ref_owed;          // credits owed when it issued
    logic        ref_forcing;
    logic        sched_frfcfs;
    logic [1:0]  page, amap, bl_code, cl;
endinterface
