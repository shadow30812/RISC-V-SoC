// Project 7, Phase 0: minimal reproducer of an xsim 2026.1 kernel crash.
//
// covergroup/cross get_coverage(covered, total) with AUTOMATIC actual arguments
// (locals of a class task) stops the simulator with "FATAL_ERROR: Vivado
// Simulator kernel has discovered an exceptional condition". The same call with
// static variables or class members works. scripts/run_qual.py runs this file and
// records whether the crash still happens (so a future Vivado can be re-checked).
// Prints "COV member <c>/<t>" (expected 2/4) before the crashing call.
`timescale 1ns/1ps
class cov_c;
    bit a; bit [3:0] b;
    covergroup cg;
        ca : coverpoint a;
        cb : coverpoint b { bins z = {0}; bins f = {4}; }
        x  : cross ca, cb;
    endgroup
    function new(); cg = new(); endfunction
endclass

class cov_user;
    int mc, mt;
    task automatic with_members(cov_c c);
        void'(c.cg.x.get_coverage(mc, mt));
        $display("COV member %0d/%0d", mc, mt);
    endtask
    task automatic with_locals(cov_c c);
        int lc, lt;
        void'(c.cg.x.get_coverage(lc, lt));
        $display("COV local %0d/%0d", lc, lt);
    endtask
endclass

module cov_auto_crash;
    initial begin
        cov_c c = new();
        cov_user u = new();
        c.a = 0; c.b = 0; c.cg.sample();
        c.a = 1; c.b = 4; c.cg.sample();
        u.with_members(c);
        u.with_locals(c);
        $display("COV END");
        $finish;
    end
endmodule
