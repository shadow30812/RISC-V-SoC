// kf_top.sv -- kf_accel Phase 5: the engine behind AXI4-Lite and AXI4-Stream (docs/architecture.md section 6).
//
//   s_axil  16 KB register window through Project 2's axi_lite_slave (fft_amba/rtl/axi_lite_slave.sv).
//           0x000-0x024 are held here (CONTROL ... DIV_CAUSE); DESC, EXP, UCODE and MAT go to kf_core's
//           host port. Any other offset answers SLVERR. Byte strobes are ignored (32-bit registers only).
//   s_axis  u then z words (sign-extended W-bit mantissas), TLAST on the step's last word
//   m_axis  the estimate x, converted to OUT_EXP, TLAST on the last element
//   irq     DONE & IRQ_EN, a level (source 4 of axil_intc in the SoC, Phase 8)
//
// CONTROL  0 STEP (write 1: start one step; reads 0)   2 IRQ_EN   3 BATCH
// STATUS   0 BUSY (RO)  1 DONE  2 SAT (= SAT_COUNT != 0)  3 DIVERGED  4 BAD_PROGRAM  5 BAD_INPUT
//          write 1 to clear; writing 1 to SAT clears SAT_COUNT, writing 1 to DIVERGED also clears DIV_CAUSE
// BATCH    while set, a step starts whenever the engine is idle and s_axis has a word (the step's
//          IN operations then wait for the rest). It is suspended while BAD_PROGRAM is set, so a bad
//          program is rejected once, not on every cycle.
`default_nettype none

module kf_top #(
  parameter int W      = 18,
  parameter int LANES  = 4,
  parameter int DEPTH  = 256
) (
  input  wire logic        clk,
  input  wire logic        rst_n,
  input  wire logic [13:0] s_axil_awaddr,
  input  wire logic [2:0]  s_axil_awprot,
  input  wire logic        s_axil_awvalid,
  output logic             s_axil_awready,
  input  wire logic [31:0] s_axil_wdata,
  input  wire logic [3:0]  s_axil_wstrb,
  input  wire logic        s_axil_wvalid,
  output logic             s_axil_wready,
  output logic [1:0]       s_axil_bresp,
  output logic             s_axil_bvalid,
  input  wire logic        s_axil_bready,
  input  wire logic [13:0] s_axil_araddr,
  input  wire logic [2:0]  s_axil_arprot,
  input  wire logic        s_axil_arvalid,
  output logic             s_axil_arready,
  output logic [31:0]      s_axil_rdata,
  output logic [1:0]       s_axil_rresp,
  output logic             s_axil_rvalid,
  input  wire logic        s_axil_rready,
  input  wire logic [31:0] s_axis_tdata,
  input  wire logic        s_axis_tvalid,
  input  wire logic        s_axis_tlast,
  output logic             s_axis_tready,
  output logic [31:0]      m_axis_tdata,
  output logic             m_axis_tvalid,
  output logic             m_axis_tlast,
  input  wire logic        m_axis_tready,
  output logic             irq
);
  localparam logic [31:0] VERSION = 32'h0001_0000;
  // CONFIG: 7:0 W, 15:8 LANES, 16 scaling (1 = BFP), 23:17 microcode words / 8 (64 -> 8), 31:24 log2(bank depth)
  localparam logic [31:0] CONFIG = {8'($clog2(DEPTH)), 7'd8, 1'b1, 8'(LANES), 8'(W)};

  // ---------------------------------------------------------------- AXI4-Lite front end
  logic        wr_req, wr_ack, wr_err, rd_req, rd_ack, rd_err;
  logic [13:0] wr_addr, rd_addr;
  logic [31:0] wr_data, rd_data;
  logic [3:0]  wr_strb;
  axi_lite_slave #(.ADDR_W(14), .DATA_W(32)) u_axil (
    .clk, .rst_n,
    .s_axil_awaddr, .s_axil_awprot, .s_axil_awvalid, .s_axil_awready, .s_axil_wdata, .s_axil_wstrb,
    .s_axil_wvalid, .s_axil_wready, .s_axil_bresp, .s_axil_bvalid, .s_axil_bready, .s_axil_araddr,
    .s_axil_arprot, .s_axil_arvalid, .s_axil_arready, .s_axil_rdata, .s_axil_rresp, .s_axil_rvalid,
    .s_axil_rready,
    .wr_req, .wr_addr, .wr_data, .wr_strb, .wr_ack, .wr_err, .rd_req, .rd_addr, .rd_ack, .rd_data, .rd_err);

  // ---------------------------------------------------------------- the core
  logic        start, busy, done, sat_clear, diverged, bad_program, bad_input;
  logic [2:0]  flags_clear;
  logic signed [7:0] out_exp;
  logic [31:0] step_count, sat_count, cycles_last, div_cause;
  logic        h_req, h_we, h_ack, h_err;
  logic [11:0] h_addr;
  logic [31:0] h_wdata, h_rdata;
  kf_core #(.W(W), .LANES(LANES), .DEPTH(DEPTH)) u_core (
    .clk, .rst_n, .start, .busy, .done, .out_exp, .step_count, .sat_count, .sat_clear, .cycles_last,
    .diverged, .div_cause, .bad_program, .bad_input, .flags_clear,
    .h_req, .h_we, .h_addr, .h_wdata, .h_ack, .h_err, .h_rdata,
    .s_tdata(s_axis_tdata), .s_tvalid(s_axis_tvalid), .s_tlast(s_axis_tlast), .s_tready(s_axis_tready),
    .m_tdata(m_axis_tdata), .m_tvalid(m_axis_tvalid), .m_tlast(m_axis_tlast), .m_tready(m_axis_tready));

  // ---------------------------------------------------------------- local registers
  logic irq_en, batch, done_flag;
  logic step_wr;                 // CONTROL.STEP written this cycle
  assign irq = done_flag && irq_en;

  function automatic logic is_local(input logic [13:6] a);
    return a == '0;              // 0x000-0x03F
  endfunction

  // ---------------------------------------------------------------- request arbitration
  // One host port, two requesters: a held write or a held read. Local registers answer at once;
  // a core access is sent once and waits for h_ack. Writes go first when both are pending.
  typedef enum logic [1:0] {A_IDLE, A_CORE_WR, A_CORE_RD} arb_t;
  arb_t arb;
  logic lw, lr;                  // the local access answered in this cycle
  assign lw = (arb == A_IDLE) && wr_req && is_local(wr_addr[13:6]);
  assign lr = (arb == A_IDLE) && !wr_req && rd_req && is_local(rd_addr[13:6]);

  logic [31:0] local_rdata;
  logic        local_rerr, local_werr;
  always_comb begin
    local_rerr = 1'b0;
    local_werr = 1'b0;
    case (rd_addr[5:2])
      4'h0: local_rdata = {28'b0, batch, irq_en, 2'b00};
      4'h1: local_rdata = {26'b0, bad_input, bad_program, diverged, sat_count != 0, done_flag, busy};
      4'h2: local_rdata = CONFIG;
      4'h3: local_rdata = VERSION;
      4'h4: local_rdata = step_count;
      4'h5: local_rdata = sat_count;
      4'h6: local_rdata = cycles_last;
      4'h7: local_rdata = {{24{out_exp[7]}}, out_exp};
      4'h8: local_rdata = div_cause;
      default: begin local_rdata = '0; local_rerr = 1'b1; end
    endcase
    if (wr_addr[5:2] > 4'h8 || wr_addr[5:2] == 4'h2 || wr_addr[5:2] == 4'h3 || wr_addr[5:2] == 4'h4
        || wr_addr[5:2] == 4'h6 || wr_addr[5:2] == 4'h8)
      local_werr = 1'b1;          // read-only or unknown: SLVERR, nothing changes
  end

  always_comb begin
    wr_ack = 1'b0; wr_err = 1'b0; rd_ack = 1'b0; rd_err = 1'b0; rd_data = '0;
    if (lw) begin wr_ack = 1'b1; wr_err = local_werr; end
    if (lr) begin rd_ack = 1'b1; rd_err = local_rerr; rd_data = local_rdata; end
    if (arb == A_CORE_WR && h_ack) begin wr_ack = 1'b1; wr_err = h_err; end
    if (arb == A_CORE_RD && h_ack) begin rd_ack = 1'b1; rd_err = h_err; rd_data = h_rdata; end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      arb <= A_IDLE; h_req <= 1'b0; h_we <= 1'b0; h_addr <= '0; h_wdata <= '0;
      irq_en <= 1'b0; batch <= 1'b0; done_flag <= 1'b0; out_exp <= '0;
      sat_clear <= 1'b0; flags_clear <= '0; step_wr <= 1'b0;
    end else begin
      h_req <= 1'b0;
      sat_clear <= 1'b0;
      flags_clear <= '0;
      step_wr <= 1'b0;
      if (done) done_flag <= 1'b1;
      case (arb)
        A_IDLE: begin
          if (wr_req && !is_local(wr_addr[13:6])) begin
            arb <= A_CORE_WR; h_req <= 1'b1; h_we <= 1'b1; h_addr <= wr_addr[13:2]; h_wdata <= wr_data;
          end else if (!wr_req && rd_req && !is_local(rd_addr[13:6])) begin
            arb <= A_CORE_RD; h_req <= 1'b1; h_we <= 1'b0; h_addr <= rd_addr[13:2];
          end
        end
        A_CORE_WR, A_CORE_RD: if (h_ack) arb <= A_IDLE;
        default: arb <= A_IDLE;
      endcase
      if (lw && !local_werr) begin
        case (wr_addr[5:2])
          4'h0: begin irq_en <= wr_data[2]; batch <= wr_data[3]; step_wr <= wr_data[0]; end
          4'h1: begin
            if (wr_data[1]) done_flag <= 1'b0;
            if (wr_data[2]) sat_clear <= 1'b1;
            flags_clear <= {wr_data[5], wr_data[4], wr_data[3]};
          end
          4'h5: sat_clear <= 1'b1;
          4'h7: out_exp <= wr_data[7:0];
          default: ;
        endcase
      end
    end
  end

  // a step starts on CONTROL.STEP, or in BATCH when idle with an input word waiting
  assign start = !busy && (step_wr || (batch && !bad_program && s_axis_tvalid && !done));

  /* verilator lint_off UNUSEDSIGNAL */
  logic unused;
  assign unused = ^{wr_strb, wr_addr[1:0], rd_addr[1:0]};
  /* verilator lint_on UNUSEDSIGNAL */
endmodule

`default_nettype wire
