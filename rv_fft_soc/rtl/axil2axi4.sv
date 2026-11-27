// axil2axi4.sv -- AXI4-Lite slave to single-beat AXI4 master (rv_fft_soc v2.2, Project 7 plan section 2.8).
//
// The CPU reaches the SDRAM window (0x9000_0000-0x9FFF_FFFF) through axil_interconnect, which issues one
// AXI4-Lite transaction at a time; this bridge turns each into one AXI4 burst of one 4-byte beat (AxLEN 0,
// AxSIZE 2, INCR, ID 0) for the crossbar. CPU accesses to SDRAM are therefore uncached MMIO: nothing caches
// SDRAM, so no snooping is needed (a stated design decision, not an omission).
//
//   write: AW and W are taken (in either order) into holding registers; AW and W (WLAST = 1) are then
//          presented to the AXI4 side, each until its own handshake; B is returned with the slave's BRESP.
//   read:  AR is taken, presented until its handshake; the single R beat (RLAST = 1) is returned with its
//          RRESP. A read and a write may be in progress together; each direction has one at a time.
// AWPROT / ARPROT are accepted and ignored. All AXI4-side VALIDs and AXI4-Lite-side READY / VALID are flops.
`default_nettype none

module axil2axi4 #(
  parameter int ID_W = 1
) (
  input  wire logic            clk,
  input  wire logic            rst_n,
  // AXI4-Lite slave
  input  wire logic [31:0]     s_axil_awaddr,
  input  wire logic [2:0]      s_axil_awprot,
  input  wire logic            s_axil_awvalid,
  output logic                 s_axil_awready,
  input  wire logic [31:0]     s_axil_wdata,
  input  wire logic [3:0]      s_axil_wstrb,
  input  wire logic            s_axil_wvalid,
  output logic                 s_axil_wready,
  output logic [1:0]           s_axil_bresp,
  output logic                 s_axil_bvalid,
  input  wire logic            s_axil_bready,
  input  wire logic [31:0]     s_axil_araddr,
  input  wire logic [2:0]      s_axil_arprot,
  input  wire logic            s_axil_arvalid,
  output logic                 s_axil_arready,
  output logic [31:0]          s_axil_rdata,
  output logic [1:0]           s_axil_rresp,
  output logic                 s_axil_rvalid,
  input  wire logic            s_axil_rready,
  // AXI4 master
  output logic [ID_W-1:0]      m_axi_awid,
  output logic [31:0]          m_axi_awaddr,
  output logic [7:0]           m_axi_awlen,
  output logic [2:0]           m_axi_awsize,
  output logic [1:0]           m_axi_awburst,
  output logic                 m_axi_awvalid,
  input  wire logic            m_axi_awready,
  output logic [31:0]          m_axi_wdata,
  output logic [3:0]           m_axi_wstrb,
  output logic                 m_axi_wlast,
  output logic                 m_axi_wvalid,
  input  wire logic            m_axi_wready,
  input  wire logic [ID_W-1:0] m_axi_bid,
  input  wire logic [1:0]      m_axi_bresp,
  input  wire logic            m_axi_bvalid,
  output logic                 m_axi_bready,
  output logic [ID_W-1:0]      m_axi_arid,
  output logic [31:0]          m_axi_araddr,
  output logic [7:0]           m_axi_arlen,
  output logic [2:0]           m_axi_arsize,
  output logic [1:0]           m_axi_arburst,
  output logic                 m_axi_arvalid,
  input  wire logic            m_axi_arready,
  input  wire logic [ID_W-1:0] m_axi_rid,
  input  wire logic [31:0]     m_axi_rdata,
  input  wire logic [1:0]      m_axi_rresp,
  input  wire logic            m_axi_rlast,
  input  wire logic            m_axi_rvalid,
  output logic                 m_axi_rready
);
  // ------------------------------------------------------------------ write
  typedef enum logic [1:0] { W_IDLE, W_SEND, W_RESP, W_BACK } wstate_e;
  wstate_e ws;
  logic aw_held, w_held, aw_sent, w_sent;
  assign m_axi_awid = '0;
  assign m_axi_awlen = 8'd0;
  assign m_axi_awsize = 3'd2;
  assign m_axi_awburst = 2'b01;
  assign m_axi_wlast = 1'b1;
  assign m_axi_bready = (ws == W_RESP);

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      ws <= W_IDLE; aw_held <= 1'b0; w_held <= 1'b0; aw_sent <= 1'b0; w_sent <= 1'b0;
      s_axil_awready <= 1'b0; s_axil_wready <= 1'b0; s_axil_bvalid <= 1'b0; s_axil_bresp <= 2'b00;
      m_axi_awvalid <= 1'b0; m_axi_wvalid <= 1'b0; m_axi_awaddr <= '0; m_axi_wdata <= '0; m_axi_wstrb <= '0;
    end else begin
      s_axil_awready <= 1'b0;
      s_axil_wready <= 1'b0;
      case (ws)
        W_IDLE: begin
          // take AW and W into the holding registers (READY pulses for one cycle per beat)
          if (!aw_held && s_axil_awvalid && !s_axil_awready) begin
            s_axil_awready <= 1'b1; aw_held <= 1'b1; m_axi_awaddr <= s_axil_awaddr;
          end
          if (!w_held && s_axil_wvalid && !s_axil_wready) begin
            s_axil_wready <= 1'b1; w_held <= 1'b1; m_axi_wdata <= s_axil_wdata; m_axi_wstrb <= s_axil_wstrb;
          end
          if (aw_held && w_held) begin
            ws <= W_SEND; m_axi_awvalid <= 1'b1; m_axi_wvalid <= 1'b1; aw_sent <= 1'b0; w_sent <= 1'b0;
          end
        end
        W_SEND: begin
          if (m_axi_awvalid && m_axi_awready) begin m_axi_awvalid <= 1'b0; aw_sent <= 1'b1; end
          if (m_axi_wvalid && m_axi_wready) begin m_axi_wvalid <= 1'b0; w_sent <= 1'b1; end
          if ((aw_sent || (m_axi_awvalid && m_axi_awready)) && (w_sent || (m_axi_wvalid && m_axi_wready)))
            ws <= W_RESP;
        end
        W_RESP: if (m_axi_bvalid) begin
          s_axil_bvalid <= 1'b1; s_axil_bresp <= m_axi_bresp; ws <= W_BACK;
        end
        default: if (s_axil_bready) begin              // W_BACK
          s_axil_bvalid <= 1'b0; aw_held <= 1'b0; w_held <= 1'b0; ws <= W_IDLE;
        end
      endcase
    end
  end

  // ------------------------------------------------------------------ read
  typedef enum logic [1:0] { R_IDLE, R_SEND, R_RESP, R_BACK } rstate_e;
  rstate_e rs;
  assign m_axi_arid = '0;
  assign m_axi_arlen = 8'd0;
  assign m_axi_arsize = 3'd2;
  assign m_axi_arburst = 2'b01;
  assign m_axi_rready = (rs == R_RESP);

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      rs <= R_IDLE; s_axil_arready <= 1'b0; s_axil_rvalid <= 1'b0; s_axil_rdata <= '0; s_axil_rresp <= 2'b00;
      m_axi_arvalid <= 1'b0; m_axi_araddr <= '0;
    end else begin
      s_axil_arready <= 1'b0;
      case (rs)
        R_IDLE: if (s_axil_arvalid && !s_axil_arready) begin
          s_axil_arready <= 1'b1; m_axi_araddr <= s_axil_araddr; m_axi_arvalid <= 1'b1; rs <= R_SEND;
        end
        R_SEND: if (m_axi_arready) begin m_axi_arvalid <= 1'b0; rs <= R_RESP; end
        R_RESP: if (m_axi_rvalid) begin
          s_axil_rvalid <= 1'b1; s_axil_rdata <= m_axi_rdata; s_axil_rresp <= m_axi_rresp; rs <= R_BACK;
        end
        default: if (s_axil_rready) begin s_axil_rvalid <= 1'b0; rs <= R_IDLE; end   // R_BACK
      endcase
    end
  end

  wire unused = ^{s_axil_awprot, s_axil_arprot, m_axi_bid, m_axi_rid, m_axi_rlast};

`ifndef SYNTHESIS
  // the slave answers a single-beat read with one beat, marked last
  a_rlast: assert property (@(posedge clk) disable iff (!rst_n) (m_axi_rvalid && m_axi_rready) |-> m_axi_rlast)
    else $error("[ASSERT] axil2axi4: R beat without RLAST");
`endif
endmodule

`default_nettype wire
