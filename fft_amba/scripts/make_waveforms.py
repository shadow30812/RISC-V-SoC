#!/usr/bin/env python3
"""Waveform evidence (Phase 11): runs short traced RTL simulations and
renders the important behaviours to docs/img/wave_*.png (VCDs are kept in
sim/waves/ for GTKWave; sim/waves.gtkw is a matching layout).

N = 16 (W_INT = 21) is used so a whole frame fits on one plot; the RTL is
the same parameterised design that the regression runs at N = 64 .. 1024.

  wave_impulse       impulse frame: frame transfer, fill, TLAST, single-frame
                     drain, constant spectrum out (natural order)
  wave_tone          single tone: energy in one bin
  wave_backpressure  random m_axis_tready: stalls propagate to s_axis_tready
  wave_axil_config   reset/start, AXI-Lite register writes (SCALE, CONFIG) and reads
  wave_scale_sat     SCALE written mid-frame applies to the next frame; a
                     saturation event raises SAT and is counted
  wave_soft_reset    CONTROL.SOFT_RESET during an active frame
"""
from __future__ import annotations

import pathlib
import re
import shutil
import sys

import numpy as np

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import fftlib  # noqa: E402
from fftlib import ROOT  # noqa: E402

sys.path.insert(0, str(ROOT / "python"))
import run_reference  # noqa: E402

PARAMS = {"LOG2_N": 4, "W_INT": 21, "TW_W": 16, "ROUND_MODE": 2, "SCHEDULE": 0, "NATURAL_ORDER": 1}


def parse_vcd(path: pathlib.Path):
    ids, scope, sigs = {}, [], {}
    t = 0
    changes = {}
    with open(path) as f:
        for line in f:
            line = line.strip()
            if line.startswith("$scope"):
                scope.append(line.split()[2])
            elif line.startswith("$upscope"):
                scope.pop()
            elif line.startswith("$var"):
                p = line.split()
                width, code, name = int(p[2]), p[3], p[4]
                full = ".".join(scope + [name])
                ids.setdefault(code, []).append(full)
                sigs[full] = width
                changes[full] = []
            elif line.startswith("#"):
                t = int(line[1:])
            elif line and line[0] in "01xz" and len(line) > 1 and not line.startswith("$"):
                for n in ids.get(line[1:], []):
                    changes[n].append((t, int(line[0]) if line[0] in "01" else 0))
            elif line.startswith("b"):
                v, code = line[1:].split()
                val = int(v.replace("x", "0").replace("z", "0"), 2)
                for n in ids.get(code, []):
                    changes[n].append((t, val))
    return sigs, changes


def sample(changes, name_suffix, times):
    key = next(k for k in changes if k.endswith(name_suffix))
    ch = changes[key]
    out, j, cur = [], 0, 0
    for tt in times:
        while j < len(ch) and ch[j][0] <= tt:
            cur = ch[j][1]; j += 1
        out.append(cur)
    return np.array(out)


def s16(v):
    v = np.asarray(v) & 0xFFFF
    return np.where(v >= 0x8000, v - 0x10000, v)


