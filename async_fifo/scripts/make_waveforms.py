#!/usr/bin/env python3
"""make_waveforms.py -- annotated waveform evidence (docs/img/wave_*.png).

Short traced runs, depth 4 (ADDR_WIDTH 2) so a whole fill/drain fits on one
plot. Two unrelated clocks cannot share a cycle axis, so every plot is drawn
in simulation time (ns) from the VCD's own change lists; buses are labelled
in hex at each change. VCDs are kept under sim/waves/ for GTKWave
(sim/waves.gtkw is a matching layout).

  wave_fill_drain     reset -> empty, filling, reaching full, draining,
                      pointer wrap-around, Gray steps, synchronized copies
  wave_sync_zoom      a few writes: wptr_gray (wclk) -> wptr_gray_sync (rclk),
                      SYNC_STAGES = 2 read-clock edges later, then rempty
  wave_broken_binary  broken_binary_cdc under the skew model: raw binary
                      pointer, skewed bus, a corrupted synchronized sample
  wave_broken_sync    broken_sync_cdc at 10 MHz write / 100 MHz read: the
                      look-ahead pointer is visible before the write, rempty
                      drops early and the reader takes a stale word
"""

from __future__ import annotations

import json
import re
import shutil

import afifo_lib as L

WAVES = L.SIM / "waves"
IMG = L.ROOT / "docs" / "img"


def parse_vcd(path):
    ids, scope, ch = {}, [], {}
    t = 0
    with open(path) as f:
        for line in f:
            s = line.strip()
            if s.startswith("$scope"):
                scope.append(s.split()[2])
            elif s.startswith("$upscope"):
                scope.pop()
            elif s.startswith("$var"):
                p = s.split()
                full = ".".join(scope + [p[4]])
                ids.setdefault(p[3], []).append(full)
                ch.setdefault(full, [])
            elif s.startswith("#"):
                t = int(s[1:])
            elif s and s[0] in "01xz" and not s.startswith("$"):
                for n in ids.get(s[1:], []):
                    ch[n].append((t, 1 if s[0] == "1" else 0))
            elif s.startswith("b"):
                v, code = s[1:].split()
                val = int(v.replace("x", "0").replace("z", "0"), 2)
                for n in ids.get(code, []):
                    ch[n].append((t, val))
    return ch


def find(ch, suffix):
    keys = [k for k in ch if k.endswith(suffix)]
    if not keys:
        raise KeyError(suffix)
    return min(keys, key=len)


def render(vcd, png, title, rows, t0_ns, t1_ns, notes=(), marks=()):
    import matplotlib
    matplotlib.use("Agg")
    import matplotlib.pyplot as plt
    ch = parse_vcd(vcd)
    unit = 1e-4  # VCD timescale 100 fs -> ns
    fig, axs = plt.subplots(len(rows), 1, figsize=(15, 0.5 * len(rows) + 1.6), sharex=True)
    for ax, (label, suffix, kind) in zip(axs, rows):
        c = ch[find(ch, suffix)]
        xs, ys, cur = [t0_ns], [], 0
        for tt, v in c:
            if tt * unit <= t0_ns:
                cur = v
        pts = [(t0_ns, cur)] + [(tt * unit, v) for tt, v in c if t0_ns < tt * unit <= t1_ns]
        xs = [p[0] for p in pts] + [t1_ns]
        ys = [p[1] for p in pts] + [pts[-1][1]]
        if kind == "bit":
            ax.step(xs, ys, where="post", lw=1.1)
            ax.set_ylim(-0.2, 1.3)
        else:
            ax.step(xs, [0.5] * len(xs), where="post", lw=0.0)
            for i, (x, v) in enumerate(pts):
                x2 = xs[i + 1]
                ax.plot([x, x2], [0.15, 0.15], color="C0", lw=1)
                ax.plot([x, x2], [0.85, 0.85], color="C0", lw=1)
                ax.plot([x, x], [0.15, 0.85], color="C0", lw=1)
                if x2 - x > (t1_ns - t0_ns) / 120:
                    ax.text((x + x2) / 2, 0.5, f"{v:x}", ha="center", va="center", fontsize=6)
            ax.set_ylim(0, 1)
        ax.set_yticks([])
        ax.set_ylabel(label, rotation=0, ha="right", va="center", fontsize=8)
        for s in ("top", "right"):
            ax.spines[s].set_visible(False)
        for m, col in marks:
            ax.axvline(m, color=col, lw=0.8, ls="--")
    axs[-1].set_xlabel("time (ns)")
    axs[-1].set_xlim(t0_ns, t1_ns)
    fig.suptitle(title, fontsize=10)
    for i, n in enumerate(notes):
        fig.text(0.01, 0.005 + 0.022 * i, n, fontsize=7)
    fig.tight_layout(rect=(0, 0.022 * len(notes), 1, 0.97))
    fig.savefig(png, dpi=110)
    plt.close(fig)


