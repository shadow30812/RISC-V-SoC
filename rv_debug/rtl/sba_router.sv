// sba_router.sv -- the debugger's view of memory for system bus access (rv_debug v1.0, docs/spec.md 8.2, 8.4).
//
//   IMEM_BASE + [0, 4 << RAM_ADDR_WIDTH)  instruction RAM: the core's dbg_imem port (1-cycle synchronous RAM)
//   DMEM_BASE + [0, 4 << RAM_ADDR_WIDTH)  data RAM: AXI4 master, single beats, always AxSIZE = 2 with WSTRB
//                                         lanes (the core's axi4_ram_port rejects other sizes)
//   MMIO_BASE and up                      AXI4-Lite master into the SoC interconnect; words only (a sub-word
//                                         access answers sberror 7 with no bus access)
//   anything else                         sberror 2, no bus access
// Bus responses: OKAY -> 0, SLVERR -> 7, DECERR -> 2. One access at a time (dm_top holds sb_req until sb_ack).
`default_nettype none

module sba_router #(
  parameter int          RAM_ADDR_WIDTH = 12,
  parameter logic [31:0] IMEM_BASE = 32'h0000_0000,
  parameter logic [31:0] DMEM_BASE = 32'h0001_0000,
  parameter logic [31:0] MMIO_BASE = 32'h8000_0000
) (
  input  wire logic        clk,
  input  wire logic        rst_n,
  // from dm_top
  input  wire logic        sb_req,
  input  wire logic        sb_we,
  input  wire logic [31:0] sb_addr,
  input  wire logic [1:0]  sb_size,
  input  wire logic [31:0] sb_wdata,
  output logic             sb_ack,
  output logic [31:0]      sb_rdata,
  output logic [2:0]       sb_err,
  // instruction RAM debug port
  output logic                      imem_en,
  output logic                      imem_we,
  output logic [3:0]                imem_be,
  output logic [RAM_ADDR_WIDTH-1:0] imem_addr,
  output logic [31:0]               imem_wdata,
  input  wire logic [31:0]          imem_rdata,
  // data RAM: AXI4 master (ID 0, one beat)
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
  // MMIO: AXI4-Lite master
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
  localparam logic [31:0] RAM_BYTES = 32'(4) << RAM_ADDR_WIDTH;

  typedef enum logic [2:0] {IDLE, IM_RD, AXI_W, AXI_R, AXIL_W, AXIL_R, DONE} st_t;
  st_t st;

  // ------------------------------------------------------------------ decode and lanes
  wire logic in_imem = sb_addr >= IMEM_BASE && sb_addr - IMEM_BASE < RAM_BYTES;
  wire logic in_dmem = sb_addr >= DMEM_BASE && sb_addr - DMEM_BASE < RAM_BYTES;
  wire logic in_mmio = sb_addr >= MMIO_BASE;
  wire logic [4:0] sh = {sb_addr[1:0], 3'b000};
  wire logic [3:0] be = sb_size == 2'd0 ? 4'b0001 << sb_addr[1:0] :
                        sb_size == 2'd1 ? 4'b0011 << sb_addr[1:0] : 4'b1111;
  wire logic [31:0] wlanes = sb_size == 2'd0 ? {4{sb_wdata[7:0]}} :
                             sb_size == 2'd1 ? {2{sb_wdata[15:0]}} : sb_wdata;
  function automatic logic [31:0] extract(input logic [31:0] w, input logic [4:0] s, input logic [1:0] z);
    logic [31:0] v;
    v = w >> s;
    extract = z == 2'd0 ? {24'b0, v[7:0]} : z == 2'd1 ? {16'b0, v[15:0]} : v;
  endfunction
  function automatic logic [2:0] resp_code(input logic [1:0] r);
    resp_code = r == 2'b10 ? 3'd7 : r == 2'b11 ? 3'd2 : 3'd0;
  endfunction

  logic aw_done, w_done;
  logic [31:0] rdata_q;
  logic [2:0]  err_q;

  assign sb_ack   = st == DONE;
  assign sb_rdata = rdata_q;
  assign sb_err   = err_q;

  assign imem_addr  = RAM_ADDR_WIDTH'((sb_addr - IMEM_BASE) >> 2);
  assign imem_wdata = wlanes;
  assign imem_be    = be;
  assign imem_en    = st == IDLE && sb_req && in_imem;
  assign imem_we    = sb_we;

  assign m_axi_awaddr  = {sb_addr[31:2], 2'b00};
  assign m_axi_araddr  = {sb_addr[31:2], 2'b00};
  assign m_axi_wdata   = wlanes;
  assign m_axi_wstrb   = be;
  assign m_axi_awvalid = st == AXI_W && !aw_done;
  assign m_axi_wvalid  = st == AXI_W && !w_done;
  assign m_axi_bready  = st == AXI_W;
  assign m_axi_arvalid = st == AXI_R && !aw_done;
  assign m_axi_rready  = st == AXI_R;

  assign m_axil_awaddr  = sb_addr;
  assign m_axil_araddr  = sb_addr;
  assign m_axil_wdata   = sb_wdata;
  assign m_axil_wstrb   = 4'hF;
  assign m_axil_awvalid = st == AXIL_W && !aw_done;
  assign m_axil_wvalid  = st == AXIL_W && !w_done;
  assign m_axil_bready  = st == AXIL_W;
  assign m_axil_arvalid = st == AXIL_R && !aw_done;
  assign m_axil_rready  = st == AXIL_R;

  always_ff @(posedge clk or negedge rst_n)
    if (!rst_n) begin
      st <= IDLE; aw_done <= 1'b0; w_done <= 1'b0; rdata_q <= 32'b0; err_q <= 3'd0;
    end else unique case (st)
      IDLE: if (sb_req) begin
        aw_done <= 1'b0; w_done <= 1'b0; err_q <= 3'd0; rdata_q <= 32'b0;
        if (in_imem)                          st <= sb_we ? DONE : IM_RD;
        else if (in_dmem)                     st <= sb_we ? AXI_W : AXI_R;
        else if (in_mmio && sb_size == 2'd2)  st <= sb_we ? AXIL_W : AXIL_R;
        else begin
          err_q <= in_mmio ? 3'd7 : 3'd2;
          st    <= DONE;
        end
      end
      IM_RD: begin
        rdata_q <= extract(imem_rdata, sh, sb_size);
        st      <= DONE;
      end
      AXI_W: begin
        if (m_axi_awvalid && m_axi_awready) aw_done <= 1'b1;
        if (m_axi_wvalid && m_axi_wready)   w_done  <= 1'b1;
        if (m_axi_bvalid) begin err_q <= resp_code(m_axi_bresp); st <= DONE; end
      end
      AXI_R: begin
        if (m_axi_arvalid && m_axi_arready) aw_done <= 1'b1;
        if (m_axi_rvalid) begin
          err_q   <= resp_code(m_axi_rresp);
          rdata_q <= extract(m_axi_rdata, sh, sb_size);
          st      <= DONE;
        end
      end
      AXIL_W: begin
        if (m_axil_awvalid && m_axil_awready) aw_done <= 1'b1;
        if (m_axil_wvalid && m_axil_wready)   w_done  <= 1'b1;
        if (m_axil_bvalid) begin err_q <= resp_code(m_axil_bresp); st <= DONE; end
      end
      AXIL_R: begin
        if (m_axil_arvalid && m_axil_arready) aw_done <= 1'b1;
        if (m_axil_rvalid) begin
          err_q   <= resp_code(m_axil_rresp);
          rdata_q <= m_axil_rdata;
          st      <= DONE;
        end
      end
      DONE: st <= IDLE;
      default: st <= IDLE;
    endcase
endmodule

`default_nettype wire
