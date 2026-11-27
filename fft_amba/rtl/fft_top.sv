// fft_top.sv -- streaming FFT accelerator with AMBA interfaces (one clock).
//
//   s_axis --> [skid] --> framer --> fft_core (SDF) --> reorder buffer
//          --> output scaler --> [skid] --> m_axis
//   s_axil <-> axi_lite_slave <-> fft_control (registers, docs/interface.md)
//
// Port contract (frozen in docs/interface.md, consumed by Project 3):
//   clk, rst_n (synchronous, active low; deassert synchronously -- e.g. from
//   a reset synchroniser), s_axis_*, m_axis_*, s_axil_*.
//   Beats are {imag, real}; a frame is N = 2^LOG2_N samples ending with
//   TLAST; output frames are N beats with TLAST on the last.
//
// Flow control.  The core advances one slot per cycle (adv, a flop) unless
// the 4-entry FIFO behind it is close to full because the output side is
// blocked.  adv never depends on s_axis_tvalid, and empty slots are
// bubbles, so a lone frame drains completely with idle input
// ("single-frame drain").
// Backpressure on m_axis propagates back through the skid buffer, scaler,
// reorder buffer and core to s_axis_tready; no sample is lost or repeated.
//
// Per-frame settings.  SCALE.OUT_SHIFT and CONFIG.TLAST_IGNORE are sampled
// with every beat at its s_axis handshake and travel with it through the
// input register slice, so a frame uses exactly the values in effect when
// its FIRST beat was handshaken on s_axis.  The framer pushes the frame's
// OUT_SHIFT into a small FIFO; the scaler pops it at the frame's last
// sample.

