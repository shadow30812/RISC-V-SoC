// async_fifo_sva.sv -- concurrent assertions bound to async_fifo and cdc_sync
// (simulation only; Verilator 5 --assert).
//
// Kept separate from the RTL and attached with bind (bottom of file), so the
// synthesizable files contain no checking code. Every failure goes through
// sva_pkg::report, which counts it instead of stopping the run.
//
// Property groups
//   Write domain (posedge wclk, disabled while wrst_n is low)
//     a_no_write_when_full   winc && wfull       |=> wptr_bin unchanged
//     a_wptr_advance         winc && !wfull      |=> wptr_bin == old + 1
//     a_wptr_hold            !winc               |=> wptr_bin unchanged
//     a_wgray_matches_bin    wptr_gray == bin2gray(wptr_bin)
//     a_waddr_matches_bin    waddr == wptr_bin[N-1:0]
//     a_wfull_binary         wfull == (writer occupancy == 2^N), where the
//                            occupancy uses the binary pointers and the
//                            synchronized read pointer one edge earlier (the
//                            value the registered flag was computed from).
//                            Cross-checks the Gray MSB-inversion full compare
//                            against plain binary arithmetic.
//     a_wocc_bound           writer occupancy <= 2^N
//   Read domain (posedge rclk, disabled while rrst_n is low): the mirror image
//     a_no_read_when_empty, a_rptr_advance, a_rptr_hold, a_rgray_matches_bin,
//     a_raddr_matches_bin, a_rempty_binary, a_rocc_bound
//   Reset values (sampled while reset is low, not disabled by it)
//     a_wreset_values        wptr_bin == 0, wptr_gray == 0, wfull == 0
//     a_rreset_values        rptr_bin == 0, rptr_gray == 0, rempty == 1
//   Cross-domain truth (simulation only: reads the other domain's pointer at
//   this domain's edge, which is meaningful in an event simulator but is not a
//   synthesizable or physically observable quantity)
//     a_true_occupancy_w/_r  0 <= wptr_bin - rptr_bin <= 2^N at either edge
//     a_wr_level_safe        wr_level >= true occupancy  (EN_LEVEL = 1)
//     a_rd_level_safe        rd_level <= true occupancy  (EN_LEVEL = 1)
//   cdc_sync_sva (bound to every cdc_sync)
//     a_sync_delay           dout == din delayed by exactly STAGES edges, once
//                            STAGES edges have passed since reset release
//
// Gray single-bit and synchronized-pointer continuity live in gray_chk_sva,
// instantiated here for the four pointer nets.

