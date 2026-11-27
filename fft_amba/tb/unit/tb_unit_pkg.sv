// tb_unit_pkg.sv -- common JSON summary writer for the unit testbenches.
//
// Every unit bench ends with write_json(bench, checks, errors[, extra]);
// the file name comes from +json=<file> (default <bench>.json).  The run
// fails if errors or assertion failures are non-zero.

package tb_unit_pkg;
  function automatic void write_json(string bench, longint unsigned checks,
                                     longint unsigned errors, string extra = "");
    string path;
    int fd;
    bit pass;
    if (!$value$plusargs("json=%s", path)) path = {bench, ".json"};
    pass = (errors == 0) && (sva_pkg::fail_count == 0);
    fd = $fopen(path, "w");
    $fdisplay(fd, "{\"schema\": \"rtl-regression-v1\", \"project\": \"fft_amba\", \"bench\": \"%s\",", bench);
    $fdisplay(fd, " \"counts\": {\"checks\": %0d, \"errors\": %0d, \"assert_failures\": %0d}%s%s,",
              checks, errors, sva_pkg::fail_count, (extra != "") ? ", " : "", extra);
    $fdisplay(fd, " \"result\": \"%s\"}", pass ? "PASS" : "FAIL");
    $fclose(fd);
  endfunction
endpackage : tb_unit_pkg
