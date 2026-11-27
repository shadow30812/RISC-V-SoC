// vip_rng: the random-number source of every sdram_ctrl verification component.
//
// Why it exists (docs/uvm_qualification.md): Vivado xsim 2026.1's built-in random
// stream has strong correlation between consecutive values for some seeds
// (a chi-square test on pairs of consecutive $urandom_range(9) values gives
// 3,707 and 9,254 against a 99.9 % point of 148 for seeds 1 and 2), and its
// constraint solver neither honours `dist` beside other constraints nor
// distributes solutions uniformly. Stimulus drawn from it would be quietly
// less random than it claims.
//
// Generator: xoshiro256** (Blackman and Vigna, 2018), 256-bit state, period
// 2^256 - 1. Seeding: splitmix64 expands one 64-bit seed into the four state
// words, as the authors recommend. Each component makes its own instance with
// seed = hash(global seed, component name), so adding a component or changing
// one component's draws never shifts another component's stream (random
// stability, the property UVM's own seeding is meant to give).
//
// Ranges use rejection sampling, so range(lo, hi) is exactly uniform.
`ifndef VIP_RNG_SV
`define VIP_RNG_SV

class vip_rng;
    local longint unsigned s[4];

    static function longint unsigned splitmix64(ref longint unsigned x);
        longint unsigned z;
        x += 64'h9E37_79B9_7F4A_7C15;
        z = x;
        z = (z ^ (z >> 30)) * 64'hBF58_476D_1CE4_E5B9;
        z = (z ^ (z >> 27)) * 64'h94D0_49BB_1331_11EB;
        return z ^ (z >> 31);
    endfunction

    // FNV-1a over the name, mixed with the global seed: a stable per-component seed.
    static function longint unsigned seed_for(longint unsigned global_seed, string name);
        longint unsigned h = 64'hCBF2_9CE4_8422_2325;
        foreach (name[i]) h = (h ^ longint'(name[i])) * 64'h0000_0100_0000_01B3;
        return h ^ (global_seed * 64'h9E37_79B9_7F4A_7C15);
    endfunction

    function new(longint unsigned seed = 1);
        reseed(seed);
    endfunction

    function void reseed(longint unsigned seed);
        longint unsigned x = seed;
        foreach (s[i]) s[i] = splitmix64(x);
    endfunction

    local static function longint unsigned rotl(longint unsigned v, int k);
        return (v << k) | (v >> (64 - k));
    endfunction

    function longint unsigned next64();
        longint unsigned result = rotl(s[1] * 5, 7) * 9;
        longint unsigned t = s[1] << 17;
        s[2] ^= s[0];
        s[3] ^= s[1];
        s[1] ^= s[2];
        s[0] ^= s[3];
        s[2] ^= t;
        s[3] = rotl(s[3], 45);
        return result;
    endfunction

    function int unsigned next32();
        return next64() >> 32;      // the high bits are the strongest
    endfunction

    // Uniform integer in [lo, hi] (inclusive), by rejection: no modulo bias.
    function longint unsigned range(longint unsigned lo, longint unsigned hi);
        longint unsigned span, lim, v;
        if (hi <= lo) return lo;
        span = hi - lo + 1;
        if (span == 0) return next64();                          // full 64-bit range
        lim = (64'hFFFF_FFFF_FFFF_FFFF / span) * span;           // largest multiple of span
        do v = next64(); while (v >= lim);
        return lo + v % span;
    endfunction

    // True with probability num/den.
    function bit chance(int unsigned num, int unsigned den);
        return range(0, den - 1) < num;
    endfunction

    // Index into a weight table, chosen with probability weight / sum(weights).
    function int pick(int unsigned weights[]);
        longint unsigned total = 0, r;
        foreach (weights[i]) total += weights[i];
        r = range(0, total - 1);
        foreach (weights[i]) begin
            if (r < weights[i]) return i;
            r -= weights[i];
        end
        return weights.size() - 1;
    endfunction
endclass

`endif
