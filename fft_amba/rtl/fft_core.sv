// fft_core.sv -- parameterised radix-2 SDF FFT core (FFT_LOG2 stages).
//
//   in (W_IN-bit parts, natural order) -> stage 0 -> ... -> stage L-1
//   -> out (W_INT-bit parts, BIT-REVERSED order: output slot i of a frame
//      carries bin X[bitrev(i)])
//
// Every stage advances on the shared slot enable adv; bubbles (in_valid = 0)
// are allowed anywhere and the core drains itself (see fft_stage.sv).
//
// Word-length schedule (docs/fixed_point.md):
//   w_0 = W_IN + 1 (+F for SCHEDULE_SCALE_ALL)   one guard bit: |z| < 2^(w-2)
//   SCHEDULE 0 "grow first": stages grow by one bit until W_INT is reached,
//              the remaining n_scaled = W_IN+1+FFT_LOG2-W_INT stages halve.
//   SCHEDULE 1 "scale all" : the input is left-shifted by
//              F = W_INT-W_IN-1 into a W_INT-bit word and every stage halves.
// Both deliver X / 2^n_scaled at the output (X in input LSB units).
//
// Latency (slots, i.e. cycles when adv is held high): a frame's first
// output leaves the core N - 1 + 4*FFT_LOG2 slots after its first sample
// entered (sum of the delays D plus 4 pipeline registers per stage).

`default_nettype none

module fft_core #(
  parameter  int FFT_LOG2   = 8,
  parameter  int W_IN       = 16,
  parameter  int W_INT      = 22,
  parameter  int TW_W       = 16,
  parameter  int ROUND_MODE = 2,
  parameter  int SCHEDULE   = 0
) (
  input  wire logic                    clk,
  input  wire logic                    rst_n,
  input  wire logic                    clr,
  input  wire logic                    adv,
  input  wire logic                    in_valid,
  input  wire logic signed [W_IN-1:0]  in_re,
  input  wire logic signed [W_IN-1:0]  in_im,
  output logic                         out_valid,
  output logic signed [W_INT-1:0]      out_re,
  output logic signed [W_INT-1:0]      out_im
);
  localparam int L        = FFT_LOG2;
  localparam int N_SCALED = W_IN + 1 + L - W_INT;
  localparam int F        = (SCHEDULE == 1) ? (W_INT - W_IN - 1) : 0;

  if (L < 2 || L > fft_twiddle_pkg::TW_LOG2_NMAX) begin : g_bad_n
    $error("fft_core: FFT_LOG2=%0d outside [2, %0d]", L, fft_twiddle_pkg::TW_LOG2_NMAX);
  end
  if (W_INT < W_IN + 1 || W_INT > W_IN + 1 + L) begin : g_bad_wint
    $error("fft_core: W_INT=%0d must be in [W_IN+1, W_IN+1+FFT_LOG2] = [%0d, %0d]",
           W_INT, W_IN + 1, W_IN + 1 + L);
  end
  if (SCHEDULE != 0 && SCHEDULE != 1) begin : g_bad_sched
    $error("fft_core: SCHEDULE must be 0 (grow first) or 1 (scale all)");
  end

  // Per-stage scale flag and input width (constant functions)
  function automatic int stage_scale(input int s);
    if (SCHEDULE == 1) return 1;
    return (s >= L - N_SCALED) ? 1 : 0;
  endfunction

  function automatic int stage_width(input int s);   // width of stage s input
    int w;
    w = W_IN + 1 + F;
    for (int i = 0; i < s; i++) w = w + 1 - stage_scale(i);
    return w;
  endfunction

  // Inter-stage buses, sized for the widest stage and sign-extended
  logic                    st_valid [L+1];
  logic signed [W_INT-1:0] st_re    [L+1];
  logic signed [W_INT-1:0] st_im    [L+1];

  // Stage-0 input: guard bit (+F fractional bits for SCHEDULE 1)
  assign st_valid[0] = in_valid;
  assign st_re[0]    = W_INT'(in_re) <<< F;
  assign st_im[0]    = W_INT'(in_im) <<< F;

  for (genvar s = 0; s < L; s++) begin : g_stage
    localparam int WI = stage_width(s);
    localparam int SC = stage_scale(s);
    localparam int WO = WI + 1 - SC;

    logic signed [WO-1:0] o_re, o_im;

    fft_stage #(
      .FFT_LOG2    (L),
      .STAGE_INDEX (s),
      .IN_W        (WI),
      .SCALE       (SC),
      .TW_W        (TW_W),
      .ROUND_MODE  (ROUND_MODE)
    ) u_stage (
      .clk       (clk),
      .rst_n     (rst_n),
      .clr       (clr),
      .adv       (adv),
      .in_valid  (st_valid[s]),
      .in_re     (st_re[s][WI-1:0]),
      .in_im     (st_im[s][WI-1:0]),
      .out_valid (st_valid[s+1]),
      .out_re    (o_re),
      .out_im    (o_im)
    );

    assign st_re[s+1] = W_INT'(o_re);
    assign st_im[s+1] = W_INT'(o_im);
  end

  assign out_valid = st_valid[L];
  assign out_re    = st_re[L];
  assign out_im    = st_im[L];
endmodule : fft_core

`default_nettype wire