def render(vcd, png, title, rows, t0=None, t1=None, notes=()):
    import matplotlib
    matplotlib.use("Agg")
    import matplotlib.pyplot as plt
    sigs, ch = parse_vcd(vcd)
    tmax = max(c[-1][0] for c in ch.values() if c)
    tmin = min(c[0][0] for c in ch.values() if c)
    # sample once per clock (negedge-aligned: posedges at multiples of 10 ns -> sample at +5)
    # default window: from just before the first input beat to just after the
    # last output beat (the end-of-test register checks are not shown)
    def edges(suffix):
        k = next(k for k in ch if k.endswith(suffix))
        return [tt for tt, v in ch[k] if v == 1]
    if t0 is None:
        e = edges("dut.s_axis_tvalid")
        t0 = max(tmin, (e[0] if e else tmin) - 60000)
    if t1 is None:
        k = next(k for k in ch if k.endswith("dut.m_axis_tvalid"))
        last = max((tt for tt, v in ch[k] if v == 0 and tt > t0), default=tmax)
        t1 = min(tmax, last + 150000)
    times = np.arange((t0 // 10000) * 10000 + 5000, t1, 10000)   # ps (timescale 1ps)
    if len(times) < 2:
        times = np.arange(t0 + 5, t1, 10)
    cyc = (times - times[0]) / (times[1] - times[0])
    fig, axs = plt.subplots(len(rows), 1, figsize=(14, 0.55 * len(rows) + 1.4), sharex=True)
    for ax, (label, suffix, kind) in zip(axs, rows):
        v = sample(ch, suffix, times)
        if kind == "bit":
            ax.step(cyc, v, where="post", lw=1.2)
            ax.set_ylim(-0.2, 1.3); ax.set_yticks([])
        elif kind in ("re", "im"):
            x = s16(v if kind == "re" else (v >> 16))
            ax.step(cyc, x, where="post", lw=1.0)
            ax.set_yticks([])
        else:   # small integer bus
            ax.step(cyc, v, where="post", lw=1.0)
            for i in range(1, len(v)):
                if v[i] != v[i - 1]:
                    ax.text(cyc[i], v.max() * 0.5 if v.max() else 0.5, str(int(v[i])), fontsize=6)
            ax.set_yticks([])
        ax.set_ylabel(label, rotation=0, ha="right", va="center", fontsize=8)
        for s in ("top", "right"):
            ax.spines[s].set_visible(False)
    axs[-1].set_xlabel("clock cycles")
    fig.suptitle(title, fontsize=10)
    for i, n in enumerate(notes):
        fig.text(0.01, 0.005 + 0.02 * i, n, fontsize=7)
    fig.tight_layout(rect=(0, 0.02 * len(notes), 1, 0.97))
    fig.savefig(png, dpi=110)
    plt.close(fig)


ROWS = [("s_axis_tvalid", "dut.s_axis_tvalid", "bit"), ("s_axis_tready", "dut.s_axis_tready", "bit"),
        ("s_axis_tlast", "dut.s_axis_tlast", "bit"), ("s_axis re", "dut.s_axis_tdata", "re"),
        ("adv", "dut.adv", "bit"), ("core_valid", "dut.core_valid", "bit"),
        ("m_axis_tvalid", "dut.m_axis_tvalid", "bit"), ("m_axis_tready", "dut.m_axis_tready", "bit"),
        ("m_axis_tlast", "dut.m_axis_tlast", "bit"), ("m_axis re", "dut.m_axis_tdata", "re"),
        ("m_axis im", "dut.m_axis_tdata", "im")]
AXIL = [("awvalid", "dut.s_axil_awvalid", "bit"), ("wvalid", "dut.s_axil_wvalid", "bit"),
        ("bvalid", "dut.s_axil_bvalid", "bit"), ("arvalid", "dut.s_axil_arvalid", "bit"),
        ("rvalid", "dut.s_axil_rvalid", "bit"), ("OUT_SHIFT reg", "u_ctrl.cfg_out_shift", "int")]


def scenario(exe, name, test, frames, seed, shift, plus, amp=None, errors="none"):
    wd = ROOT / "sim" / "waves" / name
    if wd.exists():
        shutil.rmtree(wd)
    wd.mkdir(parents=True)
    cfg = fftlib.cfg_from_params(PARAMS)
    v = run_reference.build(cfg, test, frames, seed, shift, amp, errors)
    meta = run_reference.write_set(wd / "vec", v)
    args = [f"+vec=vec", f"+n_stim={meta['n_stim']}", f"+n_exp={meta['n_exp']}",
            f"+n_frames={meta['n_frames']}", f"+exp_early={meta['exp_early_tlast']}",
            f"+exp_missing={meta['exp_missing_tlast']}", f"+exp_sat={meta['exp_sat_total']}",
            f"+seed={seed}", "+json=result.json", f"+vcd={name}.vcd"] + plus
    rc, _ = fftlib.run_sim(exe, args, wd)
    res = (wd / "result.json").read_text()
    if '"PASS"' not in res:
        raise RuntimeError(f"waveform scenario {name} did not pass: {wd}")
    return wd / f"{name}.vcd", meta


def main() -> int:
    exe = fftlib.build("tb_fft", PARAMS, 8, trace=True)
    img = ROOT / "docs" / "img"
    img.mkdir(parents=True, exist_ok=True)
    vcd, _ = scenario(exe, "impulse", "impulse0", 2, 0, "fixed:4", [], amp=0.5)
    render(vcd, img / "wave_impulse.png",
           "Impulse frames (N=16, s=4): fill, TLAST, natural-order output, single-frame drain",
           ROWS, notes=["input: x[0] = 0.5, others 0  ->  every output bin equal (constant m_axis re, im = 0). X[0] leaves first; the reorder buffer then waits for the frame (natural order)."])
    vcd, _ = scenario(exe, "tone", "tone", 2, 3, "fixed:1", [], amp=0.9)
    render(vcd, img / "wave_tone.png", "Single complex tone (N=16): energy in one output bin", ROWS)
    vcd, _ = scenario(exe, "backpressure", "random", 4, 5, "fixed:3", ["+p_in=90", "+p_out=35"])
    render(vcd, img / "wave_backpressure.png",
           "Random m_axis_tready (35 %): stalls propagate to adv and s_axis_tready, no sample lost", ROWS)
    vcd, _ = scenario(exe, "axil_config", "random", 2, 7, "sweep", ["+regs=1"])
    render(vcd, img / "wave_axil_config.png",
           "Reset, AXI-Lite register tests (random AW/W order), SCALE per frame",
           [("rst_n", "dut.rst_n", "bit")] + AXIL + ROWS[:2] + ROWS[6:9], t0=0)
    vcd, _ = scenario(exe, "scale_sat", "near_overflow", 4, 9, "sweep", ["+p_out=100"])
    render(vcd, img / "wave_scale_sat.png",
           "SCALE written mid-frame takes effect on the next frame; saturation counted (ev_sat / ev_stats)",
           AXIL[:3] + [AXIL[5], ("sof_push", "dut.sof_push", "bit"), ("ev_sat", "dut.ev_sat", "bit"),
                       ("ev_stats", "dut.ev_stats", "bit")] + ROWS[:2] + ROWS[6:])
    vcd, _ = scenario(exe, "soft_reset", "random", 4, 11, "fixed:3",
                      ["+reset=soft", "+reset_frame=1", "+reset_beat=8", "+p_out=70"])
    render(vcd, img / "wave_soft_reset.png", "CONTROL.SOFT_RESET in the middle of frame 1",
           [("clr", "dut.clr", "bit")] + AXIL[:3] + ROWS)
    print("waveforms written to docs/img/wave_*.png")
    return 0


if __name__ == "__main__":
    sys.exit(main())
