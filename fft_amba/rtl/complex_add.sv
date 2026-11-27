// complex_add.sv -- radix-2 butterfly adder.
//
//   sum = a + b,  dif = a - b   (complex, component-wise)
//
// Inputs are W-bit signed; outputs are W+1 bits, which hold every possible
// result exactly (range of a +/- b is [-2^W, 2^W - 1]).  Purely
// combinational; the stage registers around it.

`default_nettype none

module complex_add #(
  parameter int W = 17
) (
  input  wire logic signed [W-1:0] a_re,
  input  wire logic signed [W-1:0] a_im,
  input  wire logic signed [W-1:0] b_re,
  input  wire logic signed [W-1:0] b_im,
  output logic signed [W:0]        sum_re,
  output logic signed [W:0]        sum_im,
  output logic signed [W:0]        dif_re,
  output logic signed [W:0]        dif_im
);
  logic signed [W:0] are, aim, bre, bim;
  assign are = {a_re[W-1], a_re};
  assign aim = {a_im[W-1], a_im};
  assign bre = {b_re[W-1], b_re};
  assign bim = {b_im[W-1], b_im};

  assign sum_re = are + bre;
  assign sum_im = aim + bim;
  assign dif_re = are - bre;
  assign dif_im = aim - bim;
endmodule : complex_add

`default_nettype wire
