// cov_bins: named coverage bins that can be merged across simulation runs.
//
// Why: Vivado xsim's coverage report generator (xcrg) needs a PRO licence tier and the
// installed tier is BASIC (docs/uvm_qualification.md, xcrg), so covergroup databases cannot
// be merged or listed bin by bin. Each coverage collector therefore also counts its bins
// here: define() declares a bin (so unhit bins are known), hit() counts it, and dump()
// prints "COVBIN <group> <bin> <count>" lines that scripts/coverage_report.py merges over
// every run of a regression. The covergroup of the same collector is sampled from the
// same values, and covered() lets a test compare the two counts per run.
`ifndef COV_BINS_SVH
`define COV_BINS_SVH

class cov_bins;
    string group;
    int unsigned count[string];
    string excluded[string];        // bin -> reason, listed in the coverage report

    function new(string group);
        this.group = group;
    endfunction

    function void define(string bin);
        if (!count.exists(bin)) count[bin] = 0;
    endfunction

    function void exclude(string bin, string reason);
        define(bin);
        excluded[bin] = reason;
    endfunction

    function void hit(string bin);
        if (!count.exists(bin)) begin
            $display("COVBIN_UNDEFINED %s %s", group, bin);    // a value outside the declared bins
            count[bin] = 0;
        end
        count[bin]++;
    endfunction

    function int covered();
        int n = 0;
        foreach (count[b]) if (count[b] > 0 && !excluded.exists(b)) n++;
        return n;
    endfunction

    function int total();
        int n = 0;
        foreach (count[b]) if (!excluded.exists(b)) n++;
        return n;
    endfunction

    function void dump();
        foreach (count[b])
            $display("COVBIN %s %s %0d%s", group, b, count[b], excluded.exists(b) ? {" EXCLUDED ", excluded[b]} : "");
    endfunction
endclass

`endif
