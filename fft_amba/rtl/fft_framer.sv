// fft_framer.sv -- input frame control.
//
// Turns the accepted input beat stream into exact N-sample frames for the
// core and reports framing errors.  Frames are delimited by COUNT; TLAST
// is checked against the count (unless CONFIG.TLAST_IGNORE is set):
//
//   TLAST on sample N-1 (0-based)  normal frame
//   TLAST on sample k < N-1        premature: the frame is completed with
//                                  N-1-k zero samples (input stalled while
//                                  padding) and err_early pulses.  The
//                                  frame still produces N outputs, so a
//                                  consumer waiting for N results never
//                                  deadlocks.
//   no TLAST on sample N-1         missing: the frame ends by count and
//                                  err_missing pulses.
//   too many samples               = missing TLAST on this frame, the extra
//                                  samples start the next frame (whose
//                                  early TLAST then pads it).
//
// The core consumes one token per adv slot; the framer offers a sample
// when one is accepted (in_valid && in_ready) or a zero while padding, and
// a bubble otherwise.  in_ready never depends on in_valid.
//
// At each frame's first sample the framer pushes that frame's settings
// (OUT_SHIFT, carried with the beat) into fft_top's per-frame FIFO
// (sof_push); a frame cannot start while that FIFO is full.  TLAST_IGNORE
// arrives with each beat and is latched from the frame's first beat.

`default_nettype none

module fft_framer #(
  parameter int LOG2_N = 8,
  parameter int W_IN   = 16
) (
  input  wire logic                    clk,
  input  wire logic                    rst_n,
  input  wire logic                    clr,
  // accepted-beat interface (from the input skid buffer)
  input  wire logic                    in_valid,
  output logic                         in_ready,
  input  wire logic [2*W_IN-1:0]       in_data,      // {im, re}
  input  wire logic                    in_last,
  // control
  input  wire logic                    adv,          // core consumes a slot
  input  wire logic                    enable,
  input  wire logic                    tlast_ignore, // value carried with this beat
  input  wire logic                    cfg_full,     // per-frame FIFO full
  // to the core
  output logic                         tok_valid,
  output logic signed [W_IN-1:0]       tok_re,
  output logic signed [W_IN-1:0]       tok_im,
  // events / status
  output logic                         sof_push,     // first sample of a frame
  output logic                         err_early,    // 1-cycle pulses
  output logic                         err_missing,
  output logic                         in_frame
);
  localparam logic [LOG2_N-1:0] LAST = LOG2_N'((1 << LOG2_N) - 1);

  logic [LOG2_N-1:0] cnt;          // samples of the current frame so far
  logic              padding;
  logic              ign_q;        // TLAST_IGNORE latched for this frame
  logic              accept, sof, ign, last_eff;

  assign in_ready = adv && enable && !padding && !(cnt == '0 && cfg_full);
  assign accept   = in_valid && in_ready;
  assign sof      = accept && (cnt == '0);
  assign ign      = (cnt == '0) ? tlast_ignore : ign_q;
  assign last_eff = in_last && !ign;

  assign tok_valid = accept || (padding && adv);
  assign tok_re    = padding ? '0 : in_data[W_IN-1:0];
  assign tok_im    = padding ? '0 : in_data[2*W_IN-1:W_IN];
  assign sof_push  = sof;
  assign in_frame  = (cnt != '0) || padding;

  always_ff @(posedge clk) begin
    if (!rst_n || clr) begin
      cnt         <= '0;
      padding     <= 1'b0;
      ign_q       <= 1'b0;
      err_early   <= 1'b0;
      err_missing <= 1'b0;
    end else begin
      err_early   <= 1'b0;
      err_missing <= 1'b0;
      if (padding) begin
        if (adv) begin
          cnt <= cnt + 1'b1;                 // wraps to 0 after sample N-1
          if (cnt == LAST) padding <= 1'b0;
        end
      end else if (accept) begin
        if (sof) ign_q <= tlast_ignore;
        cnt <= cnt + 1'b1;
        if (cnt == LAST) begin
          if (!in_last && !ign) err_missing <= 1'b1;
        end else if (last_eff) begin
          err_early <= 1'b1;
          padding   <= 1'b1;
        end
      end
    end
  end
endmodule : fft_framer

`default_nettype wire
