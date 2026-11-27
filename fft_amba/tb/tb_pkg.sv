// tb_pkg.sv -- testbench utilities.
//
// Randomness uses an explicit xorshift64* generator per component instead
// of the simulator's $urandom, so a seed reproduces a run bit-for-bit on any
// simulator (the regression records the seed of every run).
//
// Timing discipline used by every driver/monitor: the DUT acts on posedge;
// testbench components drive and sample at negedge (+1 time unit settle),
// so there are no races between testbench processes and DUT flops.

package tb_pkg;
  // Beat containers shared by the BFMs (data zero-extended to 64 bits).
  typedef struct {
    logic [63:0] data;
    logic        last;
    logic        sof;
    int          frame;
  } beat_t;

  typedef struct {
    logic [63:0]     data;
    logic            last;
    longint unsigned cycle;
  } obs_t;

  function automatic longint unsigned rng_seed(input longint unsigned seed,
                                               input longint unsigned stream);
    longint unsigned s;
    s = seed * 64'h9E3779B97F4A7C15 + stream * 64'hBF58476D1CE4E5B9 + 64'h1234567;
    if (s == 0) s = 64'h1;
    return s;
  endfunction

  function automatic longint unsigned rng_next(inout longint unsigned s);
    s ^= s >> 12;
    s ^= s << 25;
    s ^= s >> 27;
    return s * 64'h2545F4914F6CDD1D;
  endfunction

  // uniform in [lo, hi]
  function automatic int unsigned rng_range(inout longint unsigned s,
                                            input int unsigned lo, input int unsigned hi);
    longint unsigned r;
    r = rng_next(s);
    return lo + int'((r >> 11) % longint'(hi - lo + 1));
  endfunction

  // 1 with probability pct/100
  function automatic bit rng_chance(inout longint unsigned s, input int unsigned pct);
    if (pct >= 100) return 1'b1;
    if (pct == 0)   return 1'b0;
    return rng_range(s, 0, 99) < pct;
  endfunction

  function automatic string hex32(input logic [31:0] v);
    return $sformatf("0x%08x", v);
  endfunction
endpackage : tb_pkg
