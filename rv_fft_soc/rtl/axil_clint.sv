// axil_clint.sv -- RISC-V core-local interruptor (CLINT) for the v2.0 core:
// machine software interrupt, machine timer and the 64-bit mtime counter
// (docs/memory_map.md section 9). Present only in the precise-mode SoC
// (soc_top PRECISE = 1), at 0x8006_0000.
//
// Front end: fft_amba's axi_lite_slave (ADDR_W = 16); the bank answers every
// request in the cycle it is made (ack = req), like axil_timer. Register
// offsets are the standard SiFive / QEMU CLINT layout, so off-the-shelf
// RISC-V firmware finds them:
//
//   0x0000 MSIP        R/W  [0] machine software interrupt pending (irq_software)
//   0x4000 MTIMECMP_LO R/W  timer compare, low word   (reset: all ones, no interrupt)
//   0x4004 MTIMECMP_HI R/W  timer compare, high word
//   0xBFF8 MTIME_LO    R/W  64-bit counter, +1 per clk_cpu cycle from reset
//   0xBFFC MTIME_HI    R/W
//   else                    SLVERR; also any write with WSTRB != 4'hF (no side effect)
//
// irq_timer = (mtime >= mtimecmp), a level that firmware clears by writing a
// later mtimecmp. mtime also drives the core's time / timeh CSRs. A write to
// one half of mtime replaces that half (the increment of that cycle is lost:
// the counter then counts on from the written value).
//
// Design choices (docs/phase_g.md): the counter runs on clk_cpu, not a
// separate always-on clock, because the SoC has no low-power mode; MTIME is
// writable (the privileged specification allows it, and it lets a test start
// near a 32-bit carry); MSIP and the compare are reset to "no interrupt".

`default_nettype none

module axil_clint (
  input  wire logic        clk,
  input  wire logic        rst_n,
  // AXI4-Lite slave
  input  wire logic [15:0] s_axil_awaddr,
  input  wire logic [ 2:0] s_axil_awprot,
  input  wire logic        s_axil_awvalid,
  output logic             s_axil_awready,
  input  wire logic [31:0] s_axil_wdata,
  input  wire logic [ 3:0] s_axil_wstrb,
  input  wire logic        s_axil_wvalid,
  output logic             s_axil_wready,
  output logic      [ 1:0] s_axil_bresp,
  output logic             s_axil_bvalid,
  input  wire logic        s_axil_bready,
  input  wire logic [15:0] s_axil_araddr,
  input  wire logic [ 2:0] s_axil_arprot,
  input  wire logic        s_axil_arvalid,
  output logic             s_axil_arready,
  output logic      [31:0] s_axil_rdata,
  output logic      [ 1:0] s_axil_rresp,
  output logic             s_axil_rvalid,
  input  wire logic        s_axil_rready,
  // to the core
  output logic             irq_software,
  output logic             irq_timer,
  output logic      [63:0] mtime
);
  localparam logic [15:0] A_MSIP = 16'h0000, A_CMP_LO = 16'h4000, A_CMP_HI = 16'h4004,
                          A_TIME_LO = 16'hBFF8, A_TIME_HI = 16'hBFFC;

  logic [15:0] wr_addr, rd_addr;
  logic [31:0] wr_data, rd_data;
  logic [3:0]  wr_strb;
  logic        wr_req, rd_req, wr_err, rd_err;

  axi_lite_slave #(.ADDR_W(16), .DATA_W(32)) u_axil (
      .clk(clk), .rst_n(rst_n),
      .s_axil_awaddr(s_axil_awaddr), .s_axil_awprot(s_axil_awprot), .s_axil_awvalid(s_axil_awvalid),
      .s_axil_awready(s_axil_awready), .s_axil_wdata(s_axil_wdata), .s_axil_wstrb(s_axil_wstrb),
      .s_axil_wvalid(s_axil_wvalid), .s_axil_wready(s_axil_wready), .s_axil_bresp(s_axil_bresp),
      .s_axil_bvalid(s_axil_bvalid), .s_axil_bready(s_axil_bready), .s_axil_araddr(s_axil_araddr),
      .s_axil_arprot(s_axil_arprot), .s_axil_arvalid(s_axil_arvalid), .s_axil_arready(s_axil_arready),
      .s_axil_rdata(s_axil_rdata), .s_axil_rresp(s_axil_rresp), .s_axil_rvalid(s_axil_rvalid),
      .s_axil_rready(s_axil_rready),
      .wr_req(wr_req), .wr_addr(wr_addr), .wr_data(wr_data), .wr_strb(wr_strb), .wr_ack(wr_req), .wr_err(wr_err),
      .rd_req(rd_req), .rd_addr(rd_addr), .rd_ack(rd_req), .rd_data(rd_data), .rd_err(rd_err));

  logic        msip;
  logic [63:0] mtimecmp;

  function automatic logic known(input logic [15:0] a);
    return a == A_MSIP || a == A_CMP_LO || a == A_CMP_HI || a == A_TIME_LO || a == A_TIME_HI;
  endfunction

  assign wr_err = !known(wr_addr) || (wr_strb != 4'hF);
  wire   wr_do  = wr_req && !wr_err;
  assign rd_err = !known(rd_addr);

  always_comb begin
    unique case (rd_addr)
      A_MSIP:    rd_data = {31'h0, msip};
      A_CMP_LO:  rd_data = mtimecmp[31:0];
      A_CMP_HI:  rd_data = mtimecmp[63:32];
      A_TIME_LO: rd_data = mtime[31:0];
      A_TIME_HI: rd_data = mtime[63:32];
      default:   rd_data = 32'h0;
    endcase
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      msip     <= 1'b0;
      mtimecmp <= '1;
      mtime    <= '0;
    end else begin
      mtime <= mtime + 64'd1;
      if (wr_do) begin
        unique case (wr_addr)
          A_MSIP:    msip            <= wr_data[0];
          A_CMP_LO:  mtimecmp[31:0]  <= wr_data;
          A_CMP_HI:  mtimecmp[63:32] <= wr_data;
          A_TIME_LO: mtime[31:0]     <= wr_data;
          A_TIME_HI: mtime[63:32]    <= wr_data;
          default: ;
        endcase
      end
    end
  end

  assign irq_software = msip;
  assign irq_timer    = (mtime >= mtimecmp);
endmodule

`default_nettype wire
