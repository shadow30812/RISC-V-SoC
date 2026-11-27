// axil_arb2.sv -- two AXI4-Lite masters onto one slave port (rv_fft_soc v2.3, EN_DEBUG; rv_debug spec 11.2).
//
// M0 is the CPU's mmio2axil bridge, M1 the debug module's system bus access; the slave is
// axil_interconnect, which has exactly one master port. Each master issues one transaction at a time
// (a write: AW + W, then B; or a read: AR, then R), and one transaction owns the slave port at a time.
//   * Parked on M0: while nothing is in flight the grant is M0 and M0's channels pass through
//     combinationally, so with M1 idle the CPU sees exactly the timing it has without the arbiter.
//   * The owner is fixed from the first cycle its AWVALID, WVALID or ARVALID is high (a VALID, once
//     presented, is never withdrawn from the slave) until its B or R handshake.
//   * Round-robin: when the port is free and both masters present a VALID, the one not served last
//     wins, so a master waits at most one transaction of the other.
`default_nettype none

module axil_arb2 (
  input  wire logic        clk,
  input  wire logic        rst_n,
  // slave ports (from the two masters), index 0 / 1
  input  wire logic [31:0] s_awaddr  [2],
  input  wire logic [2:0]  s_awprot  [2],
  input  wire logic        s_awvalid [2],
  output logic             s_awready [2],
  input  wire logic [31:0] s_wdata   [2],
  input  wire logic [3:0]  s_wstrb   [2],
  input  wire logic        s_wvalid  [2],
  output logic             s_wready  [2],
  output logic [1:0]       s_bresp   [2],
  output logic             s_bvalid  [2],
  input  wire logic        s_bready  [2],
  input  wire logic [31:0] s_araddr  [2],
  input  wire logic [2:0]  s_arprot  [2],
  input  wire logic        s_arvalid [2],
  output logic             s_arready [2],
  output logic [31:0]      s_rdata   [2],
  output logic [1:0]       s_rresp   [2],
  output logic             s_rvalid  [2],
  input  wire logic        s_rready  [2],
  // master port (to the slave)
  output logic [31:0]      m_awaddr,
  output logic [2:0]       m_awprot,
  output logic             m_awvalid,
  input  wire logic        m_awready,
  output logic [31:0]      m_wdata,
  output logic [3:0]       m_wstrb,
  output logic             m_wvalid,
  input  wire logic        m_wready,
  input  wire logic [1:0]  m_bresp,
  input  wire logic        m_bvalid,
  output logic             m_bready,
  output logic [31:0]      m_araddr,
  output logic [2:0]       m_arprot,
  output logic             m_arvalid,
  input  wire logic        m_arready,
  input  wire logic [31:0] m_rdata,
  input  wire logic [1:0]  m_rresp,
  input  wire logic        m_rvalid,
  output logic             m_rready
);
  logic active, owner, last;
  wire logic req0 = s_awvalid[0] || s_wvalid[0] || s_arvalid[0];
  wire logic req1 = s_awvalid[1] || s_wvalid[1] || s_arvalid[1];
  // selection while nothing is in flight: parked on M0, round-robin when both ask
  wire logic pick = (req0 && req1) ? !last : req1;
  wire logic g    = active ? owner : pick;

  always_comb begin
    m_awaddr  = s_awaddr[g];  m_awprot = s_awprot[g];  m_awvalid = s_awvalid[g];
    m_wdata   = s_wdata[g];   m_wstrb  = s_wstrb[g];   m_wvalid  = s_wvalid[g];
    m_araddr  = s_araddr[g];  m_arprot = s_arprot[g];  m_arvalid = s_arvalid[g];
    m_bready  = s_bready[g];  m_rready = s_rready[g];
    for (int i = 0; i < 2; i++) begin
      s_awready[i] = (g == 1'(i)) && m_awready;
      s_wready[i]  = (g == 1'(i)) && m_wready;
      s_arready[i] = (g == 1'(i)) && m_arready;
      s_bvalid[i]  = (g == 1'(i)) && m_bvalid;
      s_rvalid[i]  = (g == 1'(i)) && m_rvalid;
      s_bresp[i]   = m_bresp;
      s_rresp[i]   = m_rresp;
      s_rdata[i]   = m_rdata;
    end
  end

  wire logic done = (m_bvalid && m_bready) || (m_rvalid && m_rready);
  always_ff @(posedge clk or negedge rst_n)
    if (!rst_n) begin
      active <= 1'b0; owner <= 1'b0; last <= 1'b1;
    end else if (active) begin
      if (done) active <= 1'b0;
    end else if (g ? req1 : req0) begin
      active <= !done;                 // (a slave answering in the same cycle frees the port at once)
      owner  <= g;
      last   <= g;
    end

`ifndef SYNTHESIS
  // each master has at most one transaction in flight, and never a read and a write at once
  always @(posedge clk)
    if (rst_n) for (int i = 0; i < 2; i++)
      if ((s_awvalid[i] || s_wvalid[i]) && s_arvalid[i])
        $display("[ASSERT] axil_arb2: master %0d presents a read and a write at once", i);
`endif
endmodule

`default_nettype wire
