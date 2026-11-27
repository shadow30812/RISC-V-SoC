// axis_if.sv -- AXI4-Stream signal bundle with master/slave/monitor views.
//
// The synthesizable top (fft_top) keeps flat AMBA-named ports, because
// Project 3 instantiates it by those names and because interface ports are
// handled unevenly by synthesis tools.  The testbench components (driver,
// monitor) use this interface.

`default_nettype none

interface axis_if #(
  parameter int W = 32
) (
  input wire logic clk
);
  logic         tvalid;
  logic         tready;
  logic [W-1:0] tdata;
  logic         tlast;

  modport master  (input clk, output tvalid, output tdata, output tlast, input  tready);
  modport slave   (input clk, input  tvalid, input  tdata, input  tlast, output tready);
  modport monitor (input clk, input  tvalid, input  tdata, input  tlast, input  tready);
endinterface : axis_if

`default_nettype wire
