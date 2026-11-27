// Shared binary <-> Gray conversion functions for the async FIFO pointer
// engines and the exhaustive Gray tests (one definition, so the RTL and the
// tests cannot drift apart).


// Width handling
//
//   SystemVerilog package functions cannot take a width parameter, so both
//   functions operate on a fixed MAX_W-bit word. Callers zero-extend their
//   (ADDR_WIDTH+1)-bit pointer to MAX_W and truncate the result back:
//
//     g = PTR_W'(gray_pkg::bin2gray(gray_pkg::MAX_W'(b)));
//
//   Zero extension is exact for both directions:
//     bin2gray: G[i] = B[i] ^ B[i+1]; the added upper bits are 0, so G above
//               PTR_W-1 is 0 and G[PTR_W-1] = B[PTR_W-1] ^ 0 = B[PTR_W-1].
//     gray2bin: B[i] = ^G[MAX_W-1:i]; the added upper bits are 0, so they do
//               not change any reduction.
//   Synthesis propagates the constant zeros, so no logic is spent on them.


// gray2bin structure: log-depth prefix XOR
//
//   B[i] = G[MAX_W-1] ^ ... ^ G[i] is a suffix XOR. Folding in shifted copies
//   of the word with strides 1, 2, 4, ... computes every suffix in
//   ceil(log2(MAX_W)) XOR levels instead of a MAX_W-deep ripple chain:
//
//     b = g;  b ^= b >> 1;  b ^= b >> 2;  b ^= b >> 4;  ...
//
//   After the stride-s step, b[i] holds the XOR of g[i .. i+2s-1].


`default_nettype none

package gray_pkg;

  // Widest pointer supported (ADDR_WIDTH + 1 <= MAX_W, i.e. depth <= 2^31)
  localparam int unsigned MAX_W = 32;

  // Binary -> Gray: one XOR level, G = B ^ (B >> 1)
  function automatic logic [MAX_W-1:0] bin2gray(input logic [MAX_W-1:0] b);
    return b ^ (b >> 1);
  endfunction

  // Gray -> binary: log-depth suffix XOR (see header)
  function automatic logic [MAX_W-1:0] gray2bin(input logic [MAX_W-1:0] g);
    logic [MAX_W-1:0] b;
    b = g;
    for (int unsigned s = 1; s < MAX_W; s = s << 1) b = b ^ (b >> s);
    return b;
  endfunction

endpackage : gray_pkg

`default_nettype wire
