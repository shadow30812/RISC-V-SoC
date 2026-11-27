// sva_stats_pkg.sv -- evaluation and Gray-transition counters for the
// async FIFO checkers (simulation only).
//
// sva_pkg (shared with Projects 2 and 3) counts failures. This package adds
// the numbers the Project 1 results table reports: how many concurrent
// properties are bound, how often they were evaluated, and how many Gray
// transitions gray_chk_sva inspected. Testbenches read it at the end of a run
// and write it into the JSON summary.
//
// "Evaluation" = one property sampled on one clock edge with its reset
// deasserted (whether or not its antecedent matched). It is counted per
// property, so a checker with P properties adds P per edge.

package sva_stats_pkg;
  int unsigned      n_props            = 0;  // concurrent properties bound (all instances)
  longint unsigned  n_evals            = 0;  // property evaluations
  longint unsigned  gray_transitions   = 0;  // pointer changes inspected by gray_chk_sva
  longint unsigned  gray_src_transitions = 0;  // of which on source registers (one-bit rule)
  longint unsigned  gray_violations    = 0;  // of which illegal
  longint unsigned  gray_multistep     = 0;  // legal multi-code jumps of a synchronized copy

  function automatic void add_props(int unsigned n);
    n_props += n;
  endfunction
endpackage : sva_stats_pkg
