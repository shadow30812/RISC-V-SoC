// Package containing the class-based ("UVM-lite") verification components of
// the async FIFO harness: traffic shaper (generator), write/read drivers,
// write/read monitors, golden-queue scoreboard and functional coverage.
//
// No proprietary library. Randomization uses the per-process $urandom
// generators, seeded by the simulator seed (+verilator+seed+N): constrained
// randomize() works in Verilator 5.030 only through an external SMT solver
// (one solver round trip per call) and ignores `dist`, which is far too slow
// for a million transactions; every decision here is a simple range draw, so
// nothing is lost.
//
// Sampling convention (the clocking-block discipline, written out by hand):
// monitors and drivers wake on the clock edge and SAMPLE there, before the
// DUT's updates of that edge land, so they see exactly what the DUT's flops
// sampled. Drivers then DRIVE DRIVE_SKEW (0.1 ps) after the edge with blocking
// assignments, so a stimulus change never coincides with an active edge.
// Driving with a non-blocking assignment at the edge itself is not enough
// under Verilator 5.030: a timing coroutine's NBA can commit before the
// always_ff of the same edge evaluates (found by a_wptr_advance; see
// docs/bug_postmortem.md, harness bug H2).

`timescale 1ns / 100fs
`default_nettype none

package fifo_agent_pkg;

  import fifo_types_pkg::*;

  // Output skew of every driver after its clock edge
  localparam realtime DRIVE_SKEW = 0.1ps;

  // ======================================================================
  // traffic_shaper -- decides, per clock cycle, whether each side requests a
  // transfer. Shared by both drivers so phase-coordinated profiles (fill /
  // hold / drain) can be expressed; each side advances its own state only
  // from its own clock's calls.
  // ======================================================================
  class traffic_shaper;
    profile_e    top_prof;   // profile requested for the run
    profile_e    cur;        // profile of the current segment
    int unsigned depth;

    // per-side burst state
    int unsigned w_left, r_left;     // cycles left in the current on/off period
    bit          w_on, r_on;

    // fill/drain phase (0 fill, 1 hold-full, 2 drain, 3 hold-empty)
    int unsigned fd_phase;
    int unsigned fd_hold;

    // segments (MIX / RANDOM_RESET), counted in write-clock cycles
    int unsigned seg_left;
    int unsigned seg_index;

    // end-of-run overrides
    bit stop_writes;
    bit force_reads;

    function new(profile_e p, int unsigned depth);
      this.top_prof    = p;
      this.depth       = depth;
      this.stop_writes = 0;
      this.force_reads = 0;
      this.seg_index   = 0;
      this.seg_left    = 0;
      if (p == PROF_MIX || p == PROF_RANDOM_RESET) this.cur = PROF_BURST;
      else this.cur = p;
      reset_state();
    endfunction

    function void reset_state();
      w_left   = 0;
      r_left   = 0;
      w_on     = 0;
      r_on     = 0;
      fd_phase = 0;
      fd_hold  = 0;
    endfunction

    static function bit chance(int unsigned pct);
      return ($urandom_range(99, 0) < pct);
    endfunction

    // Next segment for the composite profiles
    function void next_segment();
      seg_left = $urandom_range(400 + 8 * depth, 100 + 2 * depth);
      if (top_prof == PROF_MIX) begin
        cur = profile_e'(1 + (seg_index % 7));
        seg_index++;
      end else begin
        cur = profile_e'($urandom_range(7, 1));
      end
      reset_state();
    endfunction

    // On/off burst helper: returns the enable for this cycle
    static function bit burst(ref int unsigned left, ref bit on, input int unsigned on_max,
                              input int unsigned off_min, input int unsigned off_max);
      // An off period may be drawn with length 0 (no gap): keep toggling until
      // a non-empty period is drawn (on periods are >= 1, so this terminates)
      while (left == 0) begin
        on   = !on;
        left = on ? $urandom_range(on_max, 1) : $urandom_range(off_max, off_min);
      end
      left--;
      return on;
    endfunction

    // Write-side request for the next wclk cycle; wfull is the flag the DUT
    // presented at this edge.
    function bit next_wr(bit wfull);
      if (top_prof == PROF_MIX || top_prof == PROF_RANDOM_RESET) begin
        if (seg_left == 0) next_segment();
        seg_left--;
      end
      if (stop_writes) return 0;
      case (cur)
        PROF_BURST:       return burst(w_left, w_on, 2 * depth, 0, depth);
        PROF_ALTERNATE:   return 1;
        PROF_WRITE_HEAVY: return chance(95);
        PROF_READ_HEAVY:  return chance(20);
        PROF_BALANCED:    return chance(60);
        PROF_LONG_IDLE:   return burst(w_left, w_on, depth, 200, 1000);
        PROF_FILL_DRAIN: begin
          if (fd_phase == 0) begin
            if (wfull) begin
              fd_phase = 1;
              fd_hold  = $urandom_range(50, 0);
              return 0;
            end
            return 1;
          end
          if (fd_phase == 1) begin
            if (fd_hold == 0) fd_phase = 2;
            else fd_hold--;
          end
          return 0;
        end
        PROF_THROUGHPUT:  return 1;
        default:          return chance(50);
      endcase
    endfunction

    // Read-side request for the next rclk cycle; rempty is the flag the DUT
    // presented at this edge.
    function bit next_rd(bit rempty);
      if (force_reads) return 1;
      case (cur)
        PROF_BURST:       return burst(r_left, r_on, 2 * depth, 0, depth);
        PROF_ALTERNATE:   return 1;
        PROF_WRITE_HEAVY: return chance(20);
        PROF_READ_HEAVY:  return chance(95);
        PROF_BALANCED:    return chance(60);
        PROF_LONG_IDLE:   return burst(r_left, r_on, depth, 200, 1000);
        PROF_FILL_DRAIN: begin
          if (fd_phase == 2) begin
            if (rempty) begin
              fd_phase = 3;
              fd_hold  = $urandom_range(50, 0);
              return 0;
            end
            return 1;
          end
          if (fd_phase == 3) begin
            if (fd_hold == 0) fd_phase = 0;
            else fd_hold--;
          end
          return 0;
        end
        PROF_THROUGHPUT:  return 1;
        default:          return chance(50);
      endcase
    endfunction
  endclass : traffic_shaper


  // ======================================================================
  // Random data word, masked to the DUT width
  // ======================================================================
  function automatic word_t rand_word(word_t mask);
    word_t w;
    for (int unsigned i = 0; i < MAX_DW / 32; i++) w[32*i+:32] = $urandom;
    return w & mask;
  endfunction


  // ======================================================================
  // wr_driver -- drives winc / wdata on the write clock
  //   axis_rules = 1: an un-accepted request (winc && wfull) is held with the
  //   same data until accepted (AXI4-Stream TVALID/TDATA rule). Otherwise the
  //   driver may withdraw or change a rejected request, which a raw FIFO
  //   write port allows.
  //   wdata is re-randomized on idle cycles too, so a write that the DUT
  //   wrongly performs (or a missing write enable) shows up as bad data.
  // ======================================================================
  class wr_driver;
    virtual fifo_wr_if vif;
    traffic_shaper     sh;
    word_t             mask;
    bit                axis_rules;

    function new(virtual fifo_wr_if vif, traffic_shaper sh, word_t mask, bit axis_rules);
      this.vif        = vif;
      this.sh         = sh;
      this.mask       = mask;
      this.axis_rules = axis_rules;
    endfunction

    task run();
      bit en, hold, full;
      vif.winc  = 1'b0;
      vif.wdata = '0;
      forever begin
        @(posedge vif.wclk);
        // sample at the edge
        full = vif.wfull;
        hold = axis_rules && vif.wrst_n && vif.winc && full;
        // drive after the edge
        #(DRIVE_SKEW);
        if (hold) begin
          // AXI4-Stream: keep TVALID and TDATA until accepted. The shaper still
          // observes the flag (its fill/drain phases advance on wfull), but its
          // decision is overridden by the protocol (docs/bug_postmortem.md, H5)
          void'(sh.next_wr(full));
          continue;
        end
        en        = sh.next_wr(full);
        vif.winc  = en;
        vif.wdata = rand_word(mask);
        // AXI4-Stream view: the MSB of the word is TLAST, which must stay low
        // while TVALID is low (axis_protocol_sva rule 4)
        if (axis_rules && !en) vif.wdata = vif.wdata & (mask >> 1);
      end
    endtask
  endclass : wr_driver


  // ======================================================================
  // rd_driver -- drives rinc on the read clock (rinc is TREADY in AXIS mode,
  // which may change freely)
  // ======================================================================
  class rd_driver;
    virtual fifo_rd_if vif;
    traffic_shaper     sh;

    function new(virtual fifo_rd_if vif, traffic_shaper sh);
      this.vif = vif;
      this.sh  = sh;
    endfunction

    task run();
      bit empty;
      vif.rinc = 1'b0;
      forever begin
        @(posedge vif.rclk);
        empty = vif.rempty;
        #(DRIVE_SKEW);
        vif.rinc = sh.next_rd(empty);
      end
    endtask
  endclass : rd_driver


  // ======================================================================
  // scoreboard -- golden queue, independent of the RTL
  //
  // Monitors post time-stamped events; the scoreboard processes them in time
  // order once no earlier event can still arrive (an event at time t is
  // processed when the next event with a later stamp is posted, or at a
  // flush). At one timestamp there is at most one write and one read, and both
  // are checked against the state left by strictly earlier events:
  //   - a read with model occupancy 0          -> underflow (illegal read)
  //   - a write with model occupancy == depth  -> overflow (illegal write)
  // and only then is the read popped and the write pushed. A same-instant
  // write therefore cannot mask an illegal read (a word cannot be read in the
  // same instant it is written: the data path is at least SYNC_STAGES edges
  // long), and a same-instant read cannot mask a write into the slot it is
  // still reading.
  // ======================================================================
  class scoreboard;
    typedef struct {
      realtime t;
      word_t   d;
    } ev_t;

    int unsigned     depth;
    realtime         min_period;  // for the "simultaneous" coverage bin
    ev_t             wq[$];
    ev_t             rq[$];
    word_t           model[$];
    sb_counts_t      c;
    failure_t        first_fail;
    longint unsigned occ_hist[];  // occupancy level histogram (0 .. depth)
    longint unsigned simultaneous;
    longint unsigned wr_since_reset;
    longint unsigned rd_since_reset;
    longint unsigned wrap_w;  // write-address wraps (every depth accepted writes)
    longint unsigned wrap_r;
    realtime         last_wr_t;
    bit              any_write;
    longint unsigned hash;  // FNV-1a over the processed transaction log
    int unsigned     max_print;
    int unsigned     printed;

    function new(int unsigned depth, realtime min_period);
      this.depth      = depth;
      this.min_period = min_period;
      this.occ_hist   = new[depth + 1];
      foreach (occ_hist[i]) occ_hist[i] = 0;
      c              = '{default: 0};
      c.occ_min      = depth;
      first_fail.valid    = 0;
      first_fail.t        = 0.0;
      first_fail.kind     = "";
      first_fail.expected = '0;
      first_fail.actual   = '0;
      first_fail.wr_index = 0;
      first_fail.rd_index = 0;
      simultaneous   = 0;
      wr_since_reset = 0;
      rd_since_reset = 0;
      wrap_w         = 0;
      wrap_r         = 0;
      last_wr_t      = -1.0e30;
      any_write      = 0;
      hash           = 64'hcbf29ce484222325;
      max_print      = 10;
      printed        = 0;
    endfunction

    function void hash_in(longint unsigned v);
      for (int i = 0; i < 8; i++) begin
        hash = hash ^ ((v >> (8 * i)) & 64'hff);
        hash = hash * 64'h100000001b3;
      end
    endfunction

    function void fail(string kind, word_t exp, word_t act, realtime t);
      if (!first_fail.valid) begin
        first_fail.valid    = 1;
        first_fail.t        = t;
        first_fail.kind     = kind;
        first_fail.expected = exp;
        first_fail.actual   = act;
        first_fail.wr_index = c.wr_accepted;
        first_fail.rd_index = c.rd_accepted;
      end
      if (printed < max_print) begin
        printed++;
        `FIFO_ERR($sformatf("scoreboard %s at %0t: expected %h actual %h (read #%0d)", kind, t, exp,
                            act, c.rd_accepted));
      end
    endfunction

    // Called by the monitors
    function void post_write(realtime t, word_t d);
      ev_t e;
      e.t = t;
      e.d = d;
      wq.push_back(e);
      drain(t, 0);
    endfunction

    function void post_read(realtime t, word_t d);
      ev_t e;
      e.t = t;
      e.d = d;
      rq.push_back(e);
      drain(t, 0);
    endfunction

    // Process every queued event with stamp < upto (<= upto if inclusive)
    function void drain(realtime upto, bit inclusive);
      forever begin
        realtime     tw, tr, t;
        int unsigned pre;
        bit          has_w, has_r;
        has_w = (wq.size() > 0);
        has_r = (rq.size() > 0);
        if (!has_w && !has_r) break;
        tw = has_w ? wq[0].t : 1.0e30;
        tr = has_r ? rq[0].t : 1.0e30;
        t  = (tw < tr) ? tw : tr;
        if (inclusive ? (t > upto) : (t >= upto)) break;
        pre = model.size();

        if (has_r && tr == t) begin
          ev_t e;
          word_t exp;
          e = rq.pop_front();
          c.rd_accepted++;
          rd_since_reset++;
          if (rd_since_reset % depth == 0) wrap_r++;
          if (e.t - last_wr_t < min_period) simultaneous++;
          hash_in(64'h2);
          hash_in(longint'(e.t * 1000.0));
          hash_in(e.d[63:0]);
          if (pre == 0) begin
            c.underflows++;
            fail("underflow (read accepted while the model is empty)", '0, e.d, e.t);
          end else begin
            exp = model.pop_front();
            c.compared++;
            if (exp !== e.d) begin
              c.mismatches++;
              fail("data mismatch", exp, e.d, e.t);
            end
          end
        end

        if (has_w && tw == t) begin
          ev_t e;
          e = wq.pop_front();
          c.wr_accepted++;
          wr_since_reset++;
          if (wr_since_reset % depth == 0) wrap_w++;
          last_wr_t = e.t;
          any_write = 1;
          hash_in(64'h1);
          hash_in(longint'(e.t * 1000.0));
          hash_in(e.d[63:0]);
          if (pre >= depth) begin
            c.overflows++;
            fail("overflow (write accepted while the model holds depth words)", '0, e.d, e.t);
          end
          model.push_back(e.d);
        end

        begin
          int unsigned occ;
          occ = model.size();
          if (occ <= depth) occ_hist[occ] = occ_hist[occ] + 1;
          if (occ > c.occ_max) c.occ_max = occ;
          if (any_write && occ < c.occ_min) c.occ_min = occ;
        end
      end
    endfunction

    // A reset discards the FIFO contents; events up to and including the reset
    // instant happened before it.
    function void on_reset(realtime t);
      drain(t, 1);
      c.flushed += model.size();
      model.delete();
      c.resets++;
      wr_since_reset = 0;
      rd_since_reset = 0;
      occ_hist[0]++;
    endfunction

    function void finish(realtime t);
      drain(t, 1);
      c.missing = model.size();
      if (c.missing != 0) fail("missing words at end of run", model[0], '0, t);
    endfunction

    function int unsigned occ_levels_hit();
      int unsigned n = 0;
      foreach (occ_hist[i]) if (occ_hist[i] != 0) n++;
      return n;
    endfunction

    function longint unsigned errors();
      return c.mismatches + c.overflows + c.underflows + c.missing;
    endfunction
  endclass : scoreboard


  // ======================================================================
  // Monitors -- observe accepted / rejected operations and flag edges
  // ======================================================================
  class wr_monitor;
    virtual fifo_wr_if vif;
    scoreboard         sb;
    word_t             mask;
    longint unsigned   full_asserted;
    longint unsigned   cycles;
    bit                last_full;

    function new(virtual fifo_wr_if vif, scoreboard sb, word_t mask);
      this.vif           = vif;
      this.sb            = sb;
      this.mask          = mask;
      this.full_asserted = 0;
      this.cycles        = 0;
      this.last_full     = 0;
    endfunction

    task run();
      forever begin
        @(posedge vif.wclk);
        cycles++;
        if (vif.wrst_n) begin
          if (vif.wfull && !last_full) full_asserted++;
          last_full = vif.wfull;
          if (vif.winc) begin
            sb.c.wr_attempted++;
            if (vif.wfull) sb.c.wr_rejected_full++;
            else sb.post_write($realtime, vif.wdata & mask);
          end
        end else last_full = 0;
      end
    endtask
  endclass : wr_monitor

  class rd_monitor;
    virtual fifo_rd_if vif;
    scoreboard         sb;
    word_t             mask;
    longint unsigned   empty_asserted;
    longint unsigned   cycles;
    bit                last_empty;

    function new(virtual fifo_rd_if vif, scoreboard sb, word_t mask);
      this.vif            = vif;
      this.sb             = sb;
      this.mask           = mask;
      this.empty_asserted = 0;
      this.cycles         = 0;
      this.last_empty     = 1;
    endfunction

    task run();
      forever begin
        @(posedge vif.rclk);
        cycles++;
        if (vif.rrst_n) begin
          if (vif.rempty && !last_empty) empty_asserted++;
          last_empty = vif.rempty;
          if (vif.rinc) begin
            sb.c.rd_attempted++;
            if (vif.rempty) sb.c.rd_rejected_empty++;
            else sb.post_read($realtime, vif.rdata & mask);
          end
        end else last_empty = 1;
      end
    endtask
  endclass : rd_monitor


  // ======================================================================
  // fifo_env -- builds and starts the components
  // ======================================================================
  class fifo_env;
    traffic_shaper sh;
    wr_driver      wdrv;
    rd_driver      rdrv;
    wr_monitor     wmon;
    rd_monitor     rmon;
    scoreboard     sb;

    function new(virtual fifo_wr_if wvif, virtual fifo_rd_if rvif, run_cfg_t cfg, bit axis_rules);
      word_t   mask;
      realtime minp;
      mask = (cfg.data_width >= MAX_DW) ? '1 : ((word_t'(1) << cfg.data_width) - 1);
      minp = ((cfg.wper_ps < cfg.rper_ps) ? cfg.wper_ps : cfg.rper_ps) / 1000.0;
      sh   = new(cfg.profile, cfg.depth);
      sb   = new(cfg.depth, minp);
      wdrv = new(wvif, sh, mask, axis_rules);
      rdrv = new(rvif, sh);
      wmon = new(wvif, sb, mask);
      rmon = new(rvif, sb, mask);
    endfunction

    task start();
      fork
        wdrv.run();
        rdrv.run();
        wmon.run();
        rmon.run();
      join_none
    endtask
  endclass : fifo_env

endpackage : fifo_agent_pkg

`default_nettype wire
