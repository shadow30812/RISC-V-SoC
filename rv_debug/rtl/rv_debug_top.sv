// rv_debug_top.sv -- the complete debug block (rv_debug v1.0, docs/spec.md 3): JTAG DTM (TCK domain),
// DMI clock crossing, debug module and system bus router (clk_cpu domain).
`default_nettype none

module rv_debug_top #(
  parameter logic [31:0] IDCODE         = 32'h1000_8001,
  parameter int          DTM_IDLE       = 2,
  parameter int          RAM_ADDR_WIDTH = 12,
  parameter int          SYNC_STAGES    = 2
) (
  // JTAG pins
  input  wire logic tck,
  input  wire logic tms,
  input  wire logic tdi,
  input  wire logic trst_n,
  output logic      tdo,
  // resets: ext_rst_n is the raw asynchronous system reset; rst_n is its clk_cpu-synchronised copy
  input  wire logic ext_rst_n,
  input  wire logic clk,
  input  wire logic rst_n,
  // hart
  output logic        halt_req,
  output logic        resume_req,
  input  wire logic   hart_halted,
  input  wire logic   hart_resume_ack,
  input  wire logic   hart_unavail,
  output logic        reg_req,
  output logic        reg_we,
  output logic [15:0] reg_no,
  output logic [31:0] reg_wdata,
  input  wire logic   reg_ack,
  input  wire logic   reg_err,
  input  wire logic [31:0] reg_rdata,
  output logic        ndmreset,
  // instruction RAM debug port
  output logic                      imem_en,
  output logic                      imem_we,
  output logic [3:0]                imem_be,
  output logic [RAM_ADDR_WIDTH-1:0] imem_addr,
  output logic [31:0]               imem_wdata,
  input  wire logic [31:0]          imem_rdata,
  // data RAM AXI4 master (single beats; ID 0, LEN 0, SIZE 2, INCR are constants for the integrator)
  output logic [31:0] m_axi_awaddr,
  output logic        m_axi_awvalid,
  input  wire logic   m_axi_awready,
  output logic [31:0] m_axi_wdata,
  output logic [3:0]  m_axi_wstrb,
  output logic        m_axi_wvalid,
  input  wire logic   m_axi_wready,
  input  wire logic [1:0] m_axi_bresp,
  input  wire logic   m_axi_bvalid,
  output logic        m_axi_bready,
  output logic [31:0] m_axi_araddr,
  output logic        m_axi_arvalid,
  input  wire logic   m_axi_arready,
  input  wire logic [31:0] m_axi_rdata,
  input  wire logic [1:0] m_axi_rresp,
  input  wire logic   m_axi_rvalid,
  output logic        m_axi_rready,
  // MMIO AXI4-Lite master
  output logic [31:0] m_axil_awaddr,
  output logic        m_axil_awvalid,
  input  wire logic   m_axil_awready,
  output logic [31:0] m_axil_wdata,
  output logic [3:0]  m_axil_wstrb,
  output logic        m_axil_wvalid,
  input  wire logic   m_axil_wready,
  input  wire logic [1:0] m_axil_bresp,
  input  wire logic   m_axil_bvalid,
  output logic        m_axil_bready,
  output logic [31:0] m_axil_araddr,
  output logic        m_axil_arvalid,
  input  wire logic   m_axil_arready,
  input  wire logic [31:0] m_axil_rdata,
  input  wire logic [1:0] m_axil_rresp,
  input  wire logic   m_axil_rvalid,
  output logic        m_axil_rready
);
  logic tck_rst_n;
  rst_sync #(.STAGES(SYNC_STAGES)) u_rst_tck (.clk(tck), .arst_n(ext_rst_n), .rst_n(tck_rst_n));

  logic        t_req_winc, t_req_wfull, t_resp_rinc, t_resp_rempty;
  logic [40:0] t_req_wdata;
  logic [33:0] t_resp_rdata;
  logic        c_req_rinc, c_req_rempty, c_resp_winc, c_resp_wfull;
  logic [40:0] c_req_rdata;
  logic [33:0] c_resp_wdata;

  dtm #(.IDCODE(IDCODE), .DTM_IDLE(DTM_IDLE)) u_dtm (
      .tck(tck), .tck_rst_n(tck_rst_n), .trst_n(trst_n), .tms(tms), .tdi(tdi), .tdo(tdo),
      .req_winc(t_req_winc), .req_wdata(t_req_wdata), .req_wfull(t_req_wfull),
      .resp_rinc(t_resp_rinc), .resp_rdata(t_resp_rdata), .resp_rempty(t_resp_rempty));

  dmi_cdc #(.SYNC_STAGES(SYNC_STAGES)) u_cdc (
      .tck(tck), .tck_rst_n(tck_rst_n), .t_req_winc(t_req_winc), .t_req_wdata(t_req_wdata),
      .t_req_wfull(t_req_wfull), .t_resp_rinc(t_resp_rinc), .t_resp_rdata(t_resp_rdata),
      .t_resp_rempty(t_resp_rempty),
      .clk(clk), .rst_n(rst_n), .c_req_rinc(c_req_rinc), .c_req_rdata(c_req_rdata), .c_req_rempty(c_req_rempty),
      .c_resp_winc(c_resp_winc), .c_resp_wdata(c_resp_wdata), .c_resp_wfull(c_resp_wfull));

  logic        sb_req, sb_we, sb_ack;
  logic [31:0] sb_addr, sb_wdata, sb_rdata;
  logic [1:0]  sb_size;
  logic [2:0]  sb_err;

  dm_top u_dm (
      .clk(clk), .rst_n(rst_n),
      .req_rempty(c_req_rempty), .req_rdata(c_req_rdata), .req_rinc(c_req_rinc),
      .resp_winc(c_resp_winc), .resp_wdata(c_resp_wdata),
      .halt_req(halt_req), .resume_req(resume_req), .hart_halted(hart_halted),
      .hart_resume_ack(hart_resume_ack), .hart_unavail(hart_unavail),
      .reg_req(reg_req), .reg_we(reg_we), .reg_no(reg_no), .reg_wdata(reg_wdata),
      .reg_ack(reg_ack), .reg_err(reg_err), .reg_rdata(reg_rdata),
      .ndmreset(ndmreset),
      .sb_req(sb_req), .sb_we(sb_we), .sb_addr(sb_addr), .sb_size(sb_size), .sb_wdata(sb_wdata),
      .sb_ack(sb_ack), .sb_rdata(sb_rdata), .sb_err(sb_err));

  sba_router #(.RAM_ADDR_WIDTH(RAM_ADDR_WIDTH)) u_router (
      .clk(clk), .rst_n(rst_n),
      .sb_req(sb_req), .sb_we(sb_we), .sb_addr(sb_addr), .sb_size(sb_size), .sb_wdata(sb_wdata),
      .sb_ack(sb_ack), .sb_rdata(sb_rdata), .sb_err(sb_err),
      .imem_en(imem_en), .imem_we(imem_we), .imem_be(imem_be), .imem_addr(imem_addr),
      .imem_wdata(imem_wdata), .imem_rdata(imem_rdata),
      .m_axi_awaddr(m_axi_awaddr), .m_axi_awvalid(m_axi_awvalid), .m_axi_awready(m_axi_awready),
      .m_axi_wdata(m_axi_wdata), .m_axi_wstrb(m_axi_wstrb), .m_axi_wvalid(m_axi_wvalid),
      .m_axi_wready(m_axi_wready), .m_axi_bresp(m_axi_bresp), .m_axi_bvalid(m_axi_bvalid),
      .m_axi_bready(m_axi_bready), .m_axi_araddr(m_axi_araddr), .m_axi_arvalid(m_axi_arvalid),
      .m_axi_arready(m_axi_arready), .m_axi_rdata(m_axi_rdata), .m_axi_rresp(m_axi_rresp),
      .m_axi_rvalid(m_axi_rvalid), .m_axi_rready(m_axi_rready),
      .m_axil_awaddr(m_axil_awaddr), .m_axil_awvalid(m_axil_awvalid), .m_axil_awready(m_axil_awready),
      .m_axil_wdata(m_axil_wdata), .m_axil_wstrb(m_axil_wstrb), .m_axil_wvalid(m_axil_wvalid),
      .m_axil_wready(m_axil_wready), .m_axil_bresp(m_axil_bresp), .m_axil_bvalid(m_axil_bvalid),
      .m_axil_bready(m_axil_bready), .m_axil_araddr(m_axil_araddr), .m_axil_arvalid(m_axil_arvalid),
      .m_axil_arready(m_axil_arready), .m_axil_rdata(m_axil_rdata), .m_axil_rresp(m_axil_rresp),
      .m_axil_rvalid(m_axil_rvalid), .m_axil_rready(m_axil_rready));

  wire logic unused = &{1'b0, c_resp_wfull};
endmodule

`default_nettype wire
