#!/usr/bin/env python3
"""Build C firmware for the RV32I core and report its size against the RAM budget.

    python3 sw/build_fw.py [prog ...] [--ram-aw N] [--march M] [--traps]
    (default: rv32i_core.v RAM_ADDR_WIDTH, -march=rv32i, halt-mode start-up)

Each sw/tests/<prog>.c is compiled with sw/crt0.S and sw/lib/rt.c
(riscv-none-elf-gcc -march=<M> -mabi=ilp32 -O2 -nostdlib, -lgcc for the
multiply / divide helpers RV32I lacks; GCC's libgcc multilib for the same
ISA), linked with sw/link.ld, and split into sw/build/aw<N>/<prog>.hex
(instruction RAM) and <prog>.data.hex (data RAM) for the v1.1 build
(rv32i, no traps), sw/build/<M>/aw<N>/ otherwise.

--traps (the precise-mode cores, -march=..._zicsr) builds with -DTRAPS:
crt0.S installs its trap entry in mtvec and ends with TOHOST + "j ." (see
there); sw/lib/rt.c adds the default (weak) trap_handler. A program whose
first line is "// requires: traps" is built only with --traps.
One linker script serves every ISA variant: nothing in it depends on the ISA
(code and data placement are the same; only instruction encodings differ).

Size report per program: code, initialised data (.rodata + .data), .bss, the
smallest RAM_ADDR_WIDTH that holds code and data + bss + STACK_MIN bytes of
stack (each RAM is 4 * 2^RAM_ADDR_WIDTH bytes), and the stack left at the
chosen width. A program that does not fit is reported, not built.
Results also go to sw/build/aw<N>/sizes.json.
"""

import argparse
import json
import pathlib
import re
import subprocess
import sys

SW = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(SW))
import elf2hex  # noqa: E402

CFLAGS = ["-march=rv32i", "-mabi=ilp32", "-O2", "-g", "-ffreestanding", "-Wall", "-Wextra", "-Werror",
          "-static", "-nostdlib", "-nostartfiles", "-I", str(SW / "lib")]
# rt.c implements memcpy and friends: stop GCC turning their loops back into calls to themselves
RT_FLAGS = ["-fno-tree-loop-distribute-patterns"]
STACK_MIN = 512
MAX_AW = 14  # DATA_BASE (0x10000) must stay a multiple of the RAM size


def cflags(march="rv32i", traps=False):
    f = [("-march=" + march) if x == "-march=rv32i" else x for x in CFLAGS]
    return f + (["-DTRAPS"] if traps else [])


def out_dir(ram_aw, march="rv32i", traps=False):
    """v1.1 build (rv32i, halt mode) in sw/build/aw<N>, as before; others in sw/build/<march>/aw<N>"""
    if march == "rv32i" and not traps:
        return SW / "build" / f"aw{ram_aw}"
    return SW / "build" / march / f"aw{ram_aw}"


def link(prog, ram_aw, out, march="rv32i", traps=False):
    out.mkdir(parents=True, exist_ok=True)
    elf = out / f"{prog}.elf"
    gcc = elf2hex.PREFIX + "gcc"
    cf = cflags(march, traps)
    rt_o = out / f"{prog}.rt.o"  # per program: builds run in parallel
    subprocess.run([gcc, *cf, *RT_FLAGS, "-c", str(SW / "lib" / "rt.c"), "-o", str(rt_o)], check=True)
    r = subprocess.run([gcc, *cf, "-T", str(SW / "link.ld"),
                        f"-Wl,--defsym=RAM_BYTES={4 << ram_aw}", f"-Wl,--defsym=STACK_MIN={STACK_MIN}",
                        f"-Wl,-Map={out / (prog + '.map')}", str(SW / "crt0.S"), str(rt_o),
                        str(SW / "tests" / f"{prog}.c"), "-lgcc", "-o", str(elf)],
                       capture_output=True, text=True)
    return elf if r.returncode == 0 else None, (r.stdout + r.stderr).strip()


