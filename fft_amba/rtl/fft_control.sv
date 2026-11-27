// fft_control.sv -- FFT control/status register bank (behind axi_lite_slave).
//
// Offset  Name         Access  Fields
// 0x00    CONTROL      RW      [0] ENABLE (reset 1): accept input samples
//                              [1] SOFT_RESET (write 1: one-cycle datapath
//                                  clear; reads 0)
//                              [2] CLEAR_COUNT (write 1: FRAME_COUNT := 0;
//                                  reads 0)
// 0x04    STATUS       RO/W1C  [0] BUSY (RO): a frame is in flight
//                              [1] DONE (W1C): a frame left m_axis
//                              [2] ERROR (RO): [4] | [5]
//                              [3] SAT (W1C): an output component saturated
//                              [4] ERR_EARLY_TLAST (W1C)
//                              [5] ERR_MISSING_TLAST (W1C)
//                              [8] IN_FRAME (RO): input frame partially received
// 0x08    CONFIG       RW/RO   [0] TLAST_IGNORE (RW, reset 0)
//                              [7:4] LOG2_N  [8] NATURAL_ORDER
//                              [10:9] ROUND_MODE  [15:11] W_IN
//                              [20:16] W_INT  [25:21] TW_WIDTH
//                              [29:26] S_MAX  [30] SCHEDULE   (all RO)
// 0x0C    SCALE        RW      [3:0] OUT_SHIFT (clamped to S_MAX on write;
//                                    latched at each frame's first sample)
// 0x10    VERSION      RO      {8'h46 'F', major, minor, patch}
// 0x14    FRAME_COUNT  RO      frames delivered on m_axis (wraps)
// 0x18    SAT_COUNT    RO      saturated components in the last frame
// 0x1C    PEAK_EXP     RO      [4:0] peak magnitude-bit position of the last
//                              frame (before shifting); [31] VALID
//
// Sticky bits stay set until written 1 (a set event in the same cycle as
// the clear wins), because a CPU in another clock domain may read them
// late.  Unmapped offsets answer SLVERR.  Writes to RO registers are
// ignored (OKAY).  WSTRB byte enables apply to every writable field.

