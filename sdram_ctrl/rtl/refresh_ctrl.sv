// refresh_ctrl: refresh credits, postponement and forcing (docs/design.md 5.5).
//
// One credit per TREFI cycles once initialisation is done. A refresh is requested when credits are owed
// and the controller has nothing queued (opportunistic), or forced when more than REF_POSTPONE credits
// are owed (15 acts as 14). While forcing, the scheduler is held (no new ACT, no new AR / AW accepted),
// open banks are closed with PRECHARGE ALL as soon as every one may be precharged, and AUTO REFRESH
// follows; a forced episode lasts until no more than half the limit is owed. max_owed feeds the
// REF_MAXOWED counter.
// Once a PRECHARGE ALL has been issued for a refresh, the refresh is committed (commit): it is still
// wanted when the controller stops being idle, and the scheduler is held (not the front end) until the
// AUTO REFRESH is issued, tRP later. Without this, a request arriving between the two abandoned the
// refresh with every row already closed, and the next idle cycle precharged again: with a credit owed
// and traffic in short bursts, rows were closed every few accesses (postmortem #7).
`default_nettype none

module refresh_ctrl
    import sdram_pkg::*;
(
    input  wire logic        clk,
    input  wire logic        rst_n,
    input  wire logic        enable,          // INIT_DONE
    input  wire logic [15:0] trefi,
    input  wire logic [3:0]  postpone,
    input  wire logic        idle,            // nothing queued or being split
    input  wire logic [3:0]  bank_open,
    input  wire logic        prea_ok,         // PRECHARGE ALL allowed (sdram_timing)
    input  wire logic        all_closed,
    output logic             req,
    output cmd_e             req_cmd,
    output logic [12:0]      req_a,
    input  wire logic        req_taken,
    output logic             forcing,         // hold the scheduler and the front end
    output logic             commit,          // hold the scheduler: PRECHARGE ALL issued, REF to follow
    output logic [4:0]       owed,
    output logic [4:0]       max_owed
);
    logic [15:0] tcnt;
    logic [3:0]  limit;
    logic        want;

    assign limit = (postpone == 4'hF) ? 4'd14 : postpone;
    assign want = (owed != 0) && (forcing || idle || commit);

    always_comb begin
        req = 1'b0; req_cmd = CMD_NOP; req_a = '0;
        if (want) begin
            if (bank_open != 4'b0) begin
                req = prea_ok; req_cmd = CMD_PRE; req_a = 13'h0400;   // PRECHARGE ALL
            end else begin
                req = all_closed; req_cmd = CMD_REF;
            end
        end
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            tcnt <= '0; owed <= '0; max_owed <= '0; forcing <= 1'b0; commit <= 1'b0;
        end else if (enable) begin
            logic add, sub;
            logic [4:0] n;
            add = (tcnt >= trefi - 16'd1);
            tcnt <= add ? 16'd0 : tcnt + 16'd1;
            sub = req && req_taken && req_cmd == CMD_REF;
            n = owed + 5'(add) - 5'(sub);
            owed <= n;
            if (n > max_owed) max_owed <= n;
            if (5'(n) > 5'(limit)) forcing <= 1'b1;
            else if (n <= 5'(limit >> 1)) forcing <= 1'b0;
            if (req && req_taken && req_cmd == CMD_PRE) commit <= 1'b1;
            else if (sub) commit <= 1'b0;
        end
    end
endmodule

`default_nettype wire
