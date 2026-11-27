#!/usr/bin/env python3
"""The ATPG capture model of a design: its netlist with test-control ports tied to their test values.

In test mode the tester holds test_mode = 1 and every reset port inactive (docs/spec.md 3, 5.3). If such a port
also reached data logic, a pattern that set it otherwise would describe a test the tester never applies, so the
model the ATPG sees has these ports replaced by constants (Yosys then folds the logic they fed).

    python3 tie_ports.py <netlist.v> <top> <out.v> port=value [port=value ...]
"""
import re
import sys


def main(src, top, dst, *ties):
    text = open(src).read()
    for t in ties:
        port, v = t.split("=")
        n = 0
        text, k = re.subn(r"\(\s*%s\s*\)" % re.escape(port), f"(1'b{v})", text); n += k
        text = re.sub(r"(\bmodule\s+%s\s*\()([^;]*?)\)" % re.escape(top),
                      lambda m: m.group(1) + ", ".join(x.strip() for x in m.group(2).split(",") if x.strip() != port) + ")",
                      text, count=1, flags=re.S)
        text = re.sub(r"^\s*(input|wire)\s+%s\s*;\s*\n" % re.escape(port), "", text, flags=re.M)
        print(f"{top}: {port} tied to {v} on {n} pins")
    open(dst, "w").write(text)


if __name__ == "__main__":
    main(*sys.argv[1:])
