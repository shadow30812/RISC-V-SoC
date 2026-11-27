// mmio2axil_double_issue.sv -- FAULT VARIANT of rtl/mmio2axil.sv
// (simulation-only validation defect; never use in a design)
//
// What is wrong
//   WAIT_RESP goes straight back to IDLE in the cycle it raises mmio_ready,
//   skipping DONE. That looks harmless (one cycle saved per access), but in the
//   cycle where the registered mmio_ready is high the instruction is still in
//   MEM with mmio_req high (C2: it leaves at the END of that cycle), and the
//   bridge is already back in IDLE: it latches the same instruction again and
//   issues a second transaction for it. A read of RX DATA pops two results; a
//   write of TX DATA pushes the sample twice; the second transaction's
//   mmio_ready is then taken by the next MMIO instruction, which completes
//   with stale data.
//
// Expected detection: the exactly-once checks (one AR, or one AW + one W, per
// MMIO instruction) and, at system level, a missing-sample failure.
// Same ports as mmio2axil; selected by the benches with DUT_KIND.
//
`default_nettype none

module mmio2axil_double_issue (
  input  wire logic        clk,
  input  wire logic        rst_n,
  // RV32I MMIO port (rv32i_core)
  input  wire logic        mmio_req,
  input  wire logic        mmio_wr_en,
  input  wire logic [31:0] mmio_addr,
  input  wire logic [31:0] mmio_wdata,
  output logic      [31:0] mmio_rdata,
  output logic             mmio_ready,
  // AXI4-Lite master
  output logic      [31:0] m_axil_awaddr,
  output logic      [ 2:0] m_axil_awprot,
  output logic             m_axil_awvalid,
  input  wire logic        m_axil_awready,
  output logic      [31:0] m_axil_wdata,
  output logic      [ 3:0] m_axil_wstrb,
  output logic             m_axil_wvalid,
  input  wire logic        m_axil_wready,
  input  wire logic [ 1:0] m_axil_bresp,
  input  wire logic        m_axil_bvalid,
  output logic             m_axil_bready,
  output logic      [31:0] m_axil_araddr,
  output logic      [ 2:0] m_axil_arprot,
  output logic             m_axil_arvalid,
  input  wire logic        m_axil_arready,
  input  wire logic [31:0] m_axil_rdata,
  input  wire logic [ 1:0] m_axil_rresp,
  input  wire logic        m_axil_rvalid,
  output logic             m_axil_rready,
  // bus-error event, for axil_timer: one pulse per non-OKAY response
  output logic             err_valid,
  output logic      [ 1:0] err_resp,
  output logic      [31:0] err_addr,
  output logic             err_write
);
  localparam logic [1:0] RESP_OKAY = 2'b00;

  typedef enum logic [1:0] {
    IDLE      = 2'd0,
    ISSUE     = 2'd1,
    WAIT_RESP = 2'd2,
    DONE      = 2'd3
  } state_t;

  state_t      state;
  logic [31:0] addr_q;
  logic        write_q;

  // One address register serves both channels; only one is ever valid
  assign m_axil_awaddr = addr_q;
  assign m_axil_araddr = addr_q;
  assign m_axil_awprot = 3'b000;
  assign m_axil_arprot = 3'b000;
  assign m_axil_wstrb  = 4'hF;

  // A request channel is finished when it was never raised or handshakes now
  wire aw_finishing = !m_axil_awvalid || m_axil_awready;
  wire w_finishing  = !m_axil_wvalid || m_axil_wready;

  wire       resp_hs   = write_q ? (m_axil_bvalid && m_axil_bready) : (m_axil_rvalid && m_axil_rready);
  wire [1:0] resp_code = write_q ? m_axil_bresp : m_axil_rresp;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      state          <= IDLE;
      addr_q         <= '0;
      write_q        <= 1'b0;
      m_axil_wdata   <= '0;
      m_axil_awvalid <= 1'b0;
      m_axil_wvalid  <= 1'b0;
      m_axil_arvalid <= 1'b0;
      m_axil_bready  <= 1'b0;
      m_axil_rready  <= 1'b0;
      mmio_ready     <= 1'b0;
      mmio_rdata     <= '0;
      err_valid      <= 1'b0;
      err_resp       <= RESP_OKAY;
      err_addr       <= '0;
      err_write      <= 1'b0;
    end else begin
      mmio_ready <= 1'b0;
      err_valid  <= 1'b0;
      unique case (state)
        IDLE: begin
          if (mmio_req) begin
            addr_q  <= mmio_addr;
            write_q <= mmio_wr_en;
            if (mmio_wr_en) begin
              m_axil_wdata   <= mmio_wdata;
              m_axil_awvalid <= 1'b1;
              m_axil_wvalid  <= 1'b1;
            end else begin
              m_axil_arvalid <= 1'b1;
            end
            state <= ISSUE;
          end
        end

        ISSUE: begin
          if (write_q) begin
            if (m_axil_awready) m_axil_awvalid <= 1'b0;
            if (m_axil_wready) m_axil_wvalid <= 1'b0;
            if (aw_finishing && w_finishing) begin
              m_axil_bready <= 1'b1;
              state         <= WAIT_RESP;
            end
          end else if (m_axil_arready) begin
            m_axil_arvalid <= 1'b0;
            m_axil_rready  <= 1'b1;
            state          <= WAIT_RESP;
          end
        end

        WAIT_RESP: begin
          if (resp_hs) begin
            m_axil_bready <= 1'b0;
            m_axil_rready <= 1'b0;
            // RV32I has no bus-error trap: the access completes, reads give 0
            mmio_rdata    <= (!write_q && resp_code == RESP_OKAY) ? m_axil_rdata : 32'h0;
            mmio_ready    <= 1'b1;
            err_valid     <= (resp_code != RESP_OKAY);
            err_resp      <= resp_code;
            err_addr      <= addr_q;
            err_write     <= write_q;
            state         <= IDLE;  // FAULT: no DONE state
          end
        end

        DONE: begin
          state <= IDLE;  // the instruction leaves MEM at the end of this cycle
        end

        default: state <= IDLE;
      endcase
    end
  end

endmodule

`default_nettype wire
