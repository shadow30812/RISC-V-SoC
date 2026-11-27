// Package containing verification transaction definitions, operational enums,
// and metric tracking data structures for the asynchronous FIFO

`default_nettype none

`ifndef FIFO_TYPES_PKG_SV
`define FIFO_TYPES_PKG_SV

// Logging macros (simulation only). FIFO_ERR does not stop the run: the
// scoreboard counts errors and the JSON summary reports PASS/FAIL.
`define FIFO_INFO(MSG) $display("[%0t] INFO  %s", $realtime, MSG)
`define FIFO_ERR(MSG) $display("[%0t] ERROR %s", $realtime, MSG)

package fifo_types_pkg;

  // Widest data word the harness carries. The DUT's DATA_WIDTH is a slice of
  // it; classes stay unparameterized (one compiled harness per DUT config).
  localparam int unsigned MAX_DW = 128;
  typedef logic [MAX_DW-1:0] word_t;

  // Operational transaction type
  typedef enum logic [1:0] {
    OP_IDLE  = 2'b00,
    OP_WRITE = 2'b01,
    OP_READ  = 2'b10
  } fifo_op_e;

  // Traffic profiles (§4 of the plan; 9 = clock sweep is the regression matrix)
  typedef enum int unsigned {
    PROF_BURST        = 1,   // random-length full-rate bursts on both sides
    PROF_ALTERNATE    = 2,   // winc = rinc = 1 every cycle (steady state)
    PROF_WRITE_HEAVY  = 3,   // sustained full backpressure, near-full operation
    PROF_READ_HEAVY   = 4,   // sustained empty backpressure, near-empty operation
    PROF_BALANCED     = 5,   // balanced random traffic
    PROF_LONG_IDLE    = 6,   // short bursts separated by long idle periods
    PROF_FILL_DRAIN   = 7,   // fill to full, hold, drain to empty, repeat
    PROF_RANDOM_RESET = 8,   // random segments of all of the above + random resets
    PROF_MIX          = 10,  // segments cycling through profiles 1..7
    PROF_LATENCY      = 20,  // isolated words / single frees: flag latency profile
    PROF_THROUGHPUT   = 21   // winc = rinc = 1, measure sustained rate
  } profile_e;

  function automatic string profile_name(profile_e p);
    case (p)
      PROF_BURST:        return "burst";
      PROF_ALTERNATE:    return "alternate";
      PROF_WRITE_HEAVY:  return "write_heavy";
      PROF_READ_HEAVY:   return "read_heavy";
      PROF_BALANCED:     return "balanced";
      PROF_LONG_IDLE:    return "long_idle";
      PROF_FILL_DRAIN:   return "fill_drain";
      PROF_RANDOM_RESET: return "random_reset";
      PROF_MIX:          return "mix";
      PROF_LATENCY:      return "latency";
      PROF_THROUGHPUT:   return "throughput";
      default:           return "unknown";
    endcase
  endfunction

  // Device under test variants (DUT_KIND parameter of tb_async_fifo)
  typedef enum int unsigned {
    DUT_ASYNC_FIFO    = 0,  // rtl/async_fifo.sv
    DUT_AXIS          = 1,  // rtl/axis_async_fifo.sv (AXI4-Stream rules enforced)
    DUT_SKEWED_GRAY   = 2,  // fault_injection control: correct Gray design + skew model
    DUT_BROKEN_BINARY = 3,  // fault_injection/broken_binary_cdc.sv
    DUT_BROKEN_SYNC   = 4   // fault_injection/broken_sync_cdc.sv
  } dut_kind_e;

  function automatic string dut_name(dut_kind_e d);
    case (d)
      DUT_ASYNC_FIFO:    return "async_fifo";
      DUT_AXIS:          return "axis_async_fifo";
      DUT_SKEWED_GRAY:   return "skewed_gray_cdc";
      DUT_BROKEN_BINARY: return "broken_binary_cdc";
      DUT_BROKEN_SYNC:   return "broken_sync_cdc";
      default:           return "unknown";
    endcase
  endfunction

  // Run configuration (filled from plusargs by the testbench)
  typedef struct {
    int unsigned seed;
    profile_e    profile;
    int unsigned target_writes;  // accepted writes before the drain phase
    int unsigned wper_ps;        // nominal write-clock period
    int unsigned rper_ps;        // nominal read-clock period
    int unsigned jitter_ppm;     // per-half-period jitter, parts per million of the period
    int unsigned depth;
    int unsigned data_width;
  } run_cfg_t;

  // Scoreboard counters (§4 "Scoreboard counters")
  typedef struct {
    longint unsigned wr_attempted;
    longint unsigned wr_accepted;
    longint unsigned wr_rejected_full;
    longint unsigned rd_attempted;
    longint unsigned rd_accepted;
    longint unsigned rd_rejected_empty;
    longint unsigned compared;
    longint unsigned mismatches;
    longint unsigned overflows;      // write accepted with model occupancy == depth
    longint unsigned underflows;     // read accepted with model occupancy == 0
    longint unsigned flushed;        // words discarded by a reset
    longint unsigned missing;        // words written but never read at end of run
    int unsigned     occ_max;
    int unsigned     occ_min;        // minimum after the first write
    int unsigned     resets;
  } sb_counts_t;

  // First failure snapshot (fault experiments)
  typedef struct {
    bit          valid;
    realtime     t;
    string       kind;
    word_t       expected;
    word_t       actual;
    longint unsigned wr_index;       // ordinal of the expected word
    longint unsigned rd_index;
  } failure_t;

endpackage : fifo_types_pkg

`endif

`default_nettype wire
