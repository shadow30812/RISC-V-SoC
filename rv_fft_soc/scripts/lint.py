#!/usr/bin/env python3
"""Lint gate: verilator --lint-only -Wall on every SoC RTL module (the shared
convention of all three projects). Upstream files are compiled as
dependencies; warnings inside them are not counted here (each upstream
repository runs its own lint gate). Result: results/lint.json.

    python3 scripts/lint.py
"""

import json
import re
import subprocess
import sys

import soclib

SPI = soclib.SPI_MASTER
ALS = ["deps/fft_amba/rtl/axi_lite_slave.sv"]
SOC_MAP = ["-GN_SLAVES=5", "-GBASE=160'h8004000080030000800200008001000080000000",
           "-GMASK=160'hFFFFFFC0FFFFFFF0FFFFFFF0FFFFFF00FFFFFFF0"]

# Waivers (also listed in the README): (top, message regex, reason)
WAIVERS = [
    ("axil_spi", r"SYNCASYNCNET: rtl/axil_spi\.sv:\d+:\d+: Signal flopped as both synchronous and async: 'rst_n'",
     "the legacy SPI master (upstream RV32I copy) resets asynchronously, the reused axi_lite_slave "
     "synchronously; both are correct with rst_n from rst_sync (asynchronous assert, synchronous release)"),
    ("soc_top", r"SYNCASYNCNET: rtl/soc_top\.sv:\d+:\d+: Signal flopped as both synchronous and async: 'soc_top\.(cpu|dsp)_rst_n'",
     "each domain reset feeds upstream blocks with asynchronous reset (RV32I, the Project 1 FIFOs) and with "
     "synchronous reset (fft_top, axi_lite_slave front ends, the SoC RTL); rst_sync gives asynchronous assertion "
     "and synchronous release, correct for both, and the clocks run during reset"),
    ("soc_top", r"WIDTHTRUNC: rtl/axil_interconnect\.sv:\d+:\d+: Bit extraction of var\[7:0\] requires 3 bit index, not 4 bits",
     "with 8 slaves (EN_DMA) the interconnect's slave index is $clog2(N_SLAVES + 1) = 4 bits wide, so that it can "
     "also hold N_SLAVES; it indexes the 8 slave ports only after an address hit, when it is below 8. The v1.0 "
     "interconnect is left unchanged so that the v1.0 runs stay comparable"),
]

