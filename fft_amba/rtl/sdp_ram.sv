// sdp_ram.sv -- simple dual-port RAM, one write port, one synchronous read
// port, single clock, no reset (inference template).
//
// Read-during-write to the same address returns the OLD contents (the read
// uses the value before the non-blocking write).  The FFT never relies on
// this: every user proves that it never reads and writes one address on
// the same edge (see fft_stage.sv and reorder_buffer.sv), so the template
// is safe on BRAM, LUTRAM or an ASIC register file whatever their
// collision mode.
//
// STYLE selects the implementation hint: 0 = tool's choice, 1 = block RAM,
// 2 = distributed (LUT) RAM.  (A literal attribute per branch, because not
// every tool accepts a parameter-valued attribute.)

`default_nettype none

module sdp_ram #(
  parameter int    DEPTH     = 16,
  parameter int    WIDTH     = 32,
  parameter int    STYLE     = 0
) (
  input  wire logic                      clk,
  input  wire logic                      we,
  input  wire logic [$clog2(DEPTH)-1:0]  waddr,
  input  wire logic [WIDTH-1:0]          wdata,
  input  wire logic                      re,
  input  wire logic [$clog2(DEPTH)-1:0]  raddr,
  output logic      [WIDTH-1:0]          rdata
);
  if (DEPTH < 2 || (1 << $clog2(DEPTH)) != DEPTH) begin : g_bad
    $error("sdp_ram: DEPTH=%0d must be a power of two >= 2", DEPTH);
  end

  if (STYLE == 1) begin : g_block
    (* ram_style = "block" *) logic [WIDTH-1:0] mem [0:DEPTH-1];
    always_ff @(posedge clk) begin
      if (we) mem[waddr] <= wdata;
      if (re) rdata <= mem[raddr];
    end
  end else if (STYLE == 2) begin : g_dist
    (* ram_style = "distributed" *) logic [WIDTH-1:0] mem [0:DEPTH-1];
    always_ff @(posedge clk) begin
      if (we) mem[waddr] <= wdata;
      if (re) rdata <= mem[raddr];
    end
  end else begin : g_auto
    logic [WIDTH-1:0] mem [0:DEPTH-1];
    always_ff @(posedge clk) begin
      if (we) mem[waddr] <= wdata;
      if (re) rdata <= mem[raddr];
    end
  end
endmodule : sdp_ram

`default_nettype wire
