// dmi_cdc.sv -- DMI clock crossing between TCK and clk_cpu (rv_debug v1.0, docs/spec.md 5).
//
// Two Project 1 async_fifo instances, depth 2 (ADDR_WIDTH 1), SYNC_STAGES 2: requests TCK -> clk_cpu
// (41 bits), responses clk_cpu -> TCK (34 bits). At most one request is ever in flight (dtm.sv), so
// neither FIFO is ever full. Both sides of both FIFOs are reset from ext_rst_n only (the FIFO's rule
// that its two resets are asserted together, async_fifo/docs/interface.md 3).
`default_nettype none

module dmi_cdc #(
  parameter int SYNC_STAGES = 2,
  localparam int REQ_W = 41,
  localparam int RESP_W = 34
) (
  // TCK domain
  input  wire logic              tck,
  input  wire logic              tck_rst_n,
  input  wire logic              t_req_winc,
  input  wire logic [REQ_W-1:0]  t_req_wdata,
  output logic                   t_req_wfull,
  input  wire logic              t_resp_rinc,
  output logic [RESP_W-1:0]      t_resp_rdata,
  output logic                   t_resp_rempty,
  // clk_cpu domain
  input  wire logic              clk,
  input  wire logic              rst_n,
  input  wire logic              c_req_rinc,
  output logic [REQ_W-1:0]       c_req_rdata,
  output logic                   c_req_rempty,
  input  wire logic              c_resp_winc,
  input  wire logic [RESP_W-1:0] c_resp_wdata,
  output logic                   c_resp_wfull
);
  /* verilator lint_off PINCONNECTEMPTY */
  async_fifo #(.DATA_WIDTH(REQ_W), .ADDR_WIDTH(1), .SYNC_STAGES(SYNC_STAGES)) u_req (
      .wclk(tck), .wrst_n(tck_rst_n), .winc(t_req_winc), .wdata(t_req_wdata), .wfull(t_req_wfull), .wr_level(),
      .rclk(clk), .rrst_n(rst_n), .rinc(c_req_rinc), .rdata(c_req_rdata), .rempty(c_req_rempty), .rd_level());

  async_fifo #(.DATA_WIDTH(RESP_W), .ADDR_WIDTH(1), .SYNC_STAGES(SYNC_STAGES)) u_resp (
      .wclk(clk), .wrst_n(rst_n), .winc(c_resp_winc), .wdata(c_resp_wdata), .wfull(c_resp_wfull), .wr_level(),
      .rclk(tck), .rrst_n(tck_rst_n), .rinc(t_resp_rinc), .rdata(t_resp_rdata), .rempty(t_resp_rempty),
      .rd_level());
  /* verilator lint_on PINCONNECTEMPTY */
endmodule

`default_nettype wire