# top: (files, extra args)
TARGETS = {
    "mmio2axil": (["rtl/mmio2axil.sv"], []),
    "mmio2axil_double_issue": (["fault_injection/mmio2axil_double_issue.sv"], []),
    "axil_interconnect": (["rtl/axil_interconnect.sv"], SOC_MAP),
    "axil_timer": (ALS + ["rtl/axil_timer.sv"], []),
    "axil_spi": (ALS + SPI + ["rtl/axil_spi.sv"], []),
    "axil2axis_tx": (ALS + ["rtl/axil2axis_tx.sv"], []),
    "axis2axil_rx": (ALS + ["rtl/axis2axil_rx.sv"], []),
    "axil_cdc": (soclib.AFIFO_RTL + ["rtl/axil_cdc.sv"], []),
    "soc_top": (soclib.AFIFO_RTL + soclib.RV32I_CORE + SPI + soclib.FFT_RTL + soclib.SOC_RTL, []),
    # Project 5 (v2.0): the DMA blocks alone, and the SoC with them ("top@variant" names a second
    # parameter set of the same top)
    "axi4_dma": (ALS + ["rtl/axi4_dma.sv"], []),
    "axil_intc": (ALS + ["rtl/axil_intc.sv"], []),
    "axis_route_tx": (["rtl/axis_route.sv"], []),
    "axis_route_rx": (["rtl/axis_route.sv"], []),
    "soc_top@dma": (soclib.AFIFO_RTL + soclib.RV32I_CORE + SPI + soclib.FFT_RTL + soclib.SOC_RTL,
                    ["-GPRECISE=1", "-GEN_M=1", "-GEN_DMA=1"]),
    "soc_top@dma_sw": (soclib.AFIFO_RTL + soclib.RV32I_CORE + SPI + soclib.FFT_RTL + soclib.SOC_RTL,
                       ["-GPRECISE=1", "-GEN_M=1", "-GEN_DMA=1", '-GDMA_COHERENCY="software"']),
    # Project 6 (v2.1): kf_accel's subsystem alone, and the SoC with it (synthesis view: no SOC_PLANT_IO)
    "kf_subsys": (ALS + ["deps/fft_amba/rtl/sync_fifo.sv", "rtl/axil2axis_tx.sv", "rtl/axis2axil_rx.sv",
                         "rtl/axis_route.sv"]
                  + soclib.KF_RTL, []),
    "soc_top@kf": (soclib.AFIFO_RTL + soclib.RV32I_CORE + SPI + soclib.FFT_RTL + soclib.SOC_RTL,
                   ["-GPRECISE=1", "-GEN_M=1", "-GEN_DMA=1", "-GEN_KF=1"]),
    # Project 7 (v2.2): the crossbar and the AXI4-Lite-to-AXI4 bridge, and the SoC with the SDRAM controller
    # (x16 and x32; the controller itself is linted by its own project, deps/sdram_ctrl/scripts/lint.py)
    "axi4_xbar": (["rtl/axi4_xbar.sv"], []),
    "axil2axi4": (["rtl/axil2axi4.sv"], []),
    "soc_top@sdram16": (soclib.AFIFO_RTL + soclib.RV32I_CORE + SPI + soclib.FFT_RTL + soclib.SOC_RTL,
                        ["-GPRECISE=1", "-GEN_M=1", "-GEN_DMA=1", "-GEN_KF=1", "-GEN_SDRAM=1"]),
    "soc_top@sdram32": (soclib.AFIFO_RTL + soclib.RV32I_CORE + SPI + soclib.FFT_RTL + soclib.SOC_RTL,
                        ["-GPRECISE=1", "-GEN_M=1", "-GEN_DMA=1", "-GEN_KF=1", "-GEN_SDRAM=1", "-GSDRAM_DQ=32",
                         '-GSDRAM_GRADE="7E"']),
}


def main():
    rows = {}
    for name, (files, extra) in TARGETS.items():
        top = name.split("@")[0]
        r = subprocess.run(["verilator", "--lint-only", "-Wall", "--top-module", top, *extra, *files],
                           cwd=soclib.ROOT, capture_output=True, text=True)
        msgs = [ln for ln in (r.stdout + r.stderr).splitlines() if re.match(r"%(Warning|Error)", ln)]
        own = [m for m in msgs if not m.split(": ", 1)[-1].startswith("deps/") and "deps/" not in m.split(":")[1]
               and "Exiting due to" not in m]
        waived = [m for m in own if any(w[0] == top and re.search(w[1], m) for w in WAIVERS)]
        own = [m for m in own if m not in waived]
        rows[name] = {"files": files, "params": extra, "warnings": len(own), "messages": own, "waived": waived,
                     "returncode": r.returncode}
        print(f"{'clean' if not own else 'WARN '}  {name}" + (f"  ({len(waived)} waived)" if waived else "")
              + "".join(f"\n      {m}" for m in own))
    s = {"tool": soclib.tool_versions()["verilator"], "flags": "--lint-only -Wall", "targets": rows,
         "waivers": [{"top": w[0], "pattern": w[1], "reason": w[2]} for w in WAIVERS],
         "clean": all(v["warnings"] == 0 for v in rows.values())}
    (soclib.RESULTS / "lint.json").write_text(json.dumps(s, indent=1) + "\n")
    print("lint clean" if s["clean"] else "lint WARNINGS")
    return 0 if s["clean"] else 1


if __name__ == "__main__":
    sys.exit(main())
