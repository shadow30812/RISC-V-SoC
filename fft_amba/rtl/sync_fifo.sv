// sync_fifo.sv -- small single-clock FIFO in flops, show-ahead read.
//
// Used for per-frame side information (the OUT_SHIFT latched at each
// frame's first sample travels to the output scaler through it).
// rd_data shows the head entry whenever !empty.  Push when full and pop
// when empty are ignored (and flagged by the bound checker); the users
// gate them so neither happens.

`default_nettype none

module sync_fifo #(
  parameter  int DEPTH = 8,               // power of two >= 2
  parameter  int W     = 4,
  localparam int AW    = $clog2(DEPTH)
) (
  input  wire logic          clk,
  input  wire logic          rst_n,
  input  wire logic          clr,
  input  wire logic          push,
  input  wire logic [W-1:0]  wr_data,
  input  wire logic          pop,
  output logic [W-1:0]       rd_data,
  output logic               full,
  output logic               empty,
  output logic [AW:0]        count
);
  if (DEPTH < 2 || (1 << AW) != DEPTH) begin : g_bad
    $error("sync_fifo: DEPTH=%0d must be a power of two >= 2", DEPTH);
  end

  logic [W-1:0]  mem [DEPTH];
  logic [AW:0]   wptr, rptr;              // one extra wrap bit

  logic do_push, do_pop;
  assign full    = (wptr[AW] != rptr[AW]) && (wptr[AW-1:0] == rptr[AW-1:0]);
  assign empty   = (wptr == rptr);
  assign count   = wptr - rptr;
  assign do_push = push && !full;
  assign do_pop  = pop && !empty;
  assign rd_data = mem[rptr[AW-1:0]];

  always_ff @(posedge clk) begin
    if (!rst_n || clr) begin
      wptr <= '0;
      rptr <= '0;
    end else begin
      if (do_push) wptr <= wptr + 1'b1;
      if (do_pop)  rptr <= rptr + 1'b1;
    end
  end

  always_ff @(posedge clk) begin
    if (do_push) mem[wptr[AW-1:0]] <= wr_data;
  end
endmodule : sync_fifo

`default_nettype wire
