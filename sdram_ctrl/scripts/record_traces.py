#!/usr/bin/env python3
"""Project 7, Phase 1: record the SoC's real memory traffic for the policy study.

    python3 scripts/record_traces.py [--jobs 4]

Runs rv_fft_soc v2.1 (SOC_CORE=v2m_kf, the Kalman build that also has the DMA) at the implemented
clocks (clk_cpu 125 MHz, clk_dsp 200 MHz: the "fpga_125_200" ratio) with tb_soc's +axi_trace, which
prints every handshake on the DMA's AXI4 link to the data RAM port (tb/tb_soc.sv). Programs:

  fft_stream     dma_stream_stream_n256   16 FFT frames, double-buffered MM2S + S2MM streaming
  fft_overlap    dma_overlap_stream_n256  the same with |X|^2 post-processing overlapped on the CPU
  fft_single     dma_poll_tone_n256       one frame, DMA with polling
  kf_batch       kf_batch                 the Kalman filter's DMA batch mode

Each trace is written to model/traces/<name>.trace, one request per line:
    <cycle> <R|W> <id> <addr hex> <beats> <done cycle>
where cycle is when the request was accepted (AR / AW handshake on the BRAM port), beats = len + 1
(every beat is 4 bytes; size is checked to be 2), and done is the last R beat or the B response.
A header records the program, the clocks, the SoC run's result line and the request count.

The BRAM port answers in one cycle per beat, so these times are what the DMA asks for when memory is
ideal. mc_model.py replays them with each request's issue gated by its own channel's earlier
requests (the DMA's outstanding limit), which is why the done cycle is kept: see docs/policy_study.md.
Logs go to build/traces/. The run itself must print RESULT: PASS, or the trace is not written.
"""

import argparse
import concurrent.futures as cf
import os
import re
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SOC = ROOT.parent / "rv_fft_soc"
os.environ["SOC_CORE"] = "v2m_kf"          # soclib reads it at import
sys.path.insert(0, str(SOC / "scripts"))
import soclib  # noqa: E402
import run_system  # noqa: E402
from xsimlib import CPUS  # noqa: E402

PROGRAMS = {
    "fft_stream": ("fw:tests/gen_dma/dma_stream_stream_n256", {}),
    "fft_overlap": ("fw:tests/gen_dma/dma_overlap_stream_n256", {}),
    "fft_single": ("fw:tests/gen_dma/dma_poll_tone_n256", {}),
    "kf_batch": ("fw:tests/kf/kf_batch", {"max_cycles": 400000}),
}
T_CPU, T_DSP = run_system.RATIOS["fpga_125_200"]
OUT = ROOT / "model" / "traces"
LOGS = ROOT / "build" / "traces"


def parse(log):
    reqs, open_r, open_w, w_first = [], {}, {}, []
    pending_aw = []                     # AW requests in order; W bursts follow AW order (no interleaving)
    for ln in log.splitlines():
        f = ln.split()
        if not f or f[0] != "AXTR":
            continue
        cyc, kind = int(f[1]), f[2]
        if kind in ("AR", "AW"):
            ident, addr, ln_, size = int(f[3]), int(f[4], 16), int(f[5]), int(f[6])
            if size != 2:
                sys.exit(f"unexpected AxSIZE {size} in: {ln}")
            r = {"cycle": cyc, "dir": "R" if kind == "AR" else "W", "id": ident, "addr": addr, "beats": ln_ + 1,
                 "done": None}
            reqs.append(r)
            (open_r if kind == "AR" else open_w).setdefault(ident, []).append(r)
        elif kind == "RL":
            open_r[int(f[3])].pop(0)["done"] = cyc
        elif kind == "B":
            open_w[int(f[3])].pop(0)["done"] = cyc
    if any(r["done"] is None for r in reqs):
        sys.exit("a request never completed in the trace")
    return reqs


def record(name):
    prog, plus = PROGRAMS[name]
    exe = soclib.build("tb_soc")
    p = {**run_system.program(prog), "t_cpu": T_CPU, "t_dsp": T_DSP, "seed": 1, "axi_trace": True, **plus}
    args = [str(exe), *[f"+{k}={v}" if v is not True else f"+{k}" for k, v in p.items()]]
    import subprocess
    t0 = time.time()
    r = subprocess.run(["nice", "-n", "19", "taskset", "-c", CPUS, *args], capture_output=True, text=True,
                       cwd=soclib.ROOT, timeout=3600)
    log = r.stdout + r.stderr
    LOGS.mkdir(parents=True, exist_ok=True)
    (LOGS / f"{name}.log").write_text(log)
    res = next((ln for ln in log.splitlines() if ln.startswith("RESULT:")), "RESULT: (none)")
    if "RESULT: PASS" not in log or r.returncode:
        return name, None, res, time.time() - t0
    reqs = parse(log)
    hdr = [f"# trace {name}: rv_fft_soc v2.1 (SOC_CORE=v2m_kf), program {prog.split(':', 1)[1]}",
           f"# clocks: t_cpu {T_CPU} ps, t_dsp {T_DSP} ps; DMA -> data RAM port (axi4_ram_port), tb_soc +axi_trace",
           f"# run: {res}; {len(reqs)} requests ({sum(q['dir'] == 'R' for q in reqs)} R, "
           f"{sum(q['dir'] == 'W' for q in reqs)} W), {sum(q['beats'] for q in reqs)} beats",
           "# cycle dir id addr beats done"]
    OUT.mkdir(parents=True, exist_ok=True)
    (OUT / f"{name}.trace").write_text("\n".join(hdr + [f"{q['cycle']} {q['dir']} {q['id']} {q['addr']:08x} "
                                                        f"{q['beats']} {q['done']}" for q in reqs]) + "\n")
    return name, reqs, res, time.time() - t0


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--jobs", type=int, default=4)
    ap.add_argument("--only", default="")
    a = ap.parse_args()
    names = [n for n in PROGRAMS if not a.only or n in a.only.split(",")]
    soclib.build("tb_soc")          # once, before the parallel runs
    with cf.ThreadPoolExecutor(a.jobs) as ex:
        for name, reqs, res, wall in ex.map(record, names):
            if reqs is None:
                print(f"{name}: run did not pass ({res}); see build/traces/{name}.log")
                continue
            span = reqs[-1]["done"] - reqs[0]["cycle"]
            print(f"{name}: {len(reqs)} requests, {sum(q['beats'] for q in reqs)} beats over {span} cycles, "
                  f"{wall:.0f} s, {res}")


if __name__ == "__main__":
    main()
