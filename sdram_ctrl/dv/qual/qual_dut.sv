// Project 7, Phase 0: the device under test of the xsim UVM qualification test.
//
// A two-register block on a minimal valid/ready bus. It exists only so that the
// qualification test (qual_tb.sv) can exercise a RAL model with front-door
// (through the bus) and back-door (hierarchical, through uvm_hdl_*) access.
//   0x0 CTRL  : 8-bit read/write
//   0x4 COUNT : 16-bit read-only, counts accepted bus writes
`default_nettype none

module qual_dut (
    input  wire logic        clk,
    input  wire logic        rst_n,
    input  wire logic        req,     // held until ack
    input  wire logic        we,
    input  wire logic [3:0]  addr,
    input  wire logic [31:0] wdata,
    output logic             ack,     // one-cycle pulse, one per request
    output logic      [31:0] rdata
);
    logic [7:0]  ctrl;
    logic [15:0] count;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            ctrl  <= '0;
            count <= '0;
            ack   <= 1'b0;
            rdata <= '0;
        end else begin
            ack <= req && !ack;
            if (req && !ack) begin
                if (we) begin
                    count <= count + 16'd1;
                    if (addr == 4'h0) ctrl <= wdata[7:0];
                end
                rdata <= (addr == 4'h0) ? {24'd0, ctrl} : (addr == 4'h4) ? {16'd0, count} : 32'hDEAD_BEEF;
            end
        end
    end
endmodule

`default_nettype wire
