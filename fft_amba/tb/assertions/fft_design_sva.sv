// fft_design_sva.sv -- design-specific checkers, bound into the RTL by
// fft_binds.sv.  They observe internal signals only; the RTL contains no
// simulation code.
//
// fft_stage_sva   (bound into every fft_stage)
//   * SDF invariant: first half & pending -> out_pos >= in_pos;
//                    second half          -> out_pos == D (nothing pending)
//   * no internal overflow: the narrowing after rounding never drops a
//     non-sign bit (fxp_narrow ovf flags)
//   * token conservation: the stage never emits more valid tokens than it
//     received, and never holds more than 2D + 4 of them
//
// fft_top_sva     (bound into fft_top)
//   * output beats never exceed N x frames started (outputs correspond to
//     accepted inputs; padding counts toward its frame)
//   * m_axis TLAST exactly on every N-th output beat
//   * the per-frame configuration FIFO never overflows or underflows

module fft_stage_sva #(
  parameter int LOG2_D = 3
) (
  input logic              clk,
  input logic              rst_n,
  input logic              clr,
  input logic              adv,
  input logic              in_valid,
  input logic              out_valid,
  input logic [LOG2_D:0]   in_pos,
  input logic [LOG2_D:0]   out_pos,
  input logic              dbg_ovf
);
  localparam int D = 1 << LOG2_D;
  wire first_half = !in_pos[LOG2_D];
  wire pending    = !out_pos[LOG2_D];

  a_inv_first: assert property (@(posedge clk) disable iff (!rst_n || clr)
      (first_half && pending) |-> (out_pos >= in_pos))
    else sva_pkg::report($sformatf("%m"), "pending difference would be overwritten");
  a_inv_second: assert property (@(posedge clk) disable iff (!rst_n || clr)
      !first_half |-> (out_pos == (LOG2_D+1)'(D)))
    else sva_pkg::report($sformatf("%m"), "difference pending in second half");
  a_no_ovf: assert property (@(posedge clk) disable iff (!rst_n || clr)
      adv |-> !dbg_ovf)
    else sva_pkg::report($sformatf("%m"), "internal overflow at stage output");

  longint unsigned n_in = 0, n_out = 0;
  always @(posedge clk) begin
    if (!rst_n || clr) begin
      n_in <= 0; n_out <= 0;
    end else if (adv) begin
      n_in  <= n_in + longint'(in_valid);
      n_out <= n_out + longint'(out_valid);
    end
  end
  a_conserve: assert property (@(posedge clk) disable iff (!rst_n || clr)
      (n_out <= n_in) && (n_in - n_out <= longint'(2 * D + 4)))
    else sva_pkg::report($sformatf("%m"), "token count violation");
endmodule : fft_stage_sva


module fft_top_sva #(
  parameter int LOG2_N = 8
) (
  input logic clk,
  input logic rst_n,
  input logic clr,
  input logic sof_push,
  input logic m_axis_tvalid,
  input logic m_axis_tready,
  input logic m_axis_tlast,
  input logic cfg_full,
  input logic cfg_empty,
  input logic cfg_pop
);
  localparam int N = 1 << LOG2_N;
  longint unsigned frames_started = 0, beats_out = 0;
  // A beat presented on m_axis when SOFT_RESET hits survives it (AXI4-Stream
  // forbids withdrawing TVALID); it is delivered after the clear and is not
  // part of any post-reset frame.
  logic stale = 1'b0;
  wire  hs = m_axis_tvalid && m_axis_tready;

  always @(posedge clk) begin
    if (!rst_n) begin
      frames_started <= 0; beats_out <= 0; stale <= 1'b0;
    end else if (clr) begin
      frames_started <= 0; beats_out <= 0; stale <= m_axis_tvalid && !m_axis_tready;
    end else begin
      if (sof_push) frames_started <= frames_started + 1;
      if (hs) begin
        if (stale) stale <= 1'b0;
        else       beats_out <= beats_out + 1;
      end
    end
  end

  a_out_le_in: assert property (@(posedge clk) disable iff (!rst_n || clr)
      beats_out <= frames_started * longint'(N))
    else sva_pkg::report("fft_top", "more output beats than accepted frames x N");

  a_tlast_pos: assert property (@(posedge clk) disable iff (!rst_n || clr)
      (hs && !stale) |-> (m_axis_tlast == ((beats_out % longint'(N)) == longint'(N - 1))))
    else sva_pkg::report("fft_top", "m_axis TLAST not on the N-th beat of a frame");

  a_cfg_push: assert property (@(posedge clk) disable iff (!rst_n || clr)
      sof_push |-> !cfg_full)
    else sva_pkg::report("fft_top", "frame-config FIFO overflow");
  a_cfg_pop: assert property (@(posedge clk) disable iff (!rst_n || clr)
      cfg_pop |-> !cfg_empty)
    else sva_pkg::report("fft_top", "frame-config FIFO underflow");
endmodule : fft_top_sva