def traced_run(top, params, plus, name):
    exe = L.build(top, params, trace=True)
    WAVES.mkdir(parents=True, exist_ok=True)
    vcd = WAVES / f"{name}.vcd"
    d = L.run(exe, {**plus, "VCD": str(vcd)}, WAVES / f"{name}.json", WAVES / f"{name}.log")
    return vcd, d, (WAVES / f"{name}.log").read_text()


def main() -> int:
    IMG.mkdir(parents=True, exist_ok=True)
    pfx = "g_dut.dut."
    base = {"DATA_WIDTH": 8, "ADDR_WIDTH": 2, "SYNC_STAGES": 2, "EN_LEVEL": 1, "DUT_KIND": 0}
    evidence = {}

    # 1. fill / drain
    vcd, d, _ = traced_run("tb_async_fifo", base, {"SEED": 7, "PROFILE": 7, "WRITES": 24,
                                                   "WPER_PS": 10000, "RPER_PS": 13000}, "fill_drain")
    t_rel = d["timing"]["release_ns"]
    rows = [("wclk", "wif.wclk", "bit"), ("wrst_n", "wif.wrst_n", "bit"), ("winc", "mon_winc", "bit"),
            ("wfull", pfx + "wfull", "bit"), ("wptr_bin", pfx + "wptr_bin", "bus"),
            ("wptr_gray", pfx + "wptr_gray", "bus"), ("rptr_gray_sync (wclk)", pfx + "rptr_gray_sync", "bus"),
            ("rclk", "rif.rclk", "bit"), ("rinc", "mon_rinc", "bit"), ("rempty", pfx + "rempty", "bit"),
            ("rptr_gray", pfx + "rptr_gray", "bus"), ("wptr_gray_sync (rclk)", pfx + "wptr_gray_sync", "bus"),
            ("rd_level", pfx + "rd_level", "bus"), ("rdata", pfx + "rdata", "bus")]
    render(vcd, IMG / "wave_fill_drain.png",
           "async_fifo depth 4, write 10 ns / read 13 ns: reset, fill to full, hold, drain to empty, wrap",
           rows, max(0.0, t_rel - 30), t_rel + 700,
           notes=("wptr/rptr are 3 bits (N+1): the MSB toggles on each wrap; Gray codes change one bit per step.",
                  "Synchronized copies lag their source by SYNC_STAGES = 2 destination edges; flags are pessimistic, never optimistic."))
    evidence["wave_fill_drain"] = {"vcd": str(vcd.relative_to(L.ROOT)), "result": d["result"], "seed": 7}

    # 2. synchronizer zoom (same VCD, a short window after the first write)
    ch = parse_vcd(vcd)
    first_w = next(t for t, v in ch[find(ch, pfx + "wptr_gray")] if v != 0) * 1e-4
    rows2 = [("wclk", "wif.wclk", "bit"), ("wptr_gray", pfx + "wptr_gray", "bus"),
             ("rclk", "rif.rclk", "bit"), ("sync stage 0", pfx + "u_sync_w2r.sync_pipeline[0]", "bus"),
             ("wptr_gray_sync", pfx + "wptr_gray_sync", "bus"), ("rempty", pfx + "rempty", "bit")]
    try:
        render(vcd, IMG / "wave_sync_zoom.png",
               "Gray pointer crossing wclk -> rclk: stage 0, stage 1 (= wptr_gray_sync), then the registered rempty",
               rows2, first_w - 12, first_w + 70)
    except KeyError:
        rows2[3] = ("sync stage 0", pfx + "u_sync_w2r.sync_pipeline(0)", "bus")
        render(vcd, IMG / "wave_sync_zoom.png",
               "Gray pointer crossing wclk -> rclk: stage 0, stage 1 (= wptr_gray_sync), then the registered rempty",
               rows2, first_w - 12, first_w + 70)

    # 3. broken binary under skew
    vcd, d, log = traced_run("tb_fault_injector",
                             {"DATA_WIDTH": 8, "ADDR_WIDTH": 2, "SYNC_STAGES": 2, "DUT_KIND": 3},
                             {"SEED": 31, "PROFILE": 10, "WRITES": 600, "WPER_PS": 5000, "RPER_PS": 11000,
                              "SKEW_PS": 9000, "STOP_ON_FAIL": True}, "broken_binary")
    m = re.search(r"\[glitch\] broken_binary \w+ at ([0-9.]+)", log)
    tg = float(m.group(1)) / 1e4 if m else d["timing"]["first_sva_fail_ns"]
    pb = "u_tb.g_dut.dut."
    rows3 = [("wclk", "wif.wclk", "bit"), ("wptr_bin (source)", pb + "wptr_bin", "bus"),
             ("after skew model", pb + "wptr_bin_skewed", "bus"), ("rclk", "rif.rclk", "bit"),
             ("wptr_bin_sync", pb + "wptr_bin_sync", "bus"), ("rptr_bin", pb + "rptr_bin", "bus"),
             ("rempty", pb + "rempty", "bit"), ("rptr_bin_skewed", pb + "rptr_bin_skewed", "bus"),
             ("rptr_bin_sync (wclk)", pb + "rptr_bin_sync", "bus"), ("wfull", pb + "wfull", "bit")]
    render(vcd, IMG / "wave_broken_binary.png",
           "broken_binary_cdc, write 5 ns / read 11 ns, per-bit skew up to 9 ns: a multi-bit binary step is sampled mid-flight",
           rows3, tg - 60, tg + 40, marks=((tg, "red"),),
           notes=("Red line: first synchronized sample that the source never held (glitch_capture / gray_chk_sva).",))
    evidence["wave_broken_binary"] = {"vcd": str(vcd.relative_to(L.ROOT)), "result": d["result"], "seed": 31,
                                      "glitch_line": m.group(0) if m else None,
                                      "first_failure": d.get("first_failure")}

    # 4. broken sync (look-ahead pointer, one flop), read 10x faster
    vcd, d, log = traced_run("tb_fault_injector",
                             {"DATA_WIDTH": 8, "ADDR_WIDTH": 2, "SYNC_STAGES": 2, "DUT_KIND": 4},
                             {"SEED": 41, "PROFILE": 5, "WRITES": 200, "WPER_PS": 100000, "RPER_PS": 10000,
                              "STOP_ON_FAIL": True}, "broken_sync")
    tf = d["timing"]["first_fail_ns"]
    rows4 = [("wclk", "wif.wclk", "bit"), ("winc", "mon_winc", "bit"), ("wptr_bin", pb + "wptr_bin", "bus"),
             ("wptr_gray_next (crossed!)", pb + "wptr_gray_next", "bus"), ("rclk", "rif.rclk", "bit"),
             ("wptr_gray_sync", pb + "wptr_gray_sync", "bus"), ("rempty", pb + "rempty", "bit"),
             ("rinc", "mon_rinc", "bit"), ("rptr_bin", pb + "rptr_bin", "bus"), ("rdata", pb + "rdata", "bus")]
    render(vcd, IMG / "wave_broken_sync.png",
           "broken_sync_cdc, write 100 ns / read 10 ns, no skew: the combinational look-ahead pointer announces a write before its clock edge",
           rows4, tf - 150, tf + 30, marks=((tf, "red"),),
           notes=("Red line: the scoreboard's first mismatch -- the word was popped before the write clock edge stored it.",))
    evidence["wave_broken_sync"] = {"vcd": str(vcd.relative_to(L.ROOT)), "result": d["result"], "seed": 41,
                                    "first_failure": d.get("first_failure"), "first_fail_ns": tf}
    L.write_json(L.RESULTS / "waveforms.json", {"schema": "rtl-waveforms-v1", "project": "async_fifo",
                                                "images": evidence})
    print(json.dumps(evidence, indent=1)[:1500])
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
