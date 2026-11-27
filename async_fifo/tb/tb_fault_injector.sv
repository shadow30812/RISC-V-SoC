// tb_fault_injector.sv -- CDC fault experiments (simulation only)
//
// Contents
//   cdc_skew_model      per-bit transport-delay model of an unequal-routing bus
//   checker binds       continuity checkers on the crossings of the three
//                       fault-injection variants (fault_injection/*.sv)
//   glitch_capture      records the first anomalous synchronized sample (raw
//                       source value, skewed value, synchronized value)
//   tb_fault_injector   top: the standard harness (tb_async_fifo) with
//                       DUT_KIND selecting a fault variant
//
// What this model is and is not
//   A zero-delay RTL simulator moves every bit of a bus at the same instant, so
//   a multi-bit crossing is always sampled cleanly and an unsafe binary CDC can
//   pass by luck. cdc_skew_model gives each bit its own fixed delay, drawn once
//   per run from [0, +SKEW_PS] (picoseconds), standing in for unequal routing
//   between the source flops and the destination synchronizer. It makes the
//   ARCHITECTURAL hazard visible in simulation. It is not a model of
//   metastability (no simulator has one) and it is not a timing analysis of
//   any real placement; the physical bound is enforced by set_max_delay in the
//   constraints and argued in docs/cdc_analysis.md.

`timescale 1ns / 100fs
`default_nettype none

// ======================================================================
// cdc_skew_model
// ======================================================================
module cdc_skew_model #(
    parameter int unsigned W    = 4,
    parameter string       NAME = "skew"
) (
    input  logic [W-1:0] din,
    output logic [W-1:0] dout
);
  int unsigned max_ps;
  int unsigned d_ps[W];

  initial begin
    if (!$value$plusargs("SKEW_PS=%d", max_ps)) max_ps = 0;
    foreach (d_ps[i]) d_ps[i] = (max_ps == 0) ? 0 : $urandom_range(max_ps, 0);
    if (max_ps != 0)
      $display("[skew] %m (%s): max %0d ps, per-bit delays %p", NAME, max_ps, d_ps);
  end

  for (genvar i = 0; i < W; i++) begin : g_bit
    // Zero delay is an exact wire (blocking update in the same time step)
    always @(din[i])
      if (d_ps[i] == 0) dout[i] = din[i];
      else dout[i] <= #(d_ps[i] * 1ps) din[i];
    initial dout[i] = 1'b0;
  end
endmodule : cdc_skew_model


// ======================================================================
// glitch_capture -- first sample of a synchronized pointer that is not a
// value the source could have held (decoded forward step outside
// [1, MAX_STEP]); prints raw, skewed and synchronized values once.
// ======================================================================
module glitch_capture #(
    parameter int unsigned W        = 5,
    parameter int unsigned GRAY     = 1,  // 1: values are Gray coded, 0: binary
    parameter int unsigned MAX_STEP = 16,
    parameter string       NAME     = "crossing"
) (
    input logic         clk,
    input logic         rst_n,
    input logic [W-1:0] src,      // source register / signal (other domain)
    input logic [W-1:0] skewed,   // after the skew model
    input logic [W-1:0] synced    // synchronizer output (this domain)
);
  logic [W-1:0] prev;
  bit           have_prev;
  bit           captured;

  function automatic logic [W-1:0] dec(input logic [W-1:0] v);
    return (GRAY == 1) ? W'(gray_pkg::gray2bin(gray_pkg::MAX_W'(v))) : v;
  endfunction

  initial captured = 0;
  always @(posedge clk or negedge rst_n)
    if (!rst_n) have_prev <= 0;
    else begin
      if (have_prev && synced != prev && !captured) begin
        logic [W-1:0] d;
        d = dec(synced) - dec(prev);
        if (d == '0 || 32'(d) > MAX_STEP) begin
          captured = 1;
          $display("[glitch] %s at %0t: synced %h (prev %h, step %0d) | source %h skewed %h",
                   NAME, $realtime, synced, prev, $signed(d), src, skewed);
        end
      end
      prev      <= synced;
      have_prev <= 1;
    end
endmodule : glitch_capture


// ======================================================================
// Checker binds on the fault variants (mode 2 = binary copy)
// ======================================================================
bind broken_binary_cdc gray_chk_sva #(.W(ADDR_WIDTH + 1), .MODE(2), .MAX_STEP(1 << ADDR_WIDTH),
                                      .NAME("broken_binary.wptr_bin_sync")) u_chk_ws (
    .clk(rclk), .rst_n(rrst_n), .gray(wptr_bin_sync));
bind broken_binary_cdc gray_chk_sva #(.W(ADDR_WIDTH + 1), .MODE(2), .MAX_STEP(1 << ADDR_WIDTH),
                                      .NAME("broken_binary.rptr_bin_sync")) u_chk_rs (
    .clk(wclk), .rst_n(wrst_n), .gray(rptr_bin_sync));
bind broken_binary_cdc glitch_capture #(.W(ADDR_WIDTH + 1), .GRAY(0), .MAX_STEP(1 << ADDR_WIDTH),
                                        .NAME("broken_binary w2r")) u_cap_w2r (
    .clk(rclk), .rst_n(rrst_n), .src(wptr_bin), .skewed(wptr_bin_skewed), .synced(wptr_bin_sync));
