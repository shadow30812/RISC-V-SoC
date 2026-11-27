// Project 7, Phase 0: quality of every random source available to the testbench.
//
// For one -sv_seed, each source draws N pairs of values in 0..9:
//   urange    $urandom_range(9), twice per pair
//   umod      $urandom % 10
//   stdrand   std::randomize(x) with {x < 10;}
//   objrand   an object with `rand int unsigned x; constraint {x < 10;}`, x.randomize()
//   vip_rng   dv/common/vip_rng.sv range(0, 9)
// and reports two chi-square statistics:
//   uni   counts of the 10 values             (9 degrees of freedom, 99.9 % point 27.88)
//   pair  counts of the 100 (first, second)   (99 degrees of freedom, 99.9 % point 148.23)
// A good generator stays under the 99.9 % points on almost every seed. The pair
// test catches correlation between consecutive draws, which the uniformity test
// cannot see. It also checks vip_rng against known-answer values computed
// independently in Python (scripts/run_qual.py prints the reference).
// Output lines: "RNG <source> uni <chi2> pair <chi2>", "RNG KAT PASS|FAIL".
`timescale 1ns/1ps
`include "vip_rng.sv"

class objrand_t;
    rand int unsigned x;
    constraint c { x < 10; }
endclass

module rng_quality;
    localparam int N = 100000;

    int uni[10];
    int pr[10][10];

    function automatic void clear();
        foreach (uni[i]) uni[i] = 0;
        foreach (pr[i, j]) pr[i][j] = 0;
    endfunction

    function automatic void add(int a, int b);
        uni[a]++; uni[b]++;
        pr[a][b]++;
    endfunction

    function automatic void report(string src);
        real cu = 0, cp = 0, eu = 2.0 * N / 10, ep = N / 100.0;
        foreach (uni[i]) cu += (uni[i] - eu) ** 2 / eu;
        foreach (pr[i, j]) cp += (pr[i][j] - ep) ** 2 / ep;
        $display("RNG %-8s uni %0.1f pair %0.1f", src, cu, cp);
    endfunction

    initial begin
        int unsigned x, y;
        objrand_t o = new();
        vip_rng r;
        longint unsigned kat[3];
        int seed;

        clear();
        for (int i = 0; i < N; i++) add($urandom_range(9), $urandom_range(9));
        report("urange");

        clear();
        for (int i = 0; i < N; i++) add($urandom % 10, $urandom % 10);
        report("umod");

        clear();
        for (int i = 0; i < N; i++) begin
            void'(std::randomize(x) with { x < 10; });
            void'(std::randomize(y) with { y < 10; });
            add(x, y);
        end
        report("stdrand");

        clear();
        for (int i = 0; i < N; i++) begin
            void'(o.randomize()); x = o.x;
            void'(o.randomize()); y = o.x;
            add(x, y);
        end
        report("objrand");

        if (!$value$plusargs("ntb_random_seed=%d", seed)) seed = $urandom;   // any value: the stream is what is tested
        r = new(vip_rng::seed_for(seed, "rng_quality"));
        clear();
        for (int i = 0; i < N; i++) add(r.range(0, 9), r.range(0, 9));
        report("vip_rng");

        // known answers: seed 1 through splitmix64, first three xoshiro256** outputs
        r = new(1);
        foreach (kat[i]) kat[i] = r.next64();
        $display("RNG KAT %s %h %h %h", (kat[0] == 64'hB3F2_AF6D_0FC7_10C5 && kat[1] == 64'h853B_5596_4736_4CEA &&
                                         kat[2] == 64'h92F8_9756_082A_4514) ? "PASS" : "FAIL", kat[0], kat[1], kat[2]);
        $finish;
    end
endmodule
