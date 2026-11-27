// axis_driver.sv -- AXI4-Stream master BFM (queue driven).
//
// The testbench pushes beats with push(); the driver presents them in
// order.  Each cycle in which no beat is presented, the next one is offered
// with probability p_valid %.  Once TVALID is high the payload is held
// until the handshake (AXI4-Stream rule), and back-to-back beats are
// presented with no gap, so p_valid = 100 streams one beat per cycle.
//
// Frame gating: a beat tagged as the first beat of frame f is not offered
// while allowed_frame < f.  The testbench uses this to make sure a SCALE
// write intended for frame f has completed before f's first beat enters.
//
// Timing: drive at negedge, sample TREADY 1 time unit later; the handshake
// happens at the following posedge.

module axis_driver #(
  parameter int W = 32
) (
  axis_if.master bus
);
  tb_pkg::beat_t   q[$];
  longint unsigned rs = 1;
  int unsigned     p_valid = 100;
  int              allowed_frame = 0;
  bit              pause = 1'b0;           // stop offering new beats
  bit              withdraw_req = 1'b0;    // drop the presented beat (reset only)
  // statistics
  longint unsigned beats = 0;
  longint unsigned first_hs_cycle = 0, last_hs_cycle = 0;
  int              last_frame_started = -1;
  longint unsigned cycle = 0;
  // per-frame first-beat acceptance cycle (index = frame)
  longint unsigned sof_cycle[int];

  bit hs_pending = 1'b0;
  tb_pkg::beat_t cur;

  initial begin
    bus.tvalid = 1'b0;
    bus.tdata  = '0;
    bus.tlast  = 1'b0;
  end

  function automatic void configure(longint unsigned seed, int unsigned pv);
    rs = tb_pkg::rng_seed(seed, 101);
    p_valid = pv;
  endfunction

  function automatic void push(logic [W-1:0] data, logic last, logic sof, int frame);
    tb_pkg::beat_t b;
    b.data = 64'(data); b.last = last; b.sof = sof; b.frame = frame;
    q.push_back(b);
  endfunction

  function automatic int pending();
    return q.size() + (bus.tvalid ? 1 : 0);
  endfunction

  always @(posedge bus.clk) cycle <= cycle + 1;

  initial begin
    forever begin
      @(negedge bus.clk);
      if (hs_pending) begin
        hs_pending = 1'b0;
        if (beats == 0) first_hs_cycle = cycle;
        beats++;
        last_hs_cycle = cycle;
        if (cur.sof) begin
          sof_cycle[cur.frame] = cycle;
          last_frame_started = cur.frame;
        end
        bus.tvalid = 1'b0;
        bus.tlast  = 1'b0;
      end
      if (withdraw_req) begin
        bus.tvalid   = 1'b0;
        bus.tlast    = 1'b0;
        withdraw_req = 1'b0;
      end
      if (!bus.tvalid && !pause && q.size() > 0 &&
          !(q[0].sof && q[0].frame > allowed_frame) &&
          tb_pkg::rng_chance(rs, p_valid)) begin
        cur        = q.pop_front();
        bus.tdata  = cur.data[W-1:0];
        bus.tlast  = cur.last;
        bus.tvalid = 1'b1;
      end
      #1;
      if (bus.tvalid && bus.tready) hs_pending = 1'b1;
    end
  end
endmodule : axis_driver
