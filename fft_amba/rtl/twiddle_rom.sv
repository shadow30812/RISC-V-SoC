// twiddle_rom.sv -- registered twiddle ROM for one SDF stage.
//
// A stage whose butterfly span is 2D = 2^SPAN_LOG2 multiplies the n-th
// difference (n = 0 .. D-1) by
//
//     W_(2D)^n = cos(2*pi*n/2D) - j sin(2*pi*n/2D) = W_1024^(n * 1024/2D)
//
// The coefficients come from the generated package fft_twiddle_pkg
// (python/generate_twiddles.py); nothing is entered by hand.  The ROM holds
// D words of 2*TW_W bits and has one cycle of read latency (synchronous
// read, so it can map onto block RAM for large D).
//
// Storage note: a quarter-wave table plus index folding would cut storage
// by about 4x for the largest stage; it is not used in v1.0 because the
// total table size (N-1 words per FFT) is small next to the delay lines
// (docs/architecture.md quantifies both).

`default_nettype none

module twiddle_rom #(
  parameter int SPAN_LOG2 = 8,    // log2(2D); 2 .. fft_twiddle_pkg::TW_LOG2_NMAX
  parameter int TW_W      = 16
) (
  input  wire logic                   clk,
  input  wire logic [SPAN_LOG2-2:0]   addr,     // n, 0 .. D-1
  output logic signed [TW_W-1:0]      w_re,
  output logic signed [TW_W-1:0]      w_im
);
  localparam int LOG2_NMAX = fft_twiddle_pkg::TW_LOG2_NMAX;

  if (SPAN_LOG2 < 2 || SPAN_LOG2 > LOG2_NMAX) begin : g_bad_span
    $error("twiddle_rom: SPAN_LOG2=%0d outside [2, %0d]", SPAN_LOG2, LOG2_NMAX);
  end

  // Index into the W_1024 table: k = n * (1024 / 2D)
  logic [LOG2_NMAX-2:0] k;
  assign k = (LOG2_NMAX-1)'(addr) << (LOG2_NMAX - SPAN_LOG2);

  logic [2*TW_W-1:0] word;

  if (TW_W == 8) begin : g_t8
    always_ff @(posedge clk) word <= fft_twiddle_pkg::tw_t8(k);
  end else if (TW_W == 10) begin : g_t10
    always_ff @(posedge clk) word <= fft_twiddle_pkg::tw_t10(k);
  end else if (TW_W == 12) begin : g_t12
    always_ff @(posedge clk) word <= fft_twiddle_pkg::tw_t12(k);
  end else if (TW_W == 14) begin : g_t14
    always_ff @(posedge clk) word <= fft_twiddle_pkg::tw_t14(k);
  end else if (TW_W == 16) begin : g_t16
    always_ff @(posedge clk) word <= fft_twiddle_pkg::tw_t16(k);
  end else if (TW_W == 18) begin : g_t18
    always_ff @(posedge clk) word <= fft_twiddle_pkg::tw_t18(k);
  end else if (TW_W == 20) begin : g_t20
    always_ff @(posedge clk) word <= fft_twiddle_pkg::tw_t20(k);
  end else begin : g_bad_width
    $error("twiddle_rom: TW_W=%0d not generated (8..20, even)", TW_W);
  end

  assign w_re = word[TW_W-1:0];
  assign w_im = word[2*TW_W-1:TW_W];
endmodule : twiddle_rom

`default_nettype wire
