// scoreboard.sv -- axis_scoreboard: bit-exact output checker.
//
// Compares every observed output beat with the expected beat from the
// Python fixed-point model, in order.  Detects corrupted samples, wrong
// ordering, dropped samples (expected beats never seen by the end of the
// run), duplicated or unexpected samples (beats beyond the expected count)
// and TLAST misplacement.  skip_to() discards the remainder of the expected
// stream up to a frame boundary after a datapath reset.

module axis_scoreboard #(
  parameter int W = 32
) ();
  longint unsigned compared = 0, mismatches = 0, unexpected = 0, last_errors = 0;
  int              idx = 0;            // next expected beat
  int              n_expected = 0;
  int              frames_done = 0;
  int unsigned     max_print = 10;
  int              fd_out = 0;         // RTL output dump (hex)

  // check one observed beat against exp[idx]
  function automatic void check(logic [W:0] exp_beat, logic [W-1:0] data, logic last);
    compared++;
    if (data !== exp_beat[W-1:0] || last !== exp_beat[W]) begin
      mismatches++;
      if (last !== exp_beat[W]) last_errors++;
      if (mismatches <= max_print)
        $display("[%0t] MISMATCH beat %0d: got data=%h last=%0b exp data=%h last=%0b",
                 $time, idx, data, last, exp_beat[W-1:0], exp_beat[W]);
    end
    if (last) frames_done++;
    idx++;
  endfunction

  function automatic void extra(logic [W-1:0] data, logic last);
    unexpected++;
    if (unexpected <= max_print)
      $display("[%0t] UNEXPECTED beat data=%h last=%0b", $time, data, last);
  endfunction

  function automatic void skip_to(int beat_index);
    if (beat_index > idx) idx = beat_index;
  endfunction

  function automatic int missing();
    return (n_expected > idx) ? (n_expected - idx) : 0;
  endfunction
endmodule : axis_scoreboard
