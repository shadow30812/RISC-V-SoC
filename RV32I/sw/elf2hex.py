#!/usr/bin/env python3
"""Split a linked RV32I ELF into the core's two $readmemh images.

    python3 sw/elf2hex.py prog.elf prog.hex prog.data.hex [--ram-aw 10]

prog.hex      instruction RAM: everything from address 0 up to the end of .text
prog.data.hex data RAM: every allocated section at or above DATA_BASE (link.ld),
              starting at data RAM index 0 (DATA_BASE is a multiple of the data
              RAM size, so address DATA_BASE + 4*i is index i)

Both images must fit in 2^ram_aw words; anything larger would alias and is an
error. Section contents come from objcopy -O binary; .bss is not stored
(data RAM resets to zero and crt0.S clears .bss again).
"""

import argparse
import pathlib
import subprocess
import sys

TOOLS = pathlib.Path(__file__).resolve().parents[2] / "toolchains" / "xpack-riscv-none-elf-gcc-15.2.0-1" / "bin"
PREFIX = str(TOOLS / "riscv-none-elf-")


def symbols(elf):
    out = subprocess.run([PREFIX + "nm", elf], capture_output=True, text=True, check=True).stdout
    return {f[2]: int(f[0], 16) for f in (ln.split() for ln in out.splitlines()) if len(f) == 3}


def sections(elf):
    """-> [(name, vma, size, has_contents)] for allocated sections"""
    out = subprocess.run([PREFIX + "objdump", "-h", elf], capture_output=True, text=True, check=True).stdout
    lines = out.splitlines()
    res = []
    for i, ln in enumerate(lines):
        f = ln.split()
        if len(f) >= 7 and f[0].isdigit():
            flags = lines[i + 1]
            if "ALLOC" in flags:
                res.append((f[1], int(f[3], 16), int(f[2], 16), "CONTENTS" in flags and "LOAD" in flags))
    return res


def binary(elf, names, out):
    cmd = [PREFIX + "objcopy", "-O", "binary"]
    for n in names:
        cmd += ["-j", n]
    subprocess.run(cmd + [elf, str(out)], check=True)
    b = pathlib.Path(out).read_bytes()
    return b + b"\0" * (-len(b) % 4)


def words(b):
    return [int.from_bytes(b[i:i + 4], "little") for i in range(0, len(b), 4)]


def convert(elf, hex_out, data_out, ram_aw=10):
    depth = 1 << ram_aw
    data_base = symbols(elf).get("DATA_BASE", 0x10000)
    secs = sections(elf)
    text = [s for s in secs if s[1] < data_base]
    data = [s for s in secs if s[1] >= data_base and s[3]]
    if any(s[1] + s[2] > data_base for s in text):
        sys.exit(f"{elf}: code overlaps DATA_BASE {data_base:#x}")
    if data_base % (4 * depth):
        sys.exit(f"{elf}: DATA_BASE {data_base:#x} is not a multiple of the data RAM size {4 * depth:#x}")
    tmp = pathlib.Path(hex_out).with_suffix(".bin")
    iw = words(binary(elf, [s[0] for s in text if s[3]], tmp))
    dw = words(binary(elf, [s[0] for s in data], tmp)) if data else []
    tmp.unlink(missing_ok=True)
    # objcopy starts the data image at the lowest data section; it must be DATA_BASE
    if data and min(s[1] for s in data) != data_base:
        sys.exit(f"{elf}: first data section is not at DATA_BASE")
    bss_end = max((s[1] + s[2] for s in secs if s[1] >= data_base), default=data_base)
    for what, n, lim in (("code", len(iw), depth), ("data + bss", (bss_end - data_base + 3) // 4, depth)):
        if n > lim:
            sys.exit(f"{elf}: {what} is {n} words, RAM has {lim} (raise RAM_ADDR_WIDTH)")
    pathlib.Path(hex_out).write_text("".join(f"{w:08x}\n" for w in iw))
    pathlib.Path(data_out).write_text("".join(f"{w:08x}\n" for w in dw) or "00000000\n")
    return {"text_words": len(iw), "data_words": len(dw), "bss_end": bss_end, "data_base": data_base}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("elf")
    ap.add_argument("hex")
    ap.add_argument("data_hex")
    ap.add_argument("--ram-aw", type=int, default=10)
    a = ap.parse_args()
    print(convert(a.elf, a.hex, a.data_hex, a.ram_aw))


if __name__ == "__main__":
    main()
