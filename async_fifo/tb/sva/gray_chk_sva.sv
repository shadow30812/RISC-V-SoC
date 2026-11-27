// gray_chk_sva.sv -- Gray-code continuity checker (simulation only).
//
// MODE 0 -- source register (wptr_gray in wclk, rptr_gray in rclk)
//   Every change flips exactly one bit: $countones(g ^ $past(g)) == 1.
//   This is the property that makes the crossing safe: a destination flop
//   sampling the bus mid-transition can only see the old or the new code.
//
// MODE 1 -- synchronized copy (wptr_gray_sync in rclk, rptr_gray_sync in wclk)
//   A synchronized pointer may legally jump several codes in one destination
//   edge when the source clock is faster, so single-bit is the wrong check.
//   What must hold is monotonic progress: decoded forward distance
//   d = gray2bin(g) - gray2bin($past(g)) (mod 2^W) satisfies 1 <= d <= MAX_STEP
//   on every change, with MAX_STEP = depth (the remote pointer can never get
//   more than one full FIFO ahead of the local one). A corrupted sample (a
//   skewed binary crossing, a glitch) decodes to a backward step or an
//   impossible jump and is counted as a violation. Legal jumps with d > 1 are
//   counted separately (gray_multistep) as evidence of fast-to-slow operation.
//
// MODE 2 -- synchronized copy of a BINARY pointer (fault_injection only)
//   Same forward-distance rule as MODE 1 with the value taken as binary. Used
//   on broken_binary_cdc to show which corrupted samples the skew produced.
//
// Counters go to sva_stats_pkg (transitions, violations, multi-step jumps) and
// failures to sva_pkg. The checker keeps its own previous-value register so it
// does not depend on the RTL it observes.

`default_nettype none

module gray_chk_sva #(
    parameter int unsigned W        = 5,
    parameter int unsigned MODE     = 0,  // 0: source register, 1: Gray copy, 2: binary copy
    parameter int unsigned MAX_STEP = 1,  // MODE 1/2: largest legal forward jump
    parameter string       NAME     = "gray"
) (
    input logic         clk,
    input logic         rst_n,
    input logic [W-1:0] gray
);

  logic [W-1:0] prev;
  logic         prev_valid;
  logic [W-1:0] fwd_dist;
  logic         changed;
  logic         legal;

  always @(posedge clk or negedge rst_n)
    if (!rst_n) begin
      prev       <= '0;
      prev_valid <= 1'b0;
    end else begin
      prev       <= gray;
      prev_valid <= 1'b1;
    end

  function automatic logic [W-1:0] decode(input logic [W-1:0] v);
    return (MODE == 2) ? v : W'(gray_pkg::gray2bin(gray_pkg::MAX_W'(v)));
  endfunction

  assign fwd_dist = decode(gray) - decode(prev);
  assign changed = prev_valid && (gray != prev);
  assign legal   = (MODE == 0) ? ($countones(gray ^ prev) == 1)
                                : (fwd_dist >= W'(1) && 32'(fwd_dist) <= MAX_STEP);

  a_gray_step :
  assert property (@(posedge clk) disable iff (!rst_n) changed |-> legal)
  else
    sva_pkg::report(NAME, (MODE == 0) ? "Gray change flipped more than one bit"
                                      : "synchronized pointer moved backwards or jumped too far");

  initial sva_stats_pkg::add_props(1);
  always @(posedge clk)
    if (rst_n) begin
      sva_stats_pkg::n_evals += 1;
      if (changed) begin
        sva_stats_pkg::gray_transitions += 1;
        if (MODE == 0) sva_stats_pkg::gray_src_transitions += 1;
        if (!legal) sva_stats_pkg::gray_violations += 1;
        else if (MODE != 0 && fwd_dist > W'(1)) sva_stats_pkg::gray_multistep += 1;
      end
    end

endmodule : gray_chk_sva

`default_nettype wire
