// axi4_arb2.sv -- two AXI4 masters onto the core's data-RAM port (rv_fft_soc v2.3, EN_DEBUG && EN_DMA;
// rv_debug spec 11.3).
//
// M0 is the existing master of that port (axi4_dma in v2.1, the crossbar's slave port 0 with EN_SDRAM),
// M1 the debug module's system bus access (single beats). The read and write directions are arbitrated
// independently, each by a two-state owner machine:
//   IDLE  the grant is parked on M0 (its channels pass through combinationally, so DMA timing is the
//         same as without the arbiter while the debugger is idle); when both masters present a request
//         the one not served last wins. The first cycle the granted master presents AR (reads) or AW / W
//         (writes) makes it the owner: BUSY.
//   BUSY  only the owner's channels are connected; responses go to the owner. The machine counts the
//         owner's outstanding transactions (AR accepted, last R not yet; AW accepted, B not yet) and goes
//         back to IDLE when none is outstanding and the owner presents nothing.
// Because the owner never changes while one of its transactions is open or a VALID it presented is
// waiting, every response returns to the master that asked, IDs pass through unchanged (no ID widening:
// the core's port keeps its 2-bit IDs), and no VALID is ever withdrawn from the slave. Bound on waiting:
// a master waits until the other has finished the transactions it has in flight; with no fairness
// blocking inside BUSY, an M0 that keeps a direction busy back to back (a DMA job) delays M1 until it pauses.
`default_nettype none

module axi4_arb2 #(
  parameter int ID_W = 2
) (
  input  wire logic            clk,
  input  wire logic            rst_n,
  // slave ports (from the masters), index 0 / 1
  input  wire logic [ID_W-1:0] s_awid    [2],
  input  wire logic [31:0]     s_awaddr  [2],
  input  wire logic [7:0]      s_awlen   [2],
  input  wire logic [2:0]      s_awsize  [2],
  input  wire logic [1:0]      s_awburst [2],
  input  wire logic            s_awvalid [2],
  output logic                 s_awready [2],
  input  wire logic [31:0]     s_wdata   [2],
  input  wire logic [3:0]      s_wstrb   [2],
  input  wire logic            s_wlast   [2],
  input  wire logic            s_wvalid  [2],
  output logic                 s_wready  [2],
  output logic [ID_W-1:0]      s_bid     [2],
  output logic [1:0]           s_bresp   [2],
  output logic                 s_bvalid  [2],
  input  wire logic            s_bready  [2],
  input  wire logic [ID_W-1:0] s_arid    [2],
  input  wire logic [31:0]     s_araddr  [2],
  input  wire logic [7:0]      s_arlen   [2],
  input  wire logic [2:0]      s_arsize  [2],
  input  wire logic [1:0]      s_arburst [2],
  input  wire logic            s_arvalid [2],
  output logic                 s_arready [2],
  output logic [ID_W-1:0]      s_rid     [2],
  output logic [31:0]          s_rdata   [2],
  output logic [1:0]           s_rresp   [2],
  output logic                 s_rlast   [2],
  output logic                 s_rvalid  [2],
  input  wire logic            s_rready  [2],
  // master port (to the RAM port)
  output logic [ID_W-1:0]      m_awid,
  output logic [31:0]          m_awaddr,
  output logic [7:0]           m_awlen,
  output logic [2:0]           m_awsize,
  output logic [1:0]           m_awburst,
  output logic                 m_awvalid,
  input  wire logic            m_awready,
  output logic [31:0]          m_wdata,
  output logic [3:0]           m_wstrb,
  output logic                 m_wlast,
  output logic                 m_wvalid,
  input  wire logic            m_wready,
  input  wire logic [ID_W-1:0] m_bid,
  input  wire logic [1:0]      m_bresp,
  input  wire logic            m_bvalid,
  output logic                 m_bready,
  output logic [ID_W-1:0]      m_arid,
  output logic [31:0]          m_araddr,
  output logic [7:0]           m_arlen,
  output logic [2:0]           m_arsize,
  output logic [1:0]           m_arburst,
  output logic                 m_arvalid,
  input  wire logic            m_arready,
  input  wire logic [ID_W-1:0] m_rid,
  input  wire logic [31:0]     m_rdata,
  input  wire logic [1:0]      m_rresp,
  input  wire logic            m_rlast,
  input  wire logic            m_rvalid,
  output logic                 m_rready
);
  // ------------------------------------------------------------------ read direction
  logic r_busy, r_own, r_last;
  logic [4:0] r_cnt;
  wire logic r_pick = (s_arvalid[0] && s_arvalid[1]) ? !r_last : s_arvalid[1];
  wire logic rg = r_busy ? r_own : r_pick;
  wire logic ar_hs = m_arvalid && m_arready;
  wire logic r_end = m_rvalid && m_rready && m_rlast;
  wire logic [4:0] r_cnt_next = r_cnt + 5'(ar_hs) - 5'(r_end);

  always_ff @(posedge clk or negedge rst_n)
    if (!rst_n) begin
      r_busy <= 1'b0; r_own <= 1'b0; r_last <= 1'b1; r_cnt <= '0;
    end else begin
      r_cnt <= r_cnt_next;
      if (!r_busy) begin
        if (s_arvalid[rg]) begin
          r_own <= rg; r_last <= rg;
          r_busy <= 1'b1;            // the owner from its first AR until its reads have drained
        end
      end else if (r_cnt_next == 0 && !(s_arvalid[r_own] && !ar_hs)) begin
        r_busy <= 1'b0;
      end
    end

  // ------------------------------------------------------------------ write direction
  logic w_busy, w_own, w_last;
  logic [4:0] w_cnt;
  wire logic w_req0 = s_awvalid[0] || s_wvalid[0];
  wire logic w_req1 = s_awvalid[1] || s_wvalid[1];
  wire logic w_pick = (w_req0 && w_req1) ? !w_last : w_req1;
  wire logic wg = w_busy ? w_own : w_pick;
  wire logic aw_hs = m_awvalid && m_awready;
  wire logic b_hs  = m_bvalid && m_bready;
  wire logic [4:0] w_cnt_next = w_cnt + 5'(aw_hs) - 5'(b_hs);
  wire logic wg_req = wg ? w_req1 : w_req0;

  always_ff @(posedge clk or negedge rst_n)
    if (!rst_n) begin
      w_busy <= 1'b0; w_own <= 1'b0; w_last <= 1'b1; w_cnt <= '0;
    end else begin
      w_cnt <= w_cnt_next;
      if (!w_busy) begin
        if (wg_req) begin
          w_own <= wg; w_last <= wg; w_busy <= 1'b1;
        end
      end else if (w_cnt_next == 0 && !(s_awvalid[w_own] && !aw_hs) && !s_wvalid[w_own]) begin
        w_busy <= 1'b0;
      end
    end

  // ------------------------------------------------------------------ connections
  always_comb begin
    m_arid = s_arid[rg]; m_araddr = s_araddr[rg]; m_arlen = s_arlen[rg]; m_arsize = s_arsize[rg];
    m_arburst = s_arburst[rg]; m_arvalid = s_arvalid[rg]; m_rready = s_rready[rg];
    m_awid = s_awid[wg]; m_awaddr = s_awaddr[wg]; m_awlen = s_awlen[wg]; m_awsize = s_awsize[wg];
    m_awburst = s_awburst[wg]; m_awvalid = s_awvalid[wg];
    m_wdata = s_wdata[wg]; m_wstrb = s_wstrb[wg]; m_wlast = s_wlast[wg]; m_wvalid = s_wvalid[wg];
    m_bready = s_bready[wg];
    for (int i = 0; i < 2; i++) begin
      s_arready[i] = (rg == 1'(i)) && m_arready;
      s_rvalid[i]  = (rg == 1'(i)) && m_rvalid;
      s_rid[i] = m_rid; s_rdata[i] = m_rdata; s_rresp[i] = m_rresp; s_rlast[i] = m_rlast;
      s_awready[i] = (wg == 1'(i)) && m_awready;
      s_wready[i]  = (wg == 1'(i)) && m_wready;
      s_bvalid[i]  = (wg == 1'(i)) && m_bvalid;
      s_bid[i] = m_bid; s_bresp[i] = m_bresp;
    end
  end

`ifndef SYNTHESIS
  always @(posedge clk) if (rst_n) begin
    if (m_rvalid && r_cnt == 0) $display("[ASSERT] axi4_arb2: R beat with no read outstanding");
    if (m_bvalid && w_cnt == 0) $display("[ASSERT] axi4_arb2: B with no write outstanding");
  end
`endif
endmodule

`default_nettype wire
