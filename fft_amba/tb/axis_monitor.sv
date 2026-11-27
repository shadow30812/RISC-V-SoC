// axis_monitor.sv -- AXI4-Stream slave BFM + beat capture.
//
// Drives TREADY high with probability p_ready % each cycle (random
// backpressure) and records every accepted beat with its cycle number into
// a queue that the scoreboard consumes.  Also records the cycle at which
// TVALID first rose for each output frame (for latency measurement).

module axis_monitor #(
  parameter int W = 32
) (
  axis_if.slave bus
);
  tb_pkg::obs_t    q[$];
  longint unsigned rs = 1;
  int unsigned     p_ready = 100;
  longint unsigned beats = 0;
  longint unsigned cycle = 0;
  longint unsigned first_hs_cycle = 0, last_hs_cycle = 0;
  // cycle at which the first beat of each output frame became valid
  longint unsigned frame_valid_cycle[$];
  bit              in_frame = 1'b0;       // between first and last beat of a frame
  bit              seen_valid = 1'b0;

  initial bus.tready = 1'b0;

  function automatic void configure(longint unsigned seed, int unsigned pr);
    rs = tb_pkg::rng_seed(seed, 202);
    p_ready = pr;
  endfunction

  // Forget frame-boundary state (after a datapath reset).
  function automatic void resync();
    in_frame = 1'b0;
    seen_valid = 1'b0;
  endfunction

  always @(posedge bus.clk) cycle <= cycle + 1;

  initial begin
    forever begin
      @(negedge bus.clk);
      bus.tready = tb_pkg::rng_chance(rs, p_ready);
      #1;
      if (bus.tvalid && !in_frame && !seen_valid) begin
        frame_valid_cycle.push_back(cycle);
        seen_valid = 1'b1;
      end
      if (bus.tvalid && bus.tready) begin
        tb_pkg::obs_t o;
        o.data  = 64'(bus.tdata);
        o.last  = bus.tlast;
        o.cycle = cycle + 1;              // handshake edge
        q.push_back(o);
        if (beats == 0) first_hs_cycle = o.cycle;
        beats++;
        last_hs_cycle = o.cycle;
        in_frame   = !bus.tlast;
        seen_valid = !bus.tlast;
      end
    end
  end
endmodule : axis_monitor
