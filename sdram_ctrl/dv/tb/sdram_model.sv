// sdram_model: behavioural x16 SDR SDRAM, written from the Micron 256Mb SDR data sheet (Rev. W 05/15).
//
// The plan's fallback while Micron's own Verilog model is not in the workspace (plan section 11: "a
// behavioural model written from the datasheet, with the loss of an independent checker stated"): it
// stores data and returns it with the right timing; it does NOT check timing (the UVM timing checker
// does). It follows the data sheet for what it models:
//   - commands from CS#, RAS#, CAS#, WE# at the rising edge, CKE high (Table 14);
//   - mode register: BL M[2:0], CL M[6:4] (p. 47-50); sequential bursts that wrap inside the BL block
//     (p. 48);
//   - WRITE: data registered at edges n .. n + BL - 1, bytes with DQM high are not written (p. 61);
//   - READ: beat k driven from tAC after edge n + CL - 1 + k (valid by edge n + CL + k) and held tOH
//     after that edge, then high-Z (p. 50); DQM does not mask reads here (the controller never masks);
//   - a READ, WRITE or PRECHARGE cuts the burst in progress as the data sheet describes (p. 52-62);
//   - locations never written read a fixed pseudo-random pattern of their address (real devices power up
//     with arbitrary contents; the scoreboard does not check bytes it never saw written).
// Two instances side by side make the x32 configuration.
`timescale 1ns/1ps
module sdram_model #(
    parameter real TAC = 5.4,     // access time from CLK, CL = 3 (Table 12)
    parameter real TOH = 3.0      // data-out hold time (Table 12)
) (
    input  wire        clk,
    input  wire        cke,
    input  wire        cs_n,
    input  wire        ras_n,
    input  wire        cas_n,
    input  wire        we_n,
    input  wire [1:0]  ba,
    input  wire [12:0] a,
    input  wire [1:0]  dqm,
    inout  wire [15:0] dq
);
    logic [15:0] mem [bit [23:0]];          // {bank, row, col}
    bit          open [4];
    logic [12:0] row [4];
    int          bl = 1, cl = 3;
    // write burst in progress
    int          wr_left;
    bit [1:0]    wr_bank;
    bit [8:0]    wr_col;
    int          wr_k;
    // read beats scheduled: the edge by which each is valid, and its data
    longint      rq_at[$];
    logic [15:0] rq_d[$];
    longint      edge_n = 0;
    logic [15:0] dq_out;
    logic        dq_oe = 0;
    bit          driving = 0;
    logic [15:0] k_old;
    bit [23:0]   key;
    int unsigned n_reads, n_writes;

    assign dq = dq_oe ? dq_out : 16'hzzzz;

    function automatic logic [15:0] fill(bit [23:0] k);
        return 16'(k * 32'h9E37_79B1 >> 8);
    endfunction

    function automatic bit [8:0] col_of(bit [8:0] c0, int k);
        return (c0 & ~9'(bl - 1)) | 9'((c0 + k) & (bl - 1));
    endfunction

    function automatic logic [15:0] rd(bit [1:0] b, bit [12:0] r, bit [8:0] c);
        bit [23:0] k = {b, r, c};
        return mem.exists(k) ? mem[k] : fill(k);
    endfunction

    always @(posedge clk) begin
        edge_n++;
        // write data on this edge
        if (wr_left > 0) begin
            key = {wr_bank, row[wr_bank], col_of(wr_col, wr_k)};
            k_old = mem.exists(key) ? mem[key] : fill(key);
            mem[key] = {dqm[1] ? k_old[15:8] : dq[15:8], dqm[0] ? k_old[7:0] : dq[7:0]};
            wr_k++; wr_left--;
        end
        if (cke && cs_n === 1'b0) begin
            case ({ras_n, cas_n, we_n})
                3'b011: begin open[ba] = 1; row[ba] = a; end
                3'b101, 3'b100: begin
                    // a new column command ends any burst in progress
                    wr_left = 0;
                    while (rq_at.size() && rq_at[$] >= edge_n + cl) begin void'(rq_at.pop_back()); void'(rq_d.pop_back()); end
                    if (!open[ba]) $display("[%0t] [MODEL] column command to closed bank %0d", $time, ba);
                    if ({ras_n, cas_n, we_n} == 3'b101) begin
                        for (int k = 0; k < bl; k++) begin
                            rq_at.push_back(edge_n + cl + k);
                            rq_d.push_back(rd(ba, row[ba], col_of(a[8:0], k)));
                        end
                        n_reads++;
                    end else begin
                        // beat 0 is registered with the command
                        key = {ba, row[ba], col_of(a[8:0], 0)};
                        k_old = mem.exists(key) ? mem[key] : fill(key);
                        while (rq_at.size() && rq_at[$] >= edge_n) begin void'(rq_at.pop_back()); void'(rq_d.pop_back()); end
                        mem[key] = {dqm[1] ? k_old[15:8] : dq[15:8], dqm[0] ? k_old[7:0] : dq[7:0]};
                        wr_left = bl - 1; wr_k = 1; wr_bank = ba; wr_col = a[8:0];
                        n_writes++;
                    end
                    if (a[10]) open[ba] = 0;            // auto-precharge (the row is no longer usable)
                end
                3'b010: begin
                    if (a[10]) foreach (open[i]) open[i] = 0;
                    else open[ba] = 0;
                end
                3'b000: begin
                    case (a[2:0]) 3'd0: bl = 1; 3'd1: bl = 2; 3'd2: bl = 4; 3'd3: bl = 8; default: bl = 8; endcase
                    cl = a[6:4];
                end
                default: ;                              // NOP, REF, BST
            endcase
        end
        // read data: a beat valid by edge `at` is driven tAC after the edge before it and held until the
        // next beat replaces it, or released tOH after `at` (delayed nonblocking assignments)
        if (rq_at.size() && rq_at[0] == edge_n + 1) begin
            dq_out <= #(TAC) rq_d[0];
            dq_oe  <= #(TAC) 1'b1;
            void'(rq_at.pop_front());
            void'(rq_d.pop_front());
            driving = 1;
        end else if (driving) begin
            dq_oe <= #(TOH) 1'b0;
            driving = 0;
        end
    end
endmodule