`default_nettype none

module fft_control #(
  parameter int ADDR_W          = 8,
  parameter int LOG2_N          = 8,
  parameter int W_IN            = 16,
  parameter int W_INT           = 22,
  parameter int TW_W            = 16,
  parameter int OUT_W           = 16,
  parameter int ROUND_MODE      = 2,
  parameter int SCHEDULE        = 0,
  parameter int NATURAL_ORDER   = 1,
  parameter int OUT_SHIFT_RESET = W_INT - OUT_W,
  parameter logic [7:0] VER_MAJOR = 8'd1,
  parameter logic [7:0] VER_MINOR = 8'd0,
  parameter logic [7:0] VER_PATCH = 8'd0,
  localparam int S_MAX          = W_INT - OUT_W,
  localparam int S_W            = (S_MAX > 0) ? $clog2(S_MAX + 1) : 1,
  localparam int PK_W           = $clog2(W_INT),
  localparam int SC_W           = $clog2(2 * 4096 + 1)
) (
  input  wire logic               clk,
  input  wire logic               rst_n,
  // register-bank interface (from axi_lite_slave)
  input  wire logic               wr_req,
  input  wire logic [ADDR_W-1:0]  wr_addr,
  input  wire logic [31:0]        wr_data,
  input  wire logic [3:0]         wr_strb,
  output logic                    wr_ack,
  output logic                    wr_err,
  input  wire logic               rd_req,
  input  wire logic [ADDR_W-1:0]  rd_addr,
  output logic                    rd_ack,
  output logic [31:0]             rd_data,
  output logic                    rd_err,
  // configuration outputs
  output logic                    cfg_enable,
  output logic                    cfg_tlast_ignore,
  output logic [S_W-1:0]          cfg_out_shift,
  output logic                    soft_reset,      // 1-cycle pulse
  // events / status inputs
  input  wire logic               ev_frame_done,   // last beat left m_axis
  input  wire logic               ev_err_early,
  input  wire logic               ev_err_missing,
  input  wire logic               ev_sat,
  input  wire logic               ev_stats,        // stats of a frame valid
  input  wire logic [SC_W-1:0]    stat_sat_count,
  input  wire logic [PK_W-1:0]    stat_peak_exp,
  input  wire logic               st_busy,
  input  wire logic               st_in_frame
);
  localparam logic [7:0] A_CONTROL = 8'h00, A_STATUS = 8'h04, A_CONFIG  = 8'h08,
                         A_SCALE   = 8'h0C, A_VERSION = 8'h10, A_FCOUNT = 8'h14,
                         A_SATCNT  = 8'h18, A_PEAK    = 8'h1C;

  if (ADDR_W < 5) begin : g_bad
    $error("fft_control: ADDR_W must be >= 5");
  end

  // Offsets above 0xFF are unmapped; the byte offset within a word is ignored
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic is_reg(input logic [ADDR_W-1:0] a, input logic [7:0] off);
    return ({a[ADDR_W-1:2], 2'b00} == ADDR_W'(off));
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  function automatic logic mapped(input logic [ADDR_W-1:0] a);
    return is_reg(a, A_CONTROL) || is_reg(a, A_STATUS) || is_reg(a, A_CONFIG) ||
           is_reg(a, A_SCALE)   || is_reg(a, A_VERSION)|| is_reg(a, A_FCOUNT) ||
           is_reg(a, A_SATCNT)  || is_reg(a, A_PEAK);
  endfunction

  // ---------------- storage ----------------
  logic        st_done, st_sat, st_early, st_missing;
  logic [31:0] frame_count, sat_count_q;
  logic [4:0]  peak_q;
  logic        peak_valid;

  logic wr_now;
  assign wr_now = wr_req && mapped(wr_addr);
  assign wr_ack = wr_req;                      // single-cycle bank
  assign wr_err = wr_req && !mapped(wr_addr);
  assign rd_ack = rd_req;
  assign rd_err = rd_req && !mapped(rd_addr);

  logic [S_W-1:0] shift_wr;
  always_comb begin
    shift_wr = cfg_out_shift;
    if (wr_data[3:0] > 4'(S_MAX)) shift_wr = S_W'(S_MAX);
    else                          shift_wr = S_W'(wr_data[3:0]);
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      cfg_enable       <= 1'b1;
      cfg_tlast_ignore <= 1'b0;
      cfg_out_shift    <= S_W'(OUT_SHIFT_RESET);
      soft_reset       <= 1'b0;
      st_done          <= 1'b0;
      st_sat           <= 1'b0;
      st_early         <= 1'b0;
      st_missing       <= 1'b0;
      frame_count      <= '0;
      sat_count_q      <= '0;
      peak_q           <= '0;
      peak_valid       <= 1'b0;
    end else begin
      soft_reset <= 1'b0;

      // ---- events (set) and W1C (clear); set wins over clear ----
      if (wr_now && is_reg(wr_addr, A_STATUS) && wr_strb[0]) begin
        if (wr_data[1]) st_done    <= 1'b0;
        if (wr_data[3]) st_sat     <= 1'b0;
        if (wr_data[4]) st_early   <= 1'b0;
        if (wr_data[5]) st_missing <= 1'b0;
      end
      if (ev_frame_done)  st_done    <= 1'b1;
      if (ev_sat)         st_sat     <= 1'b1;
      if (ev_err_early)   st_early   <= 1'b1;
      if (ev_err_missing) st_missing <= 1'b1;

      if (ev_frame_done) frame_count <= frame_count + 1'b1;
      if (ev_stats) begin
        sat_count_q <= 32'(stat_sat_count);
        peak_q      <= 5'(stat_peak_exp);
        peak_valid  <= 1'b1;
      end

      // ---- register writes ----
      if (wr_now && is_reg(wr_addr, A_CONTROL) && wr_strb[0]) begin
        cfg_enable <= wr_data[0];
        if (wr_data[1]) begin
          soft_reset  <= 1'b1;
          frame_count <= '0;
          sat_count_q <= '0;
          peak_q      <= '0;
          peak_valid  <= 1'b0;
        end
        if (wr_data[2]) frame_count <= '0;
      end
      if (wr_now && is_reg(wr_addr, A_CONFIG) && wr_strb[0]) cfg_tlast_ignore <= wr_data[0];
      if (wr_now && is_reg(wr_addr, A_SCALE)  && wr_strb[0]) cfg_out_shift    <= shift_wr;
    end
  end

  // ---------------- read mux ----------------
  logic [31:0] status_v, config_v, version_v;
  assign status_v  = {23'd0, st_in_frame, 2'b00, st_missing, st_early, st_sat,
                      (st_early || st_missing), st_done, st_busy};
  assign config_v  = {1'b0, 1'(SCHEDULE), 4'(S_MAX), 5'(TW_W), 5'(W_INT), 5'(W_IN),
                      2'(ROUND_MODE), 1'(NATURAL_ORDER), 4'(LOG2_N), 3'b000,
                      cfg_tlast_ignore};
  assign version_v = {8'h46, VER_MAJOR, VER_MINOR, VER_PATCH};

  always_comb begin
    rd_data = '0;
    if      (is_reg(rd_addr, A_CONTROL)) rd_data = {31'd0, cfg_enable};
    else if (is_reg(rd_addr, A_STATUS))  rd_data = status_v;
    else if (is_reg(rd_addr, A_CONFIG))  rd_data = config_v;
    else if (is_reg(rd_addr, A_SCALE))   rd_data = 32'(cfg_out_shift);
    else if (is_reg(rd_addr, A_VERSION)) rd_data = version_v;
    else if (is_reg(rd_addr, A_FCOUNT))  rd_data = frame_count;
    else if (is_reg(rd_addr, A_SATCNT))  rd_data = sat_count_q;
    else if (is_reg(rd_addr, A_PEAK))    rd_data = {peak_valid, 26'd0, peak_q};
  end
  // Only the low byte of a write carries writable fields
  /* verilator lint_off UNUSEDSIGNAL */
  logic unused_wr;
  assign unused_wr = ^{wr_data[31:6], wr_strb[3:1]};
  /* verilator lint_on UNUSEDSIGNAL */
endmodule : fft_control

`default_nettype wire