bind broken_binary_cdc glitch_capture #(.W(ADDR_WIDTH + 1), .GRAY(0), .MAX_STEP(1 << ADDR_WIDTH),
                                        .NAME("broken_binary r2w")) u_cap_r2w (
    .clk(wclk), .rst_n(wrst_n), .src(rptr_bin), .skewed(rptr_bin_skewed), .synced(rptr_bin_sync));

bind broken_sync_cdc gray_chk_sva #(.W(ADDR_WIDTH + 1), .MODE(1), .MAX_STEP(1 << ADDR_WIDTH),
                                    .NAME("broken_sync.wptr_gray_sync")) u_chk_ws (
    .clk(rclk), .rst_n(rrst_n), .gray(wptr_gray_sync));
bind broken_sync_cdc gray_chk_sva #(.W(ADDR_WIDTH + 1), .MODE(1), .MAX_STEP(1 << ADDR_WIDTH),
                                    .NAME("broken_sync.rptr_gray_sync")) u_chk_rs (
    .clk(wclk), .rst_n(wrst_n), .gray(rptr_gray_sync));
bind broken_sync_cdc glitch_capture #(.W(ADDR_WIDTH + 1), .GRAY(1), .MAX_STEP(1 << ADDR_WIDTH),
                                      .NAME("broken_sync w2r")) u_cap_w2r (
    .clk(rclk), .rst_n(rrst_n), .src(wptr_gray_next), .skewed(wptr_gray_skewed),
    .synced(wptr_gray_sync));
bind broken_sync_cdc glitch_capture #(.W(ADDR_WIDTH + 1), .GRAY(1), .MAX_STEP(1 << ADDR_WIDTH),
                                      .NAME("broken_sync r2w")) u_cap_r2w (
    .clk(wclk), .rst_n(wrst_n), .src(rptr_gray_next), .skewed(rptr_gray_skewed),
    .synced(rptr_gray_sync));

bind skewed_gray_cdc gray_chk_sva #(.W(ADDR_WIDTH + 1), .MODE(0), .MAX_STEP(1),
                                    .NAME("skewed_gray.wptr_gray")) u_chk_w (
    .clk(wclk), .rst_n(wrst_n), .gray(wptr_gray));
bind skewed_gray_cdc gray_chk_sva #(.W(ADDR_WIDTH + 1), .MODE(0), .MAX_STEP(1),
                                    .NAME("skewed_gray.rptr_gray")) u_chk_r (
    .clk(rclk), .rst_n(rrst_n), .gray(rptr_gray));
bind skewed_gray_cdc gray_chk_sva #(.W(ADDR_WIDTH + 1), .MODE(1), .MAX_STEP(1 << ADDR_WIDTH),
                                    .NAME("skewed_gray.wptr_gray_sync")) u_chk_ws (
    .clk(rclk), .rst_n(rrst_n), .gray(wptr_gray_sync));
bind skewed_gray_cdc gray_chk_sva #(.W(ADDR_WIDTH + 1), .MODE(1), .MAX_STEP(1 << ADDR_WIDTH),
                                    .NAME("skewed_gray.rptr_gray_sync")) u_chk_rs (
    .clk(wclk), .rst_n(wrst_n), .gray(rptr_gray_sync));
bind skewed_gray_cdc glitch_capture #(.W(ADDR_WIDTH + 1), .GRAY(1), .MAX_STEP(1 << ADDR_WIDTH),
                                      .NAME("skewed_gray w2r")) u_cap_w2r (
    .clk(rclk), .rst_n(rrst_n), .src(wptr_gray), .skewed(wptr_gray_skewed),
    .synced(wptr_gray_sync));
bind skewed_gray_cdc glitch_capture #(.W(ADDR_WIDTH + 1), .GRAY(1), .MAX_STEP(1 << ADDR_WIDTH),
                                      .NAME("skewed_gray r2w")) u_cap_r2w (
    .clk(wclk), .rst_n(wrst_n), .src(rptr_gray), .skewed(rptr_gray_skewed),
    .synced(rptr_gray_sync));


// ======================================================================
// Top: the standard harness with a fault variant as DUT
// ======================================================================
module tb_fault_injector #(
    parameter int unsigned DATA_WIDTH  = 32,
    parameter int unsigned ADDR_WIDTH  = 4,
    parameter int unsigned SYNC_STAGES = 2,
    parameter int unsigned DUT_KIND    = 3   // fifo_types_pkg::dut_kind_e: 2, 3 or 4
);
  initial
    if (DUT_KIND < 2 || DUT_KIND > 4)
      $fatal(1, "[TB_FAULT_ERR] DUT_KIND must be 2 (control), 3 (binary) or 4 (sync). Current: %0d",
             DUT_KIND);

  tb_async_fifo #(
      .DATA_WIDTH (DATA_WIDTH),
      .ADDR_WIDTH (ADDR_WIDTH),
      .SYNC_STAGES(SYNC_STAGES),
      .EN_LEVEL   (1),
      .DUT_KIND   (DUT_KIND)
  ) u_tb ();
endmodule : tb_fault_injector

`default_nettype wire
