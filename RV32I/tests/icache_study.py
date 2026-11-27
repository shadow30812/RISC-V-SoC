#!/usr/bin/env python3
"""I-cache study (Project 4, Phase E): how much of CoreMark's CPI is the
instruction cache, and what capacity / line size removes it.

    python3 tests/icache_study.py [--configs zicsr_m,zicsr_mc] [--sizes 6,7,8,9,10]
                                  [--lines 1,2,4,8] [--opt O2] [--iterations 10]
                                  [--rtl-dir DIR] [--jobs 2]

The v2.0 I-cache (src/icache.v) is direct-mapped with one-word lines and
64 words (256 bytes); CoreMark's CPI stack (tests/results/coremark.md) shows
it costing about 0.85 cycles per instruction on rv32im. The cache has two
parameters, CACHE_ADDR_BITS (capacity 2^n words) and LINE_WORDS (refill of a
line in LINE_WORDS + 1 cycles, critical word first, early restart), set from
rv32i_core's ICACHE_ADDR_BITS / ICACHE_LINE_WORDS, whose defaults come from
the macros RV32I_ICACHE_ADDR_BITS / RV32I_ICACHE_LINE_WORDS. Every point of
the sweep is CoreMark (sw/coremark/coremark_run.py, Verilator) on a core
built with those macros:

  * correctness: CoreMark's own CRC validation and the CPI-stack identity
    must hold at every point; the default point (64 words, 1 word per line)
    must reproduce the published cycle count exactly (it is the same RTL);
  * metrics: CoreMark/MHz, CPI, I-cache stall cycles per instruction, the
    speedup over the default cache, and the cache's storage bits (data +
    tag + valid) as a first cost figure (LUTs / Fmax come from Vivado in
    Phase H).

Output: tests/results/icache_study.json and icache_study.md; per-run logs in
tests/results/coremark/ic_<size>_<line>/.
"""

import argparse
import concurrent.futures as cf
import json
import pathlib
import sys

HERE = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(HERE.parent / "sw" / "coremark"))
import coremark_run as cm  # noqa: E402
import run_tests as rt  # noqa: E402

DEFAULT = (6, 1)


def storage_bits(size_bits, line_words):
    lines = (1 << size_bits) // line_words
    tag = 32 - size_bits - 2
    return (1 << size_bits) * 32 + lines * (tag + 1)


def point(config, size_bits, line_words, a):
    label = f"ic_{size_bits}_{line_words}"
    defs = (f"RV32I_ICACHE_ADDR_BITS={size_bits}", f"RV32I_ICACHE_LINE_WORDS={line_words}")
    d = cm.run(config, a.opt, a.iterations, a.ram_aw, "verilator", rtl_dir=a.rtl_dir, defines=defs, label=label)
    s = d["cpi_stack_tb"]
    return {"config": config, "size_words": 1 << size_bits, "size_bytes": 4 << size_bits, "line_words": line_words,
            "validated": d["validated_crc"], "identity": bool(s and s["identity_holds"]),
            "cycles": d["cycles"], "coremark_per_mhz": d["coremark_per_mhz"], "cpi": s["cpi"] if s else None,
            "icache_cpi": s["cpi_by_cause"]["icache"] if s else None,
            "storage_bits": storage_bits(size_bits, line_words), "ram_aw": d["ram_aw"]}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--configs", default="zicsr_m,zicsr_mc")
    ap.add_argument("--sizes", default="6,7,8,9,10", help="log2 of the capacity in words")
    ap.add_argument("--lines", default="1,2,4,8", help="words per line")
    ap.add_argument("--opt", default="O2")
    ap.add_argument("--iterations", type=int, default=10)
    ap.add_argument("--ram-aw", type=int, default=12)
    ap.add_argument("--rtl-dir", default=None)
    ap.add_argument("--jobs", type=int, default=2)
    a = ap.parse_args()
    configs = a.configs.split(",")
    grid = [(c, s, w) for c in configs for s in map(int, a.sizes.split(",")) for w in map(int, a.lines.split(","))
            if w <= (1 << s)]
    # build each variant's bench once before the parallel runs (Verilator, cached by timestamp)
    for c, s, w in grid:
        rt.compile_tb(a.ram_aw, rtl_dir=a.rtl_dir, tag=f"_ic_{s}_{w}", config=c, sim="verilator",
                      defines=(f"RV32I_ICACHE_ADDR_BITS={s}", f"RV32I_ICACHE_LINE_WORDS={w}"))
    with cf.ThreadPoolExecutor(max_workers=a.jobs) as ex:
        res = list(ex.map(lambda g: point(*g, a), grid))

    # reference: the default geometry, and the published CoreMark run of the same build
    ok = all(r["validated"] and r["identity"] for r in res)
    base = {r["config"]: r for r in res if (r["size_words"], r["line_words"]) == (1 << DEFAULT[0], DEFAULT[1])}
    for r in res:
        b = base.get(r["config"])
        r["speedup"] = round(b["cycles"] / r["cycles"], 4) if b else None
    published = {}
    for c, b in base.items():
        pub = rt.RESULTS / "coremark" / f"{c}_{a.opt}.json"
        if pub.exists():
            p = json.loads(pub.read_text())
            if p["iterations"] == a.iterations and p["ram_aw"] == b["ram_aw"]:
                published[c] = {"cycles_published": p["cycles"], "identical": p["cycles"] == b["cycles"]}
                ok &= p["cycles"] == b["cycles"]

    out = {"schema": "icache-study-v1", "opt": a.opt, "iterations": a.iterations, "default": DEFAULT,
           "default_matches_published": published, "points": res}
    (rt.RESULTS / "icache_study.json").write_text(json.dumps(out, indent=1) + "\n")
    md = ["# I-cache study (CoreMark, simulation)", "",
          f"tests/icache_study.py, CoreMark -{a.opt}, {a.iterations} iterations, Verilator. Direct-mapped; "
          "a refill of an L-word line takes L + 1 cycles (critical word first, early restart). "
          "Speedup is against the v2.0 cache (256 B, 1 word per line) of the same configuration.", ""]
    for c in configs:
        rows = [r for r in res if r["config"] == c]
        lines = sorted({r["line_words"] for r in rows})
        md += [f"## {c}", "", "CoreMark/MHz (I-cache CPI) by capacity and line size:", "",
               "| capacity | " + " | ".join(f"{w} word{'s' if w > 1 else ''}/line" for w in lines) + " |",
               "| --- | " + "--- | " * len(lines)]
        for sz in sorted({r["size_bytes"] for r in rows}):
            cells = []
            for w in lines:
                r = next((x for x in rows if x["size_bytes"] == sz and x["line_words"] == w), None)
                cells.append(f"{r['coremark_per_mhz']} ({r['icache_cpi']})" if r else "-")
            md.append(f"| {sz} B | " + " | ".join(cells) + " |")
        md.append("")
    md += ["Every point: CoreMark CRC-validated " + ("yes" if all(r["validated"] for r in res) else "NO") +
           ", CPI identity " + ("holds" if all(r["identity"] for r in res) else "BROKEN") + "; default point = "
           "published CoreMark cycles: " + (", ".join(f"{c} {'identical' if v['identical'] else 'DIFFERENT'}"
                                                     for c, v in published.items()) or "not compared")]
    (rt.RESULTS / "icache_study.md").write_text("\n".join(md) + "\n")
    print("\n".join(md))
    return 0 if ok else 1


if __name__ == "__main__":
    raise SystemExit(main())
