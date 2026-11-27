#!/usr/bin/env python3
"""mtbf_calc.py -- synchronizer MTBF for SYNC_STAGES = 2 and 3, kept symbolic
in the device constants.

  MTBF = exp(t_r / tau) / (T0 * f_clk * f_data)

tau and T0 are properties of the flip-flop in silicon. No public AMD/Xilinx
document available to this project gives them for 7-series parts, so they are
NOT given numbers here (the integrity rule forbids borrowing constants from
another device family). What IS measured:

  t_r, the resolution time available to a metastable first stage, from the
  routed Kintex-7 design: for each synchronizer hop k (stage k -> stage k+1)
  overhead_k = T_run - slack_k (clock-to-out + route + setup), so at a
  destination period T_d the hop leaves T_d - overhead_k for resolution.
    S = 2:  t_r = T_d - overhead_0
    S = 3:  t_r = (T_d - overhead_0) + (T_d - overhead_1)
  f_clk = 1 / T_d, f_data <= f_src (a Gray pointer flips one bit per write,
  so the bus has at most one transition per source cycle).

Reported per crossing and destination period of the clock matrix:
  t_r for S = 2 and 3, and the MTBF ratio S=3 / S=2 = exp(delta_t_r / tau),
  i.e. delta_t_r / (tau ln 10) decades -- exact once tau is known.
Also records what Vivado's report_synchronizer_mtbf says for this part.

Input: fpga/out/mtbf_s2, fpga/out/mtbf_s3 (created here if missing).
Output: results/mtbf.json
"""

from __future__ import annotations

import math
import subprocess

import afifo_lib as L

RUN_NS = 2.0


def vivado(name: str, s: int):
    out = L.ROOT / "fpga" / "out" / name
    if not (out / "summary.txt").exists():
        out.mkdir(parents=True, exist_ok=True)
        subprocess.run(["vivado", "-mode", "batch", "-nojournal", "-nolog", "-source",
                        "fpga/vivado/run_vivado.tcl", "-tclargs", str(out.relative_to(L.ROOT)),
                        "async_fifo", str(RUN_NS), str(RUN_NS), "maxdelay", "DATA_WIDTH=32",
                        "ADDR_WIDTH=4", f"SYNC_STAGES={s}"],
                       cwd=L.ROOT, capture_output=True, text=True, env=L.tool_env())
    kv = {}
    for ln in (out / "summary.txt").read_text().splitlines():
        k, _, v = ln.partition(" ")
        kv[k] = v
    return kv, out


def main() -> int:
    hops = {}
    for s in (2, 3):
        kv, out = vivado(f"mtbf_s{s}", s)
        for sync in ("u_sync_w2r", "u_sync_r2w"):
            hops[(s, sync)] = [RUN_NS - float(kv[f"{sync}_hop{k}_slack_ns"])
                               for k in range(s - 1)]
    # Ask Vivado itself about MTBF reporting on this part
    tcl = L.ROOT / "fpga" / "out" / "mtbf_probe.tcl"
    tcl.write_text("""set fp [open sim/files_rtl.f r]; set files [split [string trim [read $fp]] "\\n"]; close $fp
foreach f $files { read_verilog -sv [string map {"../" ""} $f] }
synth_design -top async_fifo -part xc7k325tffg900-2 -mode out_of_context
create_clock -name wclk -period 2 [get_ports wclk]
create_clock -name rclk -period 2 [get_ports rclk]
if {[catch {report_synchronizer_mtbf -file fpga/out/mtbf_probe.txt} msg]} { puts "MTBF_PROBE_ERROR $msg" } else { puts "MTBF_PROBE_OK" }
""")
    r = subprocess.run(["vivado", "-mode", "batch", "-nojournal", "-nolog", "-source", str(tcl.relative_to(L.ROOT))],
                       cwd=L.ROOT, capture_output=True, text=True, env=L.tool_env())
    log = r.stdout + r.stderr
    (L.ROOT / "fpga" / "out" / "mtbf_probe.log").write_text(log)
    rep = L.ROOT / "fpga" / "out" / "mtbf_probe.txt"
    probe = {"messages": [ln.strip() for ln in log.splitlines()
                          if ("synchronizer" in ln.lower() or "metastability" in ln.lower() or "MTBF_PROBE" in ln)
                          and not ln.startswith("#")],
             "report_written": rep.exists(),
             "report_head": rep.read_text().splitlines()[:40] if rep.exists() else None}

    periods = sorted({p for w, r_, _ in L.CLOCK_MATRIX.values() for p in (w, r_)})
    rows = []
    for sync, (src, dst) in (("u_sync_w2r", ("wclk", "rclk")), ("u_sync_r2w", ("rclk", "wclk"))):
        o2 = hops[(2, sync)]
        o3 = hops[(3, sync)]
        for td_ps in periods:
            td = td_ps / 1000.0
            tr2 = td - o2[0]
            tr3 = (td - o3[0]) + (td - o3[1])
            rows.append({"crossing": sync, "src_clock": src, "dst_clock": dst, "dst_period_ns": td,
                         "t_r_s2_ns": round(tr2, 3), "t_r_s3_ns": round(tr3, 3),
                         "delta_t_r_ns": round(tr3 - tr2, 3),
                         "mtbf_ratio_s3_over_s2": f"exp({tr3 - tr2:.3f} ns / tau)",
                         "decades_gained": f"{(tr3 - tr2) / math.log(10):.3f} ns / tau"})
    L.write_json(L.RESULTS / "mtbf.json", {
        "schema": "rtl-mtbf-v1", "project": "async_fifo", "part": "xc7k325tffg900-2",
        "formula": "MTBF = exp(t_r / tau) / (T0 * f_clk * f_data)",
        "device_constants": "tau, T0: not published for 7-series in any source available to this "
                            "project; left symbolic (no constant borrowed from another family)",
        "f_data_bound": "f_data <= f_src (one Gray bit transition per source cycle at most)",
        "hop_overhead_ns": {f"s{s}_{sync}": [round(x, 3) for x in hops[(s, sync)]]
                            for (s, sync) in hops},
        "run_period_ns": RUN_NS,
        "vivado_report_synchronizer_mtbf": probe,
        "rows": rows})
    for r_ in rows:
        print(f"{r_['crossing']} Td {r_['dst_period_ns']:7.3f} ns: t_r S2 {r_['t_r_s2_ns']:7.3f}  "
              f"S3 {r_['t_r_s3_ns']:7.3f}  ratio {r_['mtbf_ratio_s3_over_s2']}")
    print("vivado:", probe)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
