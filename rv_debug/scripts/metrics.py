#!/usr/bin/env python3
"""Phase 6 cost metrics of the debug path on the full SoC (rv_fft_soc v2.3, SOC_CORE=v2m_sdram_dbg).

    metrics.py [--jobs 1]

Runs openocd/metrics.cfg once per metric through scripts/run_soc_session.py (bench clk_cpu 125 MHz,
t_cpu 8000 ps, TCK = clk_cpu / 4 in simulated time). The bench counts the TCK cycles OpenOCD drives; a
metric's own cost is its session's TCK cycles minus the "base" session's (examine + halt), per item:
  (the bench result of a session that leaves the firmware halted is FAIL: its end-of-program check; only the
   halt session lets the firmware finish)
  reg   TCK cycles per GPR read (one abstract command, OpenOCD 0.12 riscv-013 sequence)
  sba   TCK cycles per word of a block read through system bus access (auto-increment)
  sbaw  TCK cycles per word of a block write
  halt  clk_cpu cycles from the debug module's halt request to halted (bench monitor), min / mean / max
TCK cycles do not depend on the TCK frequency as long as the DTM never answers busy, which holds when
TCK is slower than clk_cpu / 4 (tb_dm T3); time at a given probe frequency is cycles / f. Reported at 10 MHz
(a common FT2232H setting) and at 30 MHz (the FPGA constraint, constraints_jtag.xdc).
Results: results/metrics.json (+ the sessions' own JSON / logs in results/sessions/metrics_*).
"""
import argparse
import json
import pathlib
import subprocess
import sys

sys.path.insert(0, str(pathlib.Path(__file__).parent))
import dbglib  # noqa: E402

RUNS = [("base", 0), ("reg", 200), ("sba", 1024), ("sbaw", 256), ("halt", 20)]


def session(metric, n):
    name = f"metrics_{metric}"
    r = subprocess.run([sys.executable, str(dbglib.ROOT / "scripts/run_soc_session.py"), name, "--cfg",
                        str(dbglib.ROOT / "openocd/metrics.cfg"), "--set", f"METRIC={metric}", "--set", f"N={n}"],
                       capture_output=True, text=True, cwd=dbglib.ROOT)
    d = json.loads((dbglib.RESULTS / "sessions" / f"{name}.json").read_text())
    d["runner_rc"] = r.returncode
    return d


def main():
    argparse.ArgumentParser().parse_args()
    res = {m: session(m, n) for m, n in RUNS}
    base = res["base"]["tck_cycles"]
    out = {"bench": "rv_fft_soc tb_soc, SOC_CORE=v2m_sdram_dbg, clk_cpu 125 MHz, TCK = clk_cpu / 4 (simulated)",
           "openocd": "xPack 0.12.0-7, riscv-013, remote_bitbang", "base_session_tck_cycles": base, "metrics": {}}
    for m, n in RUNS[1:]:
        d = res[m]
        if d["metrics"].get("done") != "1":
            raise SystemExit(f"metrics: session {m} did not reach its end (openocd log: sessions/metrics_{m}.openocd.log)")
        row = {"n": n, "session_tck_cycles": d["tck_cycles"], "metric_lines": d["metrics"],
               "openocd_errors": d["openocd_errors"]}
        if m in ("reg", "sba", "sbaw"):
            per = (d["tck_cycles"] - base) / n
            row.update(tck_cycles_per_item=round(per, 1), us_per_item_10mhz=round(per / 10, 2),
                       us_per_item_30mhz=round(per / 30, 2))
        if m == "sba":
            row["dump_4kb_ms_10mhz"] = round((d["tck_cycles"] - base) / 10e3, 2)
            row["dump_4kb_kib_per_s_10mhz"] = round(4 / ((d["tck_cycles"] - base) / 10e6), 1)
        if m == "halt":
            row["halt_latency_clk_cpu"] = d["halt_latency_clk"]
        out["metrics"][m] = row
    # dtmcs.idle: the unit bench's T3 sweep (tb_dm.log), the idle count OpenOCD settles on at each ratio
    t3 = [ln for ln in (dbglib.RESULTS / "tb_dm.log").read_text().splitlines() if ln.startswith("T3 ratio")]
    out["dtmcs_idle_sweep_tb_dm"] = t3
    (dbglib.RESULTS / "metrics.json").write_text(json.dumps(out, indent=1) + "\n")
    print(json.dumps(out, indent=1))


if __name__ == "__main__":
    main()
