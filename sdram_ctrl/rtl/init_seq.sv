// init_seq: the power-up sequence and the mode-register reload (data sheet p. 44-46, docs/design.md 5.6).
//
// After reset: NOP for INIT_WAIT cycles (100 us), PRECHARGE ALL, then two AUTO REFRESH, then LOAD MODE
// REGISTER with the MODE register's CL and BL; done is raised when the arbiter reports the LMR issued
// and tMRD has passed (sdram_timing's bus_ok). A reload (CONTROL.RELOAD_MODE) runs PRECHARGE ALL and
// LOAD MODE REGISTER again once the controller is idle. Each step waits for its command to be legal
// (sdram_timing: all_closed for REF / LMR, prea_ok for PRECHARGE ALL), so the counts in
// tRP / tRFC come from the timing engine, not from this module.
`default_nettype none

module init_seq
    import sdram_pkg::*;
#(
    parameter int INIT_WAIT = 12500
) (
    input  wire logic        clk,
    input  wire logic        rst_n,
    input  wire mode_t       mode,
    input  wire logic        reload_req,      // pulse: CONTROL.RELOAD_MODE written
    input  wire logic        idle,            // no request queued or in flight (from the front end)
    // timing engine state
    input  wire logic        prea_ok,         // PRECHARGE ALL allowed (sdram_timing)
    input  wire logic        all_closed,
    input  wire logic        bus_ok,
    // command request to the arbiter (highest priority)
    output logic             req,
    output cmd_e             req_cmd,
    output logic [12:0]      req_a,
    input  wire logic        req_taken,
    output logic             init_done,
    output logic             reload_pending,
    output logic             own_bus          // the scheduler must not issue (init or reload in progress)
);
    typedef enum logic [2:0] { S_WAIT, S_PREA, S_REF1, S_REF2, S_LMR, S_TMRD, S_RUN, S_RL_IDLE } state_e;
    state_e st;
    logic [$clog2(INIT_WAIT + 1)-1:0] wait_cnt;
    logic reload_q;
    logic done_q;            // the first initialisation has finished (stays 1 through reloads)

    // PRECHARGE ALL is legal once every open bank may be precharged

    always_comb begin
        req = 1'b0;
        req_cmd = CMD_NOP;
        req_a = '0;
        case (st)
            S_PREA: begin req = prea_ok; req_cmd = CMD_PRE; req_a = 13'h0400; end   // A10: all banks
            S_REF1, S_REF2: begin req = all_closed; req_cmd = CMD_REF; end
            S_LMR: begin req = all_closed; req_cmd = CMD_LMR; req_a = lmr_opcode(mode); end
            default: ;
        endcase
    end

    assign init_done = done_q;
    assign reload_pending = reload_q;
    // the scheduler keeps the bus while running and while draining before a reload
    assign own_bus = !(st == S_RUN || st == S_RL_IDLE);

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            st <= S_WAIT;
            wait_cnt <= '0;
            reload_q <= 1'b0;
            done_q <= 1'b0;
        end else begin
            if (reload_req) reload_q <= 1'b1;
            case (st)
                S_WAIT: begin
                    wait_cnt <= wait_cnt + 1'b1;
                    if (wait_cnt == $bits(wait_cnt)'(INIT_WAIT - 1)) st <= S_PREA;
                end
                S_PREA: if (req && req_taken) st <= reload_q ? S_LMR : S_REF1;
                S_REF1: if (req && req_taken) st <= S_REF2;
                S_REF2: if (req && req_taken) st <= S_LMR;
                S_LMR:  if (req && req_taken) st <= S_TMRD;
                S_TMRD: if (bus_ok) begin st <= S_RUN; reload_q <= reload_req; done_q <= 1'b1; end
                S_RUN:  if (reload_q || reload_req) st <= S_RL_IDLE;
                S_RL_IDLE: if (idle) st <= S_PREA;
                default: st <= S_WAIT;
            endcase
        end
    end
endmodule

`default_nettype wire