`default_nettype none

module async_fifo_sva #(
    parameter int unsigned ADDR_WIDTH = 4,
    parameter int unsigned EN_LEVEL   = 0
) (
    // Write domain
    input logic                  wclk,
    input logic                  wrst_n,
    input logic                  winc,
    input logic                  wfull,
    input logic [ADDR_WIDTH-1:0] waddr,
    input logic [  ADDR_WIDTH:0] wptr_bin,
    input logic [  ADDR_WIDTH:0] wptr_gray,
    input logic [  ADDR_WIDTH:0] rptr_gray_sync,
    input logic [  ADDR_WIDTH:0] wr_level,

    // Read domain
    input logic                  rclk,
    input logic                  rrst_n,
    input logic                  rinc,
    input logic                  rempty,
    input logic [ADDR_WIDTH-1:0] raddr,
    input logic [  ADDR_WIDTH:0] rptr_bin,
    input logic [  ADDR_WIDTH:0] rptr_gray,
    input logic [  ADDR_WIDTH:0] wptr_gray_sync,
    input logic [  ADDR_WIDTH:0] rd_level
);

  localparam int unsigned PW = ADDR_WIDTH + 1;
  localparam logic [ADDR_WIDTH:0] DEPTH = (ADDR_WIDTH + 1)'(1) << ADDR_WIDTH;

  // Property counts per clock domain (kept next to the property lists below)
  localparam int unsigned N_W_PROPS = 7 + ((EN_LEVEL == 1) ? 1 : 0) + 1;  // + a_true_occupancy_w
  localparam int unsigned N_R_PROPS = 7 + ((EN_LEVEL == 1) ? 1 : 0) + 1;  // + a_true_occupancy_r
  localparam int unsigned N_RESET_PROPS = 2;

  function automatic logic [ADDR_WIDTH:0] g2b(input logic [ADDR_WIDTH:0] g);
    return PW'(gray_pkg::gray2bin(gray_pkg::MAX_W'(g)));
  endfunction

  function automatic logic [ADDR_WIDTH:0] b2g(input logic [ADDR_WIDTH:0] b);
    return PW'(gray_pkg::bin2gray(gray_pkg::MAX_W'(b)));
  endfunction

  // Views of occupancy
  logic [ADDR_WIDTH:0] wocc_view;  // what the writer can see
  logic [ADDR_WIDTH:0] rocc_view;  // what the reader can see
  logic [ADDR_WIDTH:0] true_occ;  // ground truth (cross-domain, simulation only)
  assign wocc_view = wptr_bin - g2b(rptr_gray_sync);
  assign rocc_view = g2b(wptr_gray_sync) - rptr_bin;
  assign true_occ  = wptr_bin - rptr_bin;

  // ---------------------------------------------------------------- write domain
  a_no_write_when_full :
  assert property (@(posedge wclk) disable iff (!wrst_n) (winc && wfull) |=> $stable(wptr_bin))
  else sva_pkg::report("async_fifo_sva", "write accepted while full (wptr moved)");

  a_wptr_advance :
  assert property (@(posedge wclk) disable iff (!wrst_n)
      (winc && !wfull) |=> (wptr_bin == $past(wptr_bin) + 1'b1))
  else sva_pkg::report("async_fifo_sva", "accepted write did not advance wptr by one");

  a_wptr_hold :
  assert property (@(posedge wclk) disable iff (!wrst_n) !winc |=> $stable(wptr_bin))
  else sva_pkg::report("async_fifo_sva", "wptr moved without winc");

  a_wgray_matches_bin :
  assert property (@(posedge wclk) disable iff (!wrst_n) wptr_gray == b2g(wptr_bin))
  else sva_pkg::report("async_fifo_sva", "wptr_gray != bin2gray(wptr_bin)");

  a_waddr_matches_bin :
  assert property (@(posedge wclk) disable iff (!wrst_n) waddr == wptr_bin[ADDR_WIDTH-1:0])
  else sva_pkg::report("async_fifo_sva", "waddr != wptr_bin[N-1:0]");

  a_wfull_binary :
  assert property (@(posedge wclk) disable iff (!wrst_n)
      wfull == ((wptr_bin - g2b($past(rptr_gray_sync))) == DEPTH))
  else sva_pkg::report("async_fifo_sva", "wfull disagrees with binary occupancy == depth");

  a_wocc_bound :
  assert property (@(posedge wclk) disable iff (!wrst_n) wocc_view <= DEPTH)
  else sva_pkg::report("async_fifo_sva", "writer-side occupancy exceeds depth");

  a_true_occupancy_w :
  assert property (@(posedge wclk) disable iff (!wrst_n || !rrst_n) true_occ <= DEPTH)
  else sva_pkg::report("async_fifo_sva", "true occupancy out of [0, depth] (overflow/underflow)");

  // ----------------------------------------------------------------- read domain
  a_no_read_when_empty :
  assert property (@(posedge rclk) disable iff (!rrst_n) (rinc && rempty) |=> $stable(rptr_bin))
  else sva_pkg::report("async_fifo_sva", "read accepted while empty (rptr moved)");

  a_rptr_advance :
  assert property (@(posedge rclk) disable iff (!rrst_n)
      (rinc && !rempty) |=> (rptr_bin == $past(rptr_bin) + 1'b1))
  else sva_pkg::report("async_fifo_sva", "accepted read did not advance rptr by one");

  a_rptr_hold :
  assert property (@(posedge rclk) disable iff (!rrst_n) !rinc |=> $stable(rptr_bin))
  else sva_pkg::report("async_fifo_sva", "rptr moved without rinc");

  a_rgray_matches_bin :
  assert property (@(posedge rclk) disable iff (!rrst_n) rptr_gray == b2g(rptr_bin))
  else sva_pkg::report("async_fifo_sva", "rptr_gray != bin2gray(rptr_bin)");

  a_raddr_matches_bin :
  assert property (@(posedge rclk) disable iff (!rrst_n) raddr == rptr_bin[ADDR_WIDTH-1:0])
  else sva_pkg::report("async_fifo_sva", "raddr != rptr_bin[N-1:0]");

  a_rempty_binary :
  assert property (@(posedge rclk) disable iff (!rrst_n)
      rempty == (g2b($past(wptr_gray_sync)) == rptr_bin))
  else sva_pkg::report("async_fifo_sva", "rempty disagrees with binary pointer equality");

  a_rocc_bound :
  assert property (@(posedge rclk) disable iff (!rrst_n) rocc_view <= DEPTH)
  else sva_pkg::report("async_fifo_sva", "reader-side occupancy exceeds depth");

  a_true_occupancy_r :
  assert property (@(posedge rclk) disable iff (!wrst_n || !rrst_n) true_occ <= DEPTH)
  else sva_pkg::report("async_fifo_sva", "true occupancy out of [0, depth] (overflow/underflow)");

  // ------------------------------------------------------------- reset values
  a_wreset_values :
  assert property (@(posedge wclk) !wrst_n |-> (wptr_bin == '0 && wptr_gray == '0 && !wfull))
  else sva_pkg::report("async_fifo_sva", "write-domain state not at reset values during reset");

  a_rreset_values :
  assert property (@(posedge rclk) !rrst_n |-> (rptr_bin == '0 && rptr_gray == '0 && rempty))
  else sva_pkg::report("async_fifo_sva", "read-domain state not at reset values during reset");

  // ------------------------------------------------------- occupancy outputs
  generate
    if (EN_LEVEL == 1) begin : gen_level_chk
      a_wr_level_safe :
      assert property (@(posedge wclk) disable iff (!wrst_n || !rrst_n)
          (wr_level == wocc_view) && (wr_level >= true_occ))
      else sva_pkg::report("async_fifo_sva", "wr_level overstates free space");

      a_rd_level_safe :
      assert property (@(posedge rclk) disable iff (!wrst_n || !rrst_n)
          (rd_level == rocc_view) && (rd_level <= true_occ))
      else sva_pkg::report("async_fifo_sva", "rd_level overstates available data");
    end else begin : gen_no_level_chk
      // Levels must be tied off when disabled
      a_level_tied :
      assert property (@(posedge wclk) wr_level == '0 && rd_level == '0)
      else sva_pkg::report("async_fifo_sva", "levels not tied to 0 with EN_LEVEL = 0");
    end
  endgenerate

  // --------------------------------------------------------- Gray continuity
  gray_chk_sva #(.W(PW), .MODE(0), .MAX_STEP(1), .NAME("wptr_gray")) u_gray_w (
      .clk(wclk), .rst_n(wrst_n), .gray(wptr_gray));
  gray_chk_sva #(.W(PW), .MODE(0), .MAX_STEP(1), .NAME("rptr_gray")) u_gray_r (
      .clk(rclk), .rst_n(rrst_n), .gray(rptr_gray));
  gray_chk_sva #(.W(PW), .MODE(1), .MAX_STEP(int'(DEPTH)), .NAME("wptr_gray_sync")) u_gray_ws (
      .clk(rclk), .rst_n(rrst_n), .gray(wptr_gray_sync));
  gray_chk_sva #(.W(PW), .MODE(1), .MAX_STEP(int'(DEPTH)), .NAME("rptr_gray_sync")) u_gray_rs (
      .clk(wclk), .rst_n(wrst_n), .gray(rptr_gray_sync));

  // --------------------------------------------------------------- statistics
  initial sva_stats_pkg::add_props(N_W_PROPS + N_R_PROPS + N_RESET_PROPS +
                                   ((EN_LEVEL == 1) ? 0 : 1));
  always @(posedge wclk) begin
    if (wrst_n) sva_stats_pkg::n_evals += N_W_PROPS;
    sva_stats_pkg::n_evals += 1 + ((EN_LEVEL == 1) ? 0 : 1);  // a_wreset_values (+ a_level_tied)
  end
  always @(posedge rclk) begin
    if (rrst_n) sva_stats_pkg::n_evals += N_R_PROPS;
    sva_stats_pkg::n_evals += 1;  // a_rreset_values
  end

endmodule : async_fifo_sva


// cdc_sync_sva -- the synchronizer output is its input delayed by exactly
// STAGES destination edges (zero-skew simulation; the fault-injection skew
// model deliberately breaks this and is never bound to this checker).
module cdc_sync_sva #(
    parameter int unsigned WIDTH  = 4,
    parameter int unsigned STAGES = 2
) (
    input logic             clk,
    input logic             rst_n,
    input logic [WIDTH-1:0] din,
    input logic [WIDTH-1:0] dout
);
  // Edges since reset release, saturating at STAGES
  int unsigned since_rst;
  always @(posedge clk or negedge rst_n)
    if (!rst_n) since_rst <= 0;
    else if (since_rst < STAGES) since_rst <= since_rst + 1;

  // Shadow delay line built from sampled values (independent of the RTL array)
  logic [WIDTH-1:0] hist[STAGES];
  always @(posedge clk) begin
    hist[0] <= din;
    for (int unsigned i = 1; i < STAGES; i++) hist[i] <= hist[i-1];
  end

  a_sync_delay :
  assert property (@(posedge clk) disable iff (!rst_n) (since_rst >= STAGES) |-> dout == hist[STAGES-1])
  else sva_pkg::report("cdc_sync_sva", "synchronizer output is not din delayed by STAGES edges");

  initial sva_stats_pkg::add_props(1);
  always @(posedge clk) if (rst_n) sva_stats_pkg::n_evals += 1;
endmodule : cdc_sync_sva

`default_nettype wire
