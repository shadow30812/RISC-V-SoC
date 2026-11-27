// perf_counters: the 16 performance counters (rdl/sdram_ctrl.rdl, COUNTERS) and their shadows.
//
// Live 32-bit counters advance on events from the front end, the scheduler and the back end; commands
// of the initialisation and mode-reload sequence are not traffic and are not counted. SNAPSHOT copies all
// 16 into the readable shadows in the same cycle; CLEAR zeroes the live counters. Counters wrap.
`default_nettype none

module perf_counters (
    input  wire logic        clk,
    input  wire logic        rst_n,
    input  wire logic        snapshot,
    input  wire logic        clear,
    input  wire logic        en_cycle,      // ENABLE and INIT_DONE
    input  wire logic        rd_done,
    input  wire logic        wr_done,
    input  wire logic        hit,
    input  wire logic        empty,
    input  wire logic        conflict,
    input  wire logic        cmd,           // a command issued (not by the init / reload sequence)
    input  wire logic [3:0]  cmd_kind,      // sdram_pkg::cmd_e
    input  wire logic        cmd_ap,
    input  wire logic [4:0]  ref_owed,
    input  wire logic [1:0]  data,          // read / write beats (each is one cycle of data on DQ)
    input  wire logic        turn,
    input  wire logic        raw,
    input  wire logic        age,
    input  wire logic        rlat,
    input  wire logic [15:0] rlat_cycles,
    output logic [31:0]      shadow [16]
);
    import sdram_pkg::*;
    logic [31:0] c [16];

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            for (int i = 0; i < 16; i++) begin c[i] <= '0; shadow[i] <= '0; end
        end else begin
            if (snapshot) shadow <= c;
            if (clear) begin
                for (int i = 0; i < 16; i++) c[i] <= '0;
            end else begin
                if (rd_done) c[0] <= c[0] + 1;
                if (wr_done) c[1] <= c[1] + 1;
                if (hit) c[2] <= c[2] + 1;
                if (empty) c[3] <= c[3] + 1;
                if (conflict) c[4] <= c[4] + 1;
                if (cmd && cmd_kind == CMD_ACT) c[5] <= c[5] + 1;
                if (cmd && (cmd_kind == CMD_PRE || ((cmd_kind == CMD_RD || cmd_kind == CMD_WR) && cmd_ap))) c[6] <= c[6] + 1;
                if (cmd && cmd_kind == CMD_REF) c[7] <= c[7] + 1;
                if (32'(ref_owed) > c[8]) c[8] <= 32'(ref_owed);
                c[9] <= c[9] + 32'(data[0]) + 32'(data[1]);
                if (en_cycle) c[10] <= c[10] + 1;
                if (turn) c[11] <= c[11] + 1;
                if (raw) c[12] <= c[12] + 1;
                if (age) c[13] <= c[13] + 1;
                if (rlat) begin
                    c[14] <= c[14] + 32'(rlat_cycles);
                    if (32'(rlat_cycles) > c[15]) c[15] <= 32'(rlat_cycles);
                end
            end
        end
    end
endmodule

`default_nettype wire
