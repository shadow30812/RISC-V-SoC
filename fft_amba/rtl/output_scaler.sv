// output_scaler.sv -- run-time output shift, rounding and saturation.
//
//   y = sat_OUT_W( round( x / 2^s ) ),   0 <= s <= S_MAX = W_INT - OUT_W
//
// The shift is applied as a left-alignment z = x << (S_MAX - s), an
// (S_MAX+1)-input multiplexer per component, followed by ONE rounding step
// of fixed size S_MAX and saturation.  For every policy this equals
// round(x / 2^s): the bits shifted in are zeros, and the kept LSB of z is
// bit s of x, so even the half-even tie rule sees the same bits.
//
// s is the OUT_SHIFT of the frame the sample belongs to (supplied by
// fft_top from the per-frame configuration FIFO), so a SCALE write during
// a frame affects only later frames.
//
// Per-frame statistics, published when a frame's last sample is processed:
//   sat_count  number of output COMPONENTS (re and im counted separately)
//              that saturated in that frame
//   peak_exp   highest magnitude-bit position seen before shifting:
//              max over components of bitlen(x >= 0 ? x : -x-1); a value
//              with peak_exp = b fits a signed (b+1)-bit word, so firmware
//              avoids saturation with s >= peak_exp - (OUT_W - 1).
//
// Two register stages (timing: the left-alignment mux and rounding adder
// sit in stage 1; saturation and the statistics adders in stage 2).  Both
// stages share one enable, en = !out_valid || out_ready, so in_ready is one
// gate deep; fft_top puts register slices before and after this block.
// Latency: 2 cycles.

`default_nettype none

module output_scaler #(
  parameter  int W_INT      = 20,
  parameter  int OUT_W      = 16,
  parameter  int ROUND_MODE = 2,
  localparam int S_MAX      = W_INT - OUT_W,
  localparam int S_W        = (S_MAX > 0) ? $clog2(S_MAX + 1) : 1,
  localparam int PK_W       = $clog2(W_INT)        // holds 0 .. W_INT-1
) (
  input  wire logic                     clk,
  input  wire logic                     rst_n,
  input  wire logic                     clr,
  input  wire logic                     in_valid,
  output logic                          in_ready,
  input  wire logic signed [W_INT-1:0]  in_re,
  input  wire logic signed [W_INT-1:0]  in_im,
  input  wire logic                     in_last,
  input  wire logic [S_W-1:0]           shift,
  output logic                          out_valid,
  input  wire logic                     out_ready,
  output logic signed [OUT_W-1:0]       out_re,
  output logic signed [OUT_W-1:0]       out_im,
  output logic                          out_last,
  // statistics of the most recently completed frame
  output logic                          stat_valid,   // 1-cycle pulse
  output logic [$clog2(2 * 4096 + 1)-1:0] stat_sat_count,
  output logic [PK_W-1:0]               stat_peak_exp,
  output logic                          sat_any       // pulse: a component saturated
);
  if (S_MAX < 0) begin : g_bad
    $error("output_scaler: W_INT=%0d < OUT_W=%0d", W_INT, OUT_W);
  end

  localparam int ZW  = W_INT + S_MAX;      // left-aligned width
  localparam int RW  = ZW - S_MAX + 1;     // after rounding (= W_INT + 1)
  localparam int CW  = $clog2(2 * 4096 + 1);

  logic en, load;
  logic v1;                                  // stage-1 valid
  assign en       = !out_valid || out_ready;
  assign in_ready = en;
  assign load     = in_valid && en;

  // ---- stage 1: shift multiplexer (left alignment) + rounding -------------
  logic signed [ZW-1:0] z_re, z_im;
  logic [S_W-1:0]       s_eff;
  // clamp (constant-false when S_MAX + 1 is a power of two)
  /* verilator lint_off CMPCONST */
  assign s_eff = (shift > S_W'(S_MAX)) ? S_W'(S_MAX) : shift;
  /* verilator lint_on CMPCONST */

  always_comb begin
    z_re = ZW'(in_re);
    z_im = ZW'(in_im);
    for (int k = 0; k <= S_MAX; k++) begin
      if (s_eff == S_W'(k)) begin
        z_re = ZW'(in_re) <<< (S_MAX - k);
        z_im = ZW'(in_im) <<< (S_MAX - k);
      end
    end
  end

  logic signed [RW-1:0] r_re, r_im, r1_re, r1_im;
  fxp_round #(.IN_W(ZW), .SHIFT(S_MAX), .MODE(ROUND_MODE)) u_rre (.x(z_re), .y(r_re));
  fxp_round #(.IN_W(ZW), .SHIFT(S_MAX), .MODE(ROUND_MODE)) u_rim (.x(z_im), .y(r_im));

  // magnitude bits before shifting: x ^ {sign} drops the sign; OR over the
  // frame keeps the highest set bit of any component
  logic [W_INT-2:0] mag_re, mag_im, mag1;
  logic             last1;
  assign mag_re = in_re[W_INT-2:0] ^ {(W_INT-1){in_re[W_INT-1]}};
  assign mag_im = in_im[W_INT-2:0] ^ {(W_INT-1){in_im[W_INT-1]}};

  always_ff @(posedge clk) begin
    if (!rst_n || clr) v1 <= 1'b0;
    else if (en)       v1 <= in_valid;
  end
  always_ff @(posedge clk) begin
    if (load) begin
      r1_re <= r_re;
      r1_im <= r_im;
      mag1  <= mag_re | mag_im;
      last1 <= in_last;
    end
  end

  // ---- stage 2: saturation, output register, statistics -------------------
  logic signed [OUT_W-1:0] y_re, y_im;
  logic                    sat_re, sat_im, load2;
  fxp_sat #(.IN_W(RW), .OUT_W(OUT_W)) u_sre (.x(r1_re), .y(y_re), .sat(sat_re));
  fxp_sat #(.IN_W(RW), .OUT_W(OUT_W)) u_sim (.x(r1_im), .y(y_im), .sat(sat_im));
  assign load2 = v1 && en;

  always_ff @(posedge clk) begin
    if (!rst_n || clr) out_valid <= 1'b0;
    else if (en)       out_valid <= v1;
  end
  always_ff @(posedge clk) begin
    if (load2) begin
      out_re   <= y_re;
      out_im   <= y_im;
      out_last <= last1;
    end
  end

  logic [W_INT-2:0] acc, acc_n;
  logic [CW-1:0]    cnt, cnt_n;
  assign acc_n = acc | mag1;
  assign cnt_n = cnt + CW'(sat_re) + CW'(sat_im);

  function automatic logic [PK_W-1:0] bitlen(input logic [W_INT-2:0] v);
    logic [PK_W-1:0] r;
    r = '0;
    for (int i = 0; i < W_INT - 1; i++) if (v[i]) r = PK_W'(i + 1);
    return r;
  endfunction

  always_ff @(posedge clk) begin
    if (!rst_n || clr) begin
      acc            <= '0;
      cnt            <= '0;
      stat_valid     <= 1'b0;
      stat_sat_count <= '0;
      stat_peak_exp  <= '0;
      sat_any        <= 1'b0;
    end else begin
      stat_valid <= 1'b0;
      sat_any    <= load2 && (sat_re || sat_im);
      if (load2) begin
        if (last1) begin
          stat_valid     <= 1'b1;
          stat_sat_count <= cnt_n;
          stat_peak_exp  <= bitlen(acc_n);
          acc            <= '0;
          cnt            <= '0;
        end else begin
          acc <= acc_n;
          cnt <= cnt_n;
        end
      end
    end
  end
endmodule : output_scaler

`default_nettype wire
