// sva_pkg.sv -- shared failure counter for the protocol and design checkers.
//
// Every checker increments fail_count (and prints a message) instead of
// stopping the simulation, so a regression run reports the total number of
// assertion failures in its JSON summary.  Testbenches read fail_count at
// the end of the run; a non-zero value fails the test.

package sva_pkg;
  int unsigned fail_count = 0;
  int unsigned max_print  = 20;

  function automatic void report(string who, string what);
    fail_count++;
    if (fail_count <= max_print)
      $display("[%0t] SVA FAIL %s: %s", $time, who, what);
  endfunction
endpackage : sva_pkg
