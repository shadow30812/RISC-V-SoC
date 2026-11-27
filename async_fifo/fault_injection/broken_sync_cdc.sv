// Fault #2: async FIFO that crosses its COMBINATIONAL look-ahead Gray pointers
// through a SINGLE flop (simulation-only validation defect; never use)


// What is wrong (two mistakes, one visible to RTL simulation and one not)
//
//   1. The crossed signal is not a register output. To "save a cycle", the
//      designer sends wptr_gray_next / rptr_gray_next, the combinational
//      look-ahead values that feed the flag comparators, instead of the
//      registered wptr_gray / rptr_gray. Gray coding is intact, but:
//        - wptr_gray_next already counts a write whose winc is high but whose
//          wclk edge has not arrived yet. A read-domain edge in that window
//          captures a pointer for a word that is not in memory, empty drops,
//          and the reader pops the location before it is written (stale data).
//        - rptr_gray_next already counts a read that has not happened, so the
//          writer sees a free slot early and can overwrite the word the reader
//          is still about to take.
//        - Combinational logic can glitch (adder carry ripple, winc/wfull
//          settling); a destination edge during a glitch captures a code the
//          source never held. Zero-delay RTL simulation shows only delta-cycle
//          glitches, so this part becomes visible only through the skew model.
//      Lesson: everything that crosses a clock domain must come straight from a
//      flop in the source domain, with no logic between it and the synchronizer.
//
//   2. One synchronizer stage. In silicon a first-stage flop that goes
//      metastable has almost a full destination period to resolve before a
//      second stage samples it; here its output feeds the empty/full
//      comparators and memory addressing directly. RTL simulation has no
//      analog metastability, so this mistake is INVISIBLE in simulation: it
//      only shows up as a much lower MTBF (scripts/mtbf_calc.py,
//      docs/cdc_analysis.md). It is included so the write-up can say exactly
//      which part of a CDC bug a simulator can and cannot catch.
//
//   Expected simulator-visible symptom: stale reads / overwritten words when
//   one clock is more than about twice as fast as the other (the early
//   announcement has to beat the source's own clock edge), and none otherwise.


`default_nettype none

module broken_sync_cdc #(
    parameter int unsigned DATA_WIDTH  = 32,
    parameter int unsigned ADDR_WIDTH  = 4,
    parameter int unsigned SYNC_STAGES = 2,  // accepted for port compatibility; IGNORED (1 stage)
    parameter int unsigned EN_LEVEL    = 0
) (
    input  wire logic                  wclk,
    input  wire logic                  wrst_n,
    input  wire logic                  winc,
    input  wire logic [DATA_WIDTH-1:0] wdata,
    output      logic                  wfull,
    output      logic [  ADDR_WIDTH:0] wr_level,

    input  wire logic                  rclk,
    input  wire logic                  rrst_n,
    input  wire logic                  rinc,
    output      logic [DATA_WIDTH-1:0] rdata,
    output      logic                  rempty,
    output      logic [  ADDR_WIDTH:0] rd_level
);

  localparam int unsigned PW = ADDR_WIDTH + 1;

  logic [ADDR_WIDTH:0] wptr_bin, wptr_bin_next, wptr_gray_next, wptr_gray_skewed, wptr_gray_sync;
  logic [ADDR_WIDTH:0] rptr_bin, rptr_bin_next, rptr_gray_next, rptr_gray_skewed, rptr_gray_sync;
  logic wfull_val;

  // ---------------------------------------------------------------- write side
  assign wptr_bin_next  = wptr_bin + PW'(winc && !wfull);
  assign wptr_gray_next = PW'(gray_pkg::bin2gray(gray_pkg::MAX_W'(wptr_bin_next)));

  generate
    if (ADDR_WIDTH == 1) begin : gen_full_w1
      assign wfull_val = (wptr_gray_next == ~rptr_gray_sync[1:0]);
    end else begin : gen_full_wn
      assign wfull_val = (wptr_gray_next == {~rptr_gray_sync[ADDR_WIDTH:ADDR_WIDTH-1],
                                             rptr_gray_sync[ADDR_WIDTH-2:0]});
    end
  endgenerate

  always_ff @(posedge wclk or negedge wrst_n)
    if (!wrst_n) begin
      wptr_bin <= '0;
      wfull    <= 1'b0;
    end else begin
      wptr_bin <= wptr_bin_next;
      wfull    <= wfull_val;
    end

  // ----------------------------------------------------------------- read side
  assign rptr_bin_next  = rptr_bin + PW'(rinc && !rempty);
  assign rptr_gray_next = PW'(gray_pkg::bin2gray(gray_pkg::MAX_W'(rptr_bin_next)));

  always_ff @(posedge rclk or negedge rrst_n)
    if (!rrst_n) begin
      rptr_bin <= '0;
      rempty   <= 1'b1;
    end else begin
      rptr_bin <= rptr_bin_next;
      rempty   <= (rptr_gray_next == wptr_gray_sync);
    end

  // ------------------------------------------- crossings (THE DEFECTS)
  // Mistake 1: combinational source (the *_next values). Mistake 2: one flop.
  cdc_skew_model #(.W(PW), .NAME("w2r_gray_next")) u_skew_w2r (
      .din(wptr_gray_next), .dout(wptr_gray_skewed));
  cdc_skew_model #(.W(PW), .NAME("r2w_gray_next")) u_skew_r2w (
      .din(rptr_gray_next), .dout(rptr_gray_skewed));

  (*ASYNC_REG = "TRUE" *)
  logic [ADDR_WIDTH:0] w2r_q;
  (*ASYNC_REG = "TRUE" *)
  logic [ADDR_WIDTH:0] r2w_q;

  always_ff @(posedge rclk or negedge rrst_n)
    if (!rrst_n) w2r_q <= '0;
    else w2r_q <= wptr_gray_skewed;

  always_ff @(posedge wclk or negedge wrst_n)
    if (!wrst_n) r2w_q <= '0;
    else r2w_q <= rptr_gray_skewed;

  assign wptr_gray_sync = w2r_q;
  assign rptr_gray_sync = r2w_q;

  // ------------------------------------------------------------------- storage
  fifo_mem #(.DATA_WIDTH(DATA_WIDTH), .ADDR_WIDTH(ADDR_WIDTH)) u_fifo_mem (
      .wclk (wclk),
      .winc (winc),
      .wfull(wfull),
      .waddr(wptr_bin[ADDR_WIDTH-1:0]),
      .wdata(wdata),
      .raddr(rptr_bin[ADDR_WIDTH-1:0]),
      .rdata(rdata)
  );

  // ------------------------------------------------------------------- levels
  generate
    if (EN_LEVEL == 1) begin : gen_level
      assign wr_level = wptr_bin - PW'(gray_pkg::gray2bin(gray_pkg::MAX_W'(rptr_gray_sync)));
      assign rd_level = PW'(gray_pkg::gray2bin(gray_pkg::MAX_W'(wptr_gray_sync))) - rptr_bin;
    end else begin : gen_no_level
      assign wr_level = '0;
      assign rd_level = '0;
    end
  endgenerate

  // SYNC_STAGES is deliberately unused (the defect)
  /* verilator lint_off UNUSEDPARAM */
  localparam int unsigned UNUSED_SYNC_STAGES = SYNC_STAGES;
  /* verilator lint_on UNUSEDPARAM */

endmodule

`default_nettype wire
