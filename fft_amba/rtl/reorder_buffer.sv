// reorder_buffer.sv -- bit-reversed -> natural order, one N-word memory.
//
// The SDF core delivers frame slot i = X[bitrev(i)].  Natural order means
// output step m must emit arrival index pi(m) = bitrev(m).
//
// Single-buffer, in-place scheme.  Frame f is written with an address map
// a_f (arrival index n -> address) and read with r_f(m) = a_f(pi(m)).  The
// next frame is written into the slots in the order they are freed:
// a_(f+1)(n) = r_f(n).  Because bitrev is an involution, a_f alternates
// between identity and bitrev, so one bit (wr_mode) describes it, and the
// reader's map is r_f(m) = (a_f == id) ? bitrev(m) : m.
//
// Handshake rules (no address is ever read and written on the same edge,
// so the RAM's collision mode is irrelevant):
//   ahead = 0: writer and reader are on the same frame.  Writes are free;
//              read step m waits until arrival pi(m) has been written
//              (bitrev(rd_cnt) < wr_cnt).
//   ahead = 1: writer is on the next frame.  Reads are free (frame
//              complete); write step n waits until read step n has
//              happened (rd_cnt > wr_cnt).
// The writer completing a frame sets ahead (only possible with ahead = 0);
// the reader completing a frame clears it (only possible with ahead = 1).
// In steady state the reader runs a few steps ahead of the writer and
// neither side stalls (measured: docs/results.md, throughput).
//
// Read port: synchronous RAM read into the output register; out_valid/
// out_data/out_last form a standard valid/ready output with one entry.

`default_nettype none

module reorder_buffer #(
  parameter int LOG2_N = 8,
  parameter int W      = 40
) (
  input  wire logic           clk,
  input  wire logic           rst_n,
  input  wire logic           clr,
  input  wire logic           in_valid,
  output logic                in_ready,
  input  wire logic [W-1:0]   in_data,
  output logic                out_valid,
  input  wire logic           out_ready,
  output logic [W-1:0]        out_data,
  output logic                out_last
);
  localparam int N = 1 << LOG2_N;

  function automatic logic [LOG2_N-1:0] bitrev(input logic [LOG2_N-1:0] v);
    logic [LOG2_N-1:0] r;
    for (int i = 0; i < LOG2_N; i++) r[i] = v[LOG2_N-1-i];
    return r;
  endfunction

  logic [LOG2_N-1:0] wr_cnt, rd_cnt;
  logic              wr_mode;        // 0: identity map, 1: bitrev map
  logic              ahead;
  logic              rd_mode;

  assign rd_mode = wr_mode ^ ahead;  // reader's frame map

  logic              wr_en, rd_en, can_read;
  logic [LOG2_N-1:0] waddr, raddr;

  assign in_ready = ahead ? (rd_cnt > wr_cnt) : 1'b1;
  assign wr_en    = in_valid && in_ready;
  assign waddr    = wr_mode ? bitrev(wr_cnt) : wr_cnt;

  assign can_read = ahead ? 1'b1 : (bitrev(rd_cnt) < wr_cnt);
  assign rd_en    = can_read && (!out_valid || out_ready);
  assign raddr    = rd_mode ? rd_cnt : bitrev(rd_cnt);

  logic wr_done, rd_done;
  assign wr_done = wr_en && (wr_cnt == LOG2_N'(N - 1));
  assign rd_done = rd_en && (rd_cnt == LOG2_N'(N - 1));

  always_ff @(posedge clk) begin
    if (!rst_n || clr) begin
      wr_cnt    <= '0;
      rd_cnt    <= '0;
      wr_mode   <= 1'b0;
      ahead     <= 1'b0;
      out_valid <= 1'b0;
      out_last  <= 1'b0;
    end else begin
      if (wr_en) wr_cnt <= wr_cnt + 1'b1;
      if (wr_done) wr_mode <= !wr_mode;
      if (rd_en) begin
        rd_cnt   <= rd_cnt + 1'b1;
        out_last <= (rd_cnt == LOG2_N'(N - 1));
      end
      if (wr_done)      ahead <= 1'b1;
      else if (rd_done) ahead <= 1'b0;
      if (rd_en)          out_valid <= 1'b1;
      else if (out_ready) out_valid <= 1'b0;
    end
  end

  sdp_ram #(.DEPTH(N), .WIDTH(W)) u_mem (
    .clk   (clk),
    .we    (wr_en),
    .waddr (waddr),
    .wdata (in_data),
    .re    (rd_en),
    .raddr (raddr),
    .rdata (out_data)
  );
endmodule : reorder_buffer

`default_nettype wire
