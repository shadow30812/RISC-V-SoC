// mmio2axil.sv -- RV32I MEM-stage MMIO port -> AXI4-Lite master.
//
// The core holds mmio_req (and address, data, direction) high for as long as
// an MMIO instruction sits in MEM, and lets it leave at the end of the cycle
// in which mmio_ready is high (docs/architecture.md section 4, C1-C5). The
// bridge turns that level into exactly one AXI4-Lite transaction:
//
//   IDLE      --mmio_req-->  ISSUE      latch addr / data / direction
//   ISSUE     read:  ARVALID until the AR handshake
//             write: AWVALID and WVALID raised together, each held until its
//                    own handshake (accepted independently)
//   WAIT_RESP RREADY / BREADY = 1 until the response handshake
//   DONE      mmio_ready = 1 for this one cycle, mmio_rdata = captured data
//             (0 on an error response); err_valid pulses on SLVERR / DECERR
//   -> IDLE
//
// Exactly once: ISSUE is entered only from IDLE, IDLE only after DONE, and
// the instruction leaves MEM at the end of DONE (C2), so an mmio_req seen in
// IDLE always belongs to a new instruction (C5).
//
// MMIO is word-only: WSTRB = 4'hF, AxPROT = 0. All outputs come from flops.
// A response can only follow the last request handshake, so BREADY / RREADY
// are needed only in WAIT_RESP.

`default_nettype none

module mmio2axil (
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
            state         <= DONE;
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