`default_nettype none

module fft_top #(
  parameter  int LOG2_N           = 8,
  parameter  int W_IN             = 16,
  parameter  int W_INT            = 22,   // chosen by scripts/precision_sweep.py
  parameter  int TW_W             = 16,
  parameter  int OUT_W            = 16,
  parameter  int ROUND_MODE       = 2,
  parameter  int SCHEDULE         = 0,     // 0: grow first, 1: scale all stages
  parameter  int NATURAL_ORDER    = 1,     // 1: reorder to natural order
  parameter  int AXIL_ADDR_W      = 8,
  parameter  int FRAME_FIFO_DEPTH = 8,
  parameter  int OUT_SHIFT_RESET  = W_INT - OUT_W,
  // >= 0: hard-wire the output shift (characterisation only -- measures the
  // cost of the run-time multiplexer); -1: run-time SCALE.OUT_SHIFT (default)
  parameter  int FIXED_SHIFT      = -1
) (
  input  wire logic                    clk,
  input  wire logic                    rst_n,
  // AXI4-Stream sample input
  input  wire logic                    s_axis_tvalid,
  output logic                         s_axis_tready,
  input  wire logic [2*W_IN-1:0]       s_axis_tdata,
  input  wire logic                    s_axis_tlast,
  // AXI4-Stream result output
  output logic                         m_axis_tvalid,
  input  wire logic                    m_axis_tready,
  output logic [2*OUT_W-1:0]           m_axis_tdata,
  output logic                         m_axis_tlast,
  // AXI4-Lite control
  input  wire logic [AXIL_ADDR_W-1:0]  s_axil_awaddr,
  input  wire logic [2:0]              s_axil_awprot,
  input  wire logic                    s_axil_awvalid,
  output logic                         s_axil_awready,
  input  wire logic [31:0]             s_axil_wdata,
  input  wire logic [3:0]              s_axil_wstrb,
  input  wire logic                    s_axil_wvalid,
  output logic                         s_axil_wready,
  output logic [1:0]                   s_axil_bresp,
  output logic                         s_axil_bvalid,
  input  wire logic                    s_axil_bready,
  input  wire logic [AXIL_ADDR_W-1:0]  s_axil_araddr,
  input  wire logic [2:0]              s_axil_arprot,
  input  wire logic                    s_axil_arvalid,
  output logic                         s_axil_arready,
  output logic [31:0]                  s_axil_rdata,
  output logic [1:0]                   s_axil_rresp,
  output logic                         s_axil_rvalid,
  input  wire logic                    s_axil_rready
);
  localparam int N     = 1 << LOG2_N;
  localparam int S_MAX = W_INT - OUT_W;
  localparam int S_W   = (S_MAX > 0) ? $clog2(S_MAX + 1) : 1;
  localparam int PK_W  = $clog2(W_INT);
  localparam int SC_W  = $clog2(2 * 4096 + 1);
  localparam int FF_AW = $clog2(FRAME_FIFO_DEPTH);

  if (OUT_W > W_INT) begin : g_bad_out
    $error("fft_top: OUT_W=%0d > W_INT=%0d", OUT_W, W_INT);
  end
  if (S_MAX > 15) begin : g_bad_smax
    $error("fft_top: S_MAX=%0d does not fit the 4-bit OUT_SHIFT field", S_MAX);
  end

  // -------------------------------------------------------------------------
  // Control registers
  // -------------------------------------------------------------------------
  logic                    wr_req, wr_ack, wr_err, rd_req, rd_ack, rd_err;
  logic [AXIL_ADDR_W-1:0]  wr_addr, rd_addr;
  logic [31:0]             wr_data, rd_data;
  logic [3:0]              wr_strb;
  logic                    cfg_enable, cfg_tlast_ignore, clr;
  logic [S_W-1:0]          cfg_out_shift;

  axi_lite_slave #(.ADDR_W(AXIL_ADDR_W), .DATA_W(32)) u_axil (
    .clk            (clk),
    .rst_n          (rst_n),
    .s_axil_awaddr  (s_axil_awaddr),
    .s_axil_awprot  (s_axil_awprot),
    .s_axil_awvalid (s_axil_awvalid),
    .s_axil_awready (s_axil_awready),
    .s_axil_wdata   (s_axil_wdata),
    .s_axil_wstrb   (s_axil_wstrb),
    .s_axil_wvalid  (s_axil_wvalid),
    .s_axil_wready  (s_axil_wready),
    .s_axil_bresp   (s_axil_bresp),
    .s_axil_bvalid  (s_axil_bvalid),
    .s_axil_bready  (s_axil_bready),
    .s_axil_araddr  (s_axil_araddr),
    .s_axil_arprot  (s_axil_arprot),
    .s_axil_arvalid (s_axil_arvalid),
    .s_axil_arready (s_axil_arready),
    .s_axil_rdata   (s_axil_rdata),
    .s_axil_rresp   (s_axil_rresp),
    .s_axil_rvalid  (s_axil_rvalid),
    .s_axil_rready  (s_axil_rready),
    .wr_req         (wr_req),
    .wr_addr        (wr_addr),
    .wr_data        (wr_data),
    .wr_strb        (wr_strb),
    .wr_ack         (wr_ack),
    .wr_err         (wr_err),
    .rd_req         (rd_req),
    .rd_addr        (rd_addr),
    .rd_ack         (rd_ack),
    .rd_data        (rd_data),
    .rd_err         (rd_err)
  );

  logic               ev_frame_done, ev_err_early, ev_err_missing, ev_sat, ev_stats;
  logic [SC_W-1:0]    stat_sat_count;
  logic [PK_W-1:0]    stat_peak_exp;
  logic               st_busy, st_in_frame;

  fft_control #(
    .ADDR_W          (AXIL_ADDR_W),
    .LOG2_N          (LOG2_N),
    .W_IN            (W_IN),
    .W_INT           (W_INT),
    .TW_W            (TW_W),
    .OUT_W           (OUT_W),
    .ROUND_MODE      (ROUND_MODE),
    .SCHEDULE        (SCHEDULE),
    .NATURAL_ORDER   (NATURAL_ORDER),
    .OUT_SHIFT_RESET (OUT_SHIFT_RESET)
  ) u_ctrl (
    .clk              (clk),
    .rst_n            (rst_n),
    .wr_req           (wr_req),
    .wr_addr          (wr_addr),
    .wr_data          (wr_data),
    .wr_strb          (wr_strb),
    .wr_ack           (wr_ack),
    .wr_err           (wr_err),
    .rd_req           (rd_req),
    .rd_addr          (rd_addr),
    .rd_ack           (rd_ack),
    .rd_data          (rd_data),
    .rd_err           (rd_err),
    .cfg_enable       (cfg_enable),
    .cfg_tlast_ignore (cfg_tlast_ignore),
    .cfg_out_shift    (cfg_out_shift),
    .soft_reset       (clr),
    .ev_frame_done    (ev_frame_done),
    .ev_err_early     (ev_err_early),
    .ev_err_missing   (ev_err_missing),
    .ev_sat           (ev_sat),
    .ev_stats         (ev_stats),
    .stat_sat_count   (stat_sat_count),
    .stat_peak_exp    (stat_peak_exp),
    .st_busy          (st_busy),
    .st_in_frame      (st_in_frame)
  );

  // -------------------------------------------------------------------------
  // Input register slice and framer
  // -------------------------------------------------------------------------
  logic                    in_valid, in_ready, in_last, in_ign;
  logic [2*W_IN-1:0]       in_data;
  logic [S_W-1:0]          in_shift;

  axis_register #(.W(2 * W_IN + 2 + S_W), .KEEP_PRESENTED(1'b0)) u_in_reg (
    .clk     (clk),
    .rst_n   (rst_n),
    .clr     (clr),
    .s_valid (s_axis_tvalid),
    .s_ready (s_axis_tready),
    .s_data  ({cfg_tlast_ignore, cfg_out_shift, s_axis_tlast, s_axis_tdata}),
    .m_valid (in_valid),
    .m_ready (in_ready),
    .m_data  ({in_ign, in_shift, in_last, in_data})
  );

  logic                    adv;
  logic                    tok_valid, sof_push, cfg_full, cfg_empty;
  logic signed [W_IN-1:0]  tok_re, tok_im;
  logic [S_W-1:0]          frame_shift;
  logic [FF_AW:0]          cfg_count;
  logic                    cfg_pop;

  fft_framer #(.LOG2_N(LOG2_N), .W_IN(W_IN)) u_framer (
    .clk          (clk),
    .rst_n        (rst_n),
    .clr          (clr),
    .in_valid     (in_valid),
    .in_ready     (in_ready),
    .in_data      (in_data),
    .in_last      (in_last),
    .adv          (adv),
    .enable       (cfg_enable),
    .tlast_ignore (in_ign),
    .cfg_full     (cfg_full),
    .tok_valid    (tok_valid),
    .tok_re       (tok_re),
    .tok_im       (tok_im),
    .sof_push     (sof_push),
    .err_early    (ev_err_early),
    .err_missing  (ev_err_missing),
    .in_frame     (st_in_frame)
  );

  sync_fifo #(.DEPTH(FRAME_FIFO_DEPTH), .W(S_W)) u_frame_cfg (
    .clk     (clk),
    .rst_n   (rst_n),
    .clr     (clr),
    .push    (sof_push),
    .wr_data (in_shift),
    .pop     (cfg_pop),
    .rd_data (frame_shift),
    .full    (cfg_full),
    .empty   (cfg_empty),
    .count   (cfg_count)
  );

  // -------------------------------------------------------------------------
  // FFT core
  // -------------------------------------------------------------------------
  logic                    core_valid;
  logic signed [W_INT-1:0] core_re, core_im;

  fft_core #(
    .FFT_LOG2   (LOG2_N),
    .W_IN       (W_IN),
    .W_INT      (W_INT),
    .TW_W       (TW_W),
    .ROUND_MODE (ROUND_MODE),
    .SCHEDULE   (SCHEDULE)
  ) u_core (
    .clk       (clk),
    .rst_n     (rst_n),
    .clr       (clr),
    .adv       (adv),
    .in_valid  (tok_valid),
    .in_re     (tok_re),
    .in_im     (tok_im),
    .out_valid (core_valid),
    .out_re    (core_re),
    .out_im    (core_im)
  );

  // -------------------------------------------------------------------------
  // Core output decoupling and output ordering
  // -------------------------------------------------------------------------
  // The slot enable adv fans out to every stage register, memory write
  // enable and prefetch address (thousands of loads), so it is a flop.  A
  // 4-entry FIFO behind the core absorbs the one-cycle lag: adv is granted
  // for the next cycle only while the FIFO will have at least two free
  // entries, so the token leaving the core in any advancing cycle always
  // fits.  With an unblocked consumer the FIFO drains one entry per cycle
  // and adv stays high (full throughput).
  localparam int CF_DEPTH = 4;
  logic                    cf_push, cf_pop, cf_full, cf_empty, adv_q;
  logic [2*W_INT-1:0]      cf_data;
  logic [2:0]              cf_count, cf_count_n;

  assign cf_push = adv && core_valid;
  sync_fifo #(.DEPTH(CF_DEPTH), .W(2 * W_INT)) u_core_fifo (
    .clk     (clk),
    .rst_n   (rst_n),
    .clr     (clr),
    .push    (cf_push),
    .wr_data ({core_im, core_re}),
    .pop     (cf_pop),
    .rd_data (cf_data),
    .full    (cf_full),
    .empty   (cf_empty),
    .count   (cf_count)
  );
  assign cf_count_n = cf_count + 3'(cf_push) - 3'(cf_pop);

  (* max_fanout = 64 *)
  logic adv_r;
  always_ff @(posedge clk) begin
    if (!rst_n || clr) adv_r <= 1'b0;
    else               adv_r <= (cf_count_n <= 3'(CF_DEPTH - 2));
  end
  assign adv_q = adv_r;
  assign adv   = adv_q;

  logic                    ord_valid, ord_last;
  logic signed [W_INT-1:0] ord_re, ord_im;
  logic                    sc_in_ready;

  if (NATURAL_ORDER != 0) begin : g_reorder
    logic               rb_in_ready;
    logic [2*W_INT-1:0] rb_out;
    assign cf_pop = !cf_empty && rb_in_ready;
    reorder_buffer #(.LOG2_N(LOG2_N), .W(2 * W_INT)) u_reorder (
      .clk       (clk),
      .rst_n     (rst_n),
      .clr       (clr),
      .in_valid  (!cf_empty),
      .in_ready  (rb_in_ready),
      .in_data   (cf_data),
      .out_valid (ord_valid),
      .out_ready (sc_in_ready),
      .out_data  (rb_out),
      .out_last  (ord_last)
    );
    assign ord_re = rb_out[W_INT-1:0];
    assign ord_im = rb_out[2*W_INT-1:W_INT];
  end else begin : g_bitrev
    // Bit-reversed output: slots go straight to the scaler.
    logic [LOG2_N-1:0] out_cnt;
    assign cf_pop    = !cf_empty && sc_in_ready;
    assign ord_valid = !cf_empty;
    assign ord_re    = cf_data[W_INT-1:0];
    assign ord_im    = cf_data[2*W_INT-1:W_INT];
    assign ord_last  = (out_cnt == LOG2_N'(N - 1));
    always_ff @(posedge clk) begin
      if (!rst_n || clr) out_cnt <= '0;
      else if (cf_pop)   out_cnt <= out_cnt + 1'b1;
    end
  end

  // -------------------------------------------------------------------------
  // Output scaler and output register slice
  // -------------------------------------------------------------------------
  logic                    sc_valid, sc_ready, sc_last;
  logic signed [OUT_W-1:0] sc_re, sc_im;

  // Register slice: decouples the reorder RAM read (or the core output)
  // from the scaler's shift/round logic and makes the ready seen by the
  // ordering stage a flop.
  logic                    sl_valid, sl_ready, sl_last;
  logic signed [W_INT-1:0] sl_re, sl_im;
  axis_register #(.W(2 * W_INT + 1), .KEEP_PRESENTED(1'b0)) u_ord_reg (
    .clk     (clk),
    .rst_n   (rst_n),
    .clr     (clr),
    .s_valid (ord_valid),
    .s_ready (sc_in_ready),
    .s_data  ({ord_last, ord_im, ord_re}),
    .m_valid (sl_valid),
    .m_ready (sl_ready),
    .m_data  ({sl_last, sl_im, sl_re})
  );

  output_scaler #(.W_INT(W_INT), .OUT_W(OUT_W), .ROUND_MODE(ROUND_MODE)) u_scaler (
    .clk            (clk),
    .rst_n          (rst_n),
    .clr            (clr),
    .in_valid       (sl_valid),
    .in_ready       (sl_ready),
    .in_re          (sl_re),
    .in_im          (sl_im),
    .in_last        (sl_last),
    .shift          ((FIXED_SHIFT >= 0) ? S_W'(FIXED_SHIFT) : frame_shift),
    .out_valid      (sc_valid),
    .out_ready      (sc_ready),
    .out_re         (sc_re),
    .out_im         (sc_im),
    .out_last       (sc_last),
    .stat_valid     (ev_stats),
    .stat_sat_count (stat_sat_count),
    .stat_peak_exp  (stat_peak_exp),
    .sat_any        (ev_sat)
  );

  assign cfg_pop = sl_valid && sl_ready && sl_last;   // scaler takes a frame's last sample

  logic out_last_bit;
  axis_register #(.W(2 * OUT_W + 1), .KEEP_PRESENTED(1'b1)) u_out_reg (
    .clk     (clk),
    .rst_n   (rst_n),
    .clr     (clr),
    .s_valid (sc_valid),
    .s_ready (sc_ready),
    .s_data  ({sc_last, sc_im, sc_re}),
    .m_valid (m_axis_tvalid),
    .m_ready (m_axis_tready),
    .m_data  ({out_last_bit, m_axis_tdata})
  );
  // TLAST is driven only together with TVALID (Project 1 AXIS checker rule)
  assign m_axis_tlast = m_axis_tvalid && out_last_bit;

  // -------------------------------------------------------------------------
  // Status
  // -------------------------------------------------------------------------
  assign ev_frame_done = m_axis_tvalid && m_axis_tready && m_axis_tlast;

  // Frames started at the input and not yet delivered on m_axis
  logic [FF_AW+1:0] frames_open;
  always_ff @(posedge clk) begin
    if (!rst_n || clr) begin
      frames_open <= '0;
    end else begin
      case ({sof_push, ev_frame_done && (frames_open != '0)})
        2'b10:   frames_open <= frames_open + 1'b1;
        2'b01:   frames_open <= frames_open - 1'b1;
        default: ;
      endcase
    end
  end
  assign st_busy = (frames_open != '0);

  /* verilator lint_off UNUSEDSIGNAL */
  logic unused_top;
  assign unused_top = ^{cfg_empty, cfg_count, cf_full};
  /* verilator lint_on UNUSEDSIGNAL */
endmodule : fft_top

`default_nettype wire
