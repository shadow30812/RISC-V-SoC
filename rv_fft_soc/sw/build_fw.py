#!/usr/bin/env python3
"""Build rv_fft_soc firmware and report its size against the RAM budget.

    python3 sw/build_fw.py [prog ...] [--ram-aw 12]

prog is a path stem under sw/ (e.g. tests/bus_test, bench/sw_fft); default:
every sw/tests/*.c and sw/bench/*.c. Each is compiled with sw/crt0.S,
sw/lib/soc_rt.c and sw/lib/fft_drv.c (riscv-none-elf-gcc -march=<core ISA> -mabi=ilp32 -O2 -nostdlib,
-lgcc), linked with RV32I v1.1's link script (deps/rv32imc_zicsr/sw/link.ld: .text at
0, all data at 0x0001_0000) and split into instruction / data images by
deps/rv32imc_zicsr/sw/elf2hex.py. Outputs: sw/build/<prog>.{elf,hex,data.hex,lst,map}
and sw/build/sizes.json.

The core configuration ($SOC_CORE, scripts/soclib.py CORES) sets -march
(rv32i for v1, rv32i[m][c]_zicsr for v2*) and, for the precise-mode cores,
-DTRAPS (crt0.S trap vector, soc_rt.c default trap handler). A configuration
other than v1 builds into sw/build/core_<name>/.
"""

import argparse
import json
import pathlib
import subprocess
import sys

SW = pathlib.Path(__file__).resolve().parent
ROOT = SW.parent
RV_SW = ROOT / "deps" / "rv32imc_zicsr" / "sw"
sys.path.insert(0, str(RV_SW))
import elf2hex  # noqa: E402  (deps/rv32imc_zicsr/sw/elf2hex.py)
sys.path.insert(0, str(ROOT / "scripts"))
import soclib  # noqa: E402  (the core configuration: SOC_CORE)

CFLAGS = ["-march=rv32i", "-mabi=ilp32", "-O2", "-g", "-ffreestanding", "-Wall", "-Wextra", "-Werror",
          "-static", "-nostdlib", "-nostartfiles", "-I", str(SW / "include"), "-I", str(SW / "vectors"),
          # sdram_ctrl's register header, generated from its SystemRDL source (sw/include/sdram_drv.h)
          "-I", str(SW.parent / "deps" / "sdram_ctrl" / "sw")]
RT_FLAGS = ["-fno-tree-loop-distribute-patterns"]  # soc_rt.c implements memcpy itself
STACK_MIN = 1024
RAM_AW_DEFAULT = 12


def cflags():
    core = soclib.CORES[soclib.CORE]
    f = [("-march=" + core["march"]) if x == "-march=rv32i" else x for x in CFLAGS]
    return f + (["-DTRAPS"] if core["traps"] else []) + core.get("cflags", [])


def build_root():
    return SW / "build" if soclib.CORE == "v1" else SW / "build" / f"core_{soclib.CORE}"


def build(prog, ram_aw=RAM_AW_DEFAULT):
    src = SW / f"{prog}.c"
    out = build_root() / pathlib.Path(prog).parent
    CF = cflags()
    out.mkdir(parents=True, exist_ok=True)
    name = pathlib.Path(prog).name
    elf = out / f"{name}.elf"
    gcc = elf2hex.PREFIX + "gcc"
    rt_o = out / f"{name}.rt.o"
    drv_o = out / f"{name}.fft_drv.o"
    subprocess.run([gcc, *CF, *RT_FLAGS, "-c", str(SW / "lib" / "soc_rt.c"), "-o", str(rt_o)], check=True)
    subprocess.run([gcc, *CF, "-c", str(SW / "lib" / "fft_drv.c"), "-o", str(drv_o)], check=True)
    r = subprocess.run([gcc, *CF, "-T", str(RV_SW / "link.ld"), f"-Wl,--defsym=RAM_BYTES={4 << ram_aw}",
                        f"-Wl,--defsym=STACK_MIN={STACK_MIN}", f"-Wl,-Map={out / (name + '.map')}",
                        str(SW / "crt0.S"), str(rt_o), str(drv_o), str(src), "-lgcc", "-o", str(elf)],
                       capture_output=True, text=True)
    if r.returncode:
        sys.exit(f"{prog}: build failed\n{r.stdout}{r.stderr}")
    hexf, dhex = out / f"{name}.hex", out / f"{name}.data.hex"
    img = elf2hex.convert(elf, hexf, dhex, ram_aw)
    with open(out / f"{name}.lst", "w") as f:
        subprocess.run([elf2hex.PREFIX + "objdump", "-d", "-S", str(elf)], stdout=f, check=True)
    sym = elf2hex.symbols(elf)
    end = sym["_end"] - sym["DATA_BASE"]
    return {"prog": prog, "elf": str(elf), "hex": str(hexf), "data_hex": str(dhex), "ram_aw": ram_aw,
            "text_bytes": sym["_etext"], "data_end_bytes": end, "stack_bytes": (4 << ram_aw) - end, **img}


def all_programs():
    dirs = ("tests", "tests/gen", "bench") + (("tests/gen_dma",) if soclib.CORES[soclib.CORE].get("dma") else ()) \
        + (("tests/kf",) if soclib.CORES[soclib.CORE].get("kf") else ()) \
        + (("tests/sdram",) if soclib.CORES[soclib.CORE].get("sdram") else ())
    return sorted(str(p.relative_to(SW).with_suffix("")) for d in dirs for p in (SW / d).glob("*.c"))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("progs", nargs="*")
    ap.add_argument("--ram-aw", type=int, default=RAM_AW_DEFAULT)
    a = ap.parse_args()
    res = {}
    print(f"RAM_ADDR_WIDTH {a.ram_aw}: {4 << a.ram_aw} B instruction RAM + {4 << a.ram_aw} B data RAM")
    print(f"{'program':24s} {'code':>6s} {'data+bss':>9s} {'stack':>6s}")
    for prog in a.progs or all_programs():
        s = res[prog] = build(prog, a.ram_aw)
        print(f"{prog:24s} {s['text_bytes']:6d} {s['data_end_bytes']:9d} {s['stack_bytes']:6d}")
    build_root().mkdir(parents=True, exist_ok=True)
    (build_root() / "sizes.json").write_text(json.dumps(res, indent=1) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