def sizes(elf):
    sym = elf2hex.symbols(elf)
    base = sym["DATA_BASE"]
    secs = {s[0]: s for s in elf2hex.sections(elf)}
    text = sym["_etext"]
    data = secs[".data"][2] if ".data" in secs else 0
    bss = sym["__bss_end"] - sym["__bss_start"]
    need_data = sym["_end"] - base + STACK_MIN
    min_aw = next(aw for aw in range(2, MAX_AW + 1) if (4 << aw) >= max(text, need_data))
    return {"text_bytes": text, "data_bytes": data, "bss_bytes": bss, "data_end": sym["_end"] - base,
            "min_ram_aw": min_aw}


def build(prog, ram_aw, march="rv32i", traps=False):
    """-> dict with sizes, image paths (None if it does not fit) and a status"""
    probe_dir = SW / "build" / "probe" if (march == "rv32i" and not traps) else SW / "build" / march / "probe"
    probe, log = link(prog, MAX_AW, probe_dir, march, traps)
    if probe is None:
        sys.exit(f"{prog}: build failed\n{log}")
    s = sizes(probe)
    s["ram_aw"] = ram_aw
    s["ram_bytes"] = 4 << ram_aw
    if s["min_ram_aw"] > ram_aw:
        s.update(status="does not fit", hex=None, data_hex=None)
        return s
    out = out_dir(ram_aw, march, traps)
    elf, log = link(prog, ram_aw, out, march, traps)
    if elf is None:
        sys.exit(f"{prog}: link failed at RAM_ADDR_WIDTH {ram_aw}\n{log}")
    hexf, dhex = out / f"{prog}.hex", out / f"{prog}.data.hex"
    elf2hex.convert(elf, hexf, dhex, ram_aw)
    with open(out / f"{prog}.lst", "w") as f:
        subprocess.run([elf2hex.PREFIX + "objdump", "-d", "-S", str(elf)], stdout=f, check=True)
    s.update(status="ok", elf=str(elf), hex=str(hexf), data_hex=str(dhex),
             stack_bytes=(4 << ram_aw) - s["data_end"])
    if march != "rv32i" or traps:
        s.update(march=march, traps=traps)
    return s


def core_ram_aw():
    """default: RAM_ADDR_WIDTH of src/rv32i_core.v"""
    m = re.search(r"parameter\s+RAM_ADDR_WIDTH\s*=\s*(\d+)", (SW.parent / "src" / "rv32i_core.v").read_text())
    return int(m.group(1))


def needs_traps(prog):
    return (SW / "tests" / f"{prog}.c").read_text().startswith("// requires: traps")


def all_programs(traps=False):
    return sorted(p.stem for p in (SW / "tests").glob("*.c") if traps or not needs_traps(p.stem))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("progs", nargs="*")
    ap.add_argument("--ram-aw", type=int, default=core_ram_aw())
    ap.add_argument("--march", default="rv32i")
    ap.add_argument("--traps", action="store_true")
    a = ap.parse_args()
    if not 2 <= a.ram_aw <= MAX_AW:
        sys.exit(f"--ram-aw must be 2..{MAX_AW}")
    res = {}
    print(f"RAM_ADDR_WIDTH {a.ram_aw}: {4 << a.ram_aw} B instruction RAM + {4 << a.ram_aw} B data RAM")
    print(f"{'program':10s} {'code':>6s} {'data':>6s} {'bss':>6s} {'min aw':>6s} {'stack':>6s}  status")
    for prog in a.progs or all_programs(a.traps):
        s = res[prog] = build(prog, a.ram_aw, a.march, a.traps)
        print(f"{prog:10s} {s['text_bytes']:6d} {s['data_bytes']:6d} {s['bss_bytes']:6d} {s['min_ram_aw']:6d} "
              f"{s.get('stack_bytes', '-'):>6}  {s['status']}")
    out = out_dir(a.ram_aw, a.march, a.traps)
    out.mkdir(parents=True, exist_ok=True)
    (out / "sizes.json").write_text(json.dumps(res, indent=1) + "\n")
    return 0 if all(s["status"] == "ok" for s in res.values()) else 1


if __name__ == "__main__":
    raise SystemExit(main())
