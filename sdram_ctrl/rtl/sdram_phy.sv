// sdram_phy: the SDRAM pin registers (docs/design.md 7).
//
// Every output is registered here, the last stage of the command pipeline (on the FPGA these flops are
// packed into the IOBs). DQ is driven only while a write beat is in the output register (dq_oe), so
// the controller never drives DQ outside its own write data cycles. The output enable is one flop per DQ
// pin, all with the same value, so that each can sit in its own pin's IOB like the data: a single enable
// flop cannot be in 16 or 32 IOBs, and the first Phase 12 build replicated it in the fabric, where its hold
// time to the pins failed (kept, so synthesis does not merge the copies back into one). It is stored active
// low (dq_oe_n), the polarity of the output buffer's T input: stored active high, an inverter sat between
// each flop and its pin and none could be placed in the IOB (the second build). DQ is sampled into an input
// register on every edge; sdram_backend picks the samples that belong to read bursts. The device clock
// is clk forwarded (an ODDR on the FPGA; in simulation the bench delays it by a set skew); CKE is held
// high once out of reset.
`default_nettype none

module sdram_phy
    import sdram_pkg::*;
#(
    parameter int DQ_WIDTH = 16
) (
    input  wire logic                  clk,
    input  wire logic                  rst_n,
    // last pipeline stage before the pins
    input  wire sd_cmd_t               cmd,
    input  wire logic                  wr_beat,          // a write data beat goes out with this edge
    input  wire logic [DQ_WIDTH-1:0]   wr_data,
    input  wire logic [DQ_WIDTH/8-1:0] wr_dqm,           // 1 = byte masked
    output logic [DQ_WIDTH-1:0]        rd_sample,        // DQ as sampled at the last edge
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
    (* IOB = "TRUE" *) logic [3:0]  cmd_q;
    (* IOB = "TRUE" *) logic [1:0]  ba_q;
    (* IOB = "TRUE" *) logic [12:0] a_q;
    (* IOB = "TRUE" *) logic [DQ_WIDTH/8-1:0] dqm_q;
    (* IOB = "TRUE" *) logic [DQ_WIDTH-1:0] dq_out_q;
    (* IOB = "TRUE" *) logic [DQ_WIDTH-1:0] dq_in_q;
    (* IOB = "TRUE", keep = "true" *) logic [DQ_WIDTH-1:0] dq_oe_n_q;
    (* IOB = "TRUE" *) logic cke_q;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            cmd_q <= CMD_NOP; ba_q <= '0; a_q <= '0; dqm_q <= '1; dq_out_q <= '0; dq_oe_n_q <= '1; cke_q <= 1'b0;
        end else begin
            cke_q <= 1'b1;
            cmd_q <= cmd.cmd;
            ba_q <= cmd.ba;
            a_q <= cmd.a;
            dq_oe_n_q <= {DQ_WIDTH{!wr_beat}};
            dq_out_q <= wr_beat ? wr_data : '0;
            dqm_q <= wr_beat ? wr_dqm : '0;              // reads are never masked
        end
    end

    always_ff @(posedge clk) dq_in_q <= sdram_dq;

    assign {sdram_cs_n, sdram_ras_n, sdram_cas_n, sdram_we_n} = cmd_q;
    assign sdram_ba = ba_q;
    assign sdram_a = a_q;
    assign sdram_dqm = dqm_q;
    assign sdram_cke = cke_q;
    for (genvar i = 0; i < DQ_WIDTH; i++) begin : g_dq
        assign sdram_dq[i] = dq_oe_n_q[i] ? 1'bz : dq_out_q[i];
    end
    assign rd_sample = dq_in_q;
    assign sdram_clk = clk;
endmodule

`default_nettype wire
